//! Install an owned finalizer and remove it only after child cleanup.

const std = @import("std");
const kube = @import("kube");
const ctrl = kube.controller;
const ConfigMap = kube.api.ConfigMap;
const key = "example.org/cleanup";
const again: ctrl.Result = .{ .requeue_after_ns = std.time.ns_per_ms };

const Reconciler = struct {
    rest: kube.RESTClient,
    settled: std.Io.Event = .unset,

    // Return true only after the child is absent. A successful DELETE can
    // leave a terminating object, so verify with a later GET.
    fn clean(self: *@This(), ctx: ctrl.Context, req: ctrl.Request, uid: []const u8) !bool {
        const maps = self.rest.typed(ConfigMap, req.namespace);
        const name = try std.fmt.allocPrint(ctx.scratch, "{s}-copy", .{req.name});
        const child = maps.get(name, .{}) catch |err| switch (err) {
            error.NotFound => return true,
            else => return err,
        };
        defer child.deinit();
        const meta = child.value.metadata orelse return error.MissingMetadata;
        for (meta.ownerReferences orelse &.{}) |owner| {
            if (!(owner.controller orelse false) or !std.mem.eql(u8, owner.uid orelse "", uid)) continue;
            if (meta.deletionTimestamp != null) return false;
            const precondition = meta.uid orelse return error.MissingChildUID;
            maps.delete(name, .{ .preconditions = .{ .uid = precondition } }) catch |err| switch (err) {
                error.NotFound => return true,
                else => return err,
            };
            return false;
        }
        return error.ForeignChild;
    }

    pub fn reconcile(self: *@This(), ctx: ctrl.Context, req: ctrl.Request) !ctrl.Result {
        const maps = self.rest.typed(ConfigMap, req.namespace);
        const parent = maps.get(req.name, .{}) catch |err| switch (err) {
            error.NotFound => return .done,
            else => return err,
        };
        defer parent.deinit();
        var meta = parent.value.metadata orelse return error.MissingMetadata;
        const deleting = meta.deletionTimestamp != null;
        // Compute a new local slice. Keep the original remote finalizer until
        // cleanup completes. Preserve unrelated controllers' entries.
        if (!try ctrl.setFinalizer(ctx.scratch, &meta, key, !deleting)) {
            if (deleting) self.settled.set(ctx.io);
            return .done;
        }
        if (deleting and !try self.clean(ctx, req, meta.uid orelse return error.MissingParentUID)) return again;
        const body = try kube.client.encode(ctx.scratch, .{ .metadata = .{
            .resourceVersion = meta.resourceVersion orelse return error.MissingVersion,
            .finalizers = meta.finalizers,
        } });
        const changed = try maps.patch(req.name, .merge, body, .{});
        defer changed.deinit();
        return again;
    }
};

pub fn main(init: std.process.Init) !void {
    const path = "/api/v1/namespaces/demo/configmaps/settings";
    const child = path ++ "-copy";
    const initial =
        \\{"metadata":{"uid":"parent","resourceVersion":"v1","finalizers":["other.org/keep"]}}
    ;
    const deleting =
        \\{"metadata":{"uid":"parent","resourceVersion":"v3","deletionTimestamp":"2025-05-01T00:00:00Z","finalizers":["other.org/keep","example.org/cleanup"]}}
    ;
    const done =
        \\{"metadata":{"uid":"parent","resourceVersion":"v4","deletionTimestamp":"2025-05-01T00:00:00Z","finalizers":["other.org/keep"]}}
    ;
    const owned =
        \\{"metadata":{"uid":"child","ownerReferences":[{"controller":true,"uid":"parent","name":"settings","kind":"ConfigMap","apiVersion":"v1"}]}}
    ;
    var backend: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = path, .reply = initial },
        .{ .method = .PATCH, .path = path, .body =
        \\{"metadata":{"resourceVersion":"v1","finalizers":["other.org/keep","example.org/cleanup"]}}
        , .reply = "{}" },
        .{ .path = path, .reply = deleting },
        .{ .path = child, .reply = owned },
        .{ .method = .DELETE, .path = child, .body =
        \\{"preconditions":{"uid":"child"}}
        , .reply = "{}" },
        .{ .path = path, .reply = deleting },
        .{ .path = child, .status = 404, .reply = "{}" },
        .{ .method = .PATCH, .path = path, .body =
        \\{"metadata":{"resourceVersion":"v3","finalizers":["other.org/keep"]}}
        , .reply = done },
        .{ .path = path, .reply = done },
    } };
    var r: Reconciler = .{ .rest = backend.rest(init.gpa) };
    var c = ctrl.Controller(Reconciler).init(init.gpa, init.io, &r, .{});
    defer c.deinit();
    try c.enqueue("demo/settings");
    try c.start();
    try r.settled.waitTimeout(init.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    c.shutDown();
    try c.join();
    try backend.verify();
    if (c.metrics().attempts != 4 or c.metrics().errors != 0) return error.UnexpectedAttempts;
    std.debug.print("confirmed child deletion and preserved the unrelated finalizer\n", .{});
}
