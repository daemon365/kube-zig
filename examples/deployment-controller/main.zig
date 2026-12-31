//! Converge a Deployment to a target replica count despite a concurrent write.

const std = @import("std");
const kube = @import("kube");
const ctrl = kube.controller;
const Deployment = kube.api.Deployment;

const Reconciler = struct {
    rest: kube.RESTClient,
    desired: i32,
    settled: std.Io.Event = .unset,

    pub fn reconcile(self: *@This(), ctx: ctrl.Context, req: ctrl.Request) !ctrl.Result {
        const deployments = self.rest.typed(Deployment, req.namespace);
        const current = deployments.get(req.name, .{}) catch |err| switch (err) {
            error.NotFound => return .done,
            else => return err,
        };
        defer current.deinit();
        const meta = current.value.metadata orelse return error.MissingMetadata;
        if (meta.deletionTimestamp != null) return .done;
        const spec = current.value.spec orelse return error.MissingSpec;
        if ((spec.replicas orelse 1) == self.desired) {
            self.settled.set(ctx.io);
            return .done;
        }

        const body = try kube.client.encode(ctx.scratch, .{
            .metadata = .{ .resourceVersion = meta.resourceVersion orelse return error.MissingVersion },
            .spec = .{ .replicas = self.desired },
        });
        // A 409 propagates to the worker. Its next attempt reads a fresh version.
        const changed = try deployments.patch(req.name, .merge, body, .{});
        defer changed.deinit();
        return .{ .requeue_after_ns = std.time.ns_per_ms };
    }
};

pub fn main(init: std.process.Init) !void {
    const path = "/apis/apps/v1/namespaces/demo/deployments/frontend";
    const first =
        \\{"metadata":{"name":"frontend","resourceVersion":"old"},"spec":{"replicas":1}}
    ;
    const concurrent =
        \\{"metadata":{"name":"frontend","resourceVersion":"new"},"spec":{"replicas":2}}
    ;
    const settled =
        \\{"metadata":{"name":"frontend","resourceVersion":"done"},"spec":{"replicas":3}}
    ;
    var backend: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = path, .reply = first },
        .{ .method = .PATCH, .path = path, .status = 409, .body =
        \\{"metadata":{"resourceVersion":"old"},"spec":{"replicas":3}}
        , .reply = "{}" },
        .{ .path = path, .reply = concurrent },
        .{ .method = .PATCH, .path = path, .body =
        \\{"metadata":{"resourceVersion":"new"},"spec":{"replicas":3}}
        , .reply = settled },
        .{ .path = path, .reply = settled },
    } };
    var r: Reconciler = .{ .rest = backend.rest(init.gpa), .desired = 3 };
    const builder = comptime ctrl.Builder(Reconciler).forResource(Deployment).withPredicate(ctrl.predicates.generationChanged);
    var c = builder.complete(init.gpa, init.io, &r, .{});
    defer c.deinit();
    try c.onEvent(.{ .resource = Deployment.resource, .after = .{ .namespace = "demo", .name = "frontend" } });
    try c.start();
    try r.settled.waitTimeout(init.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    c.shutDown();
    try c.join();
    try backend.verify();
    if (c.metrics().errors != 1 or c.queue.metrics().retries != 1 or c.metrics().attempts != 3)
        return error.UnexpectedAttempts;
    std.debug.print("frontend converged to three replicas after one conflict\n", .{});
}
