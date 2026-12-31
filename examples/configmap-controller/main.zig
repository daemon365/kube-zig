//! Reconcile one ConfigMap against a scripted API. No cluster access.

const std = @import("std");
const kube = @import("kube");
const ctrl = kube.controller;
const ConfigMap = kube.api.ConfigMap;
const path = "/api/v1/namespaces/demo/configmaps/settings";
const initial =
    \\{"metadata":{"name":"settings","namespace":"demo","resourceVersion":"a"}}
;
const patch =
    \\{"metadata":{"resourceVersion":"a"},"data":{"mode":"safe"}}
;
const updated =
    \\{"metadata":{"name":"settings","namespace":"demo","resourceVersion":"b"},"data":{"mode":"safe"}}
;

const Reconciler = struct {
    client: kube.RESTClient,
    synced: std.Io.Event = .unset,

    pub fn reconcile(self: *@This(), ctx: ctrl.Context, req: ctrl.Request) !ctrl.Result {
        const maps = self.client.typed(ConfigMap, req.namespace);
        const current = maps.get(req.name, .{}) catch |err| switch (err) {
            error.NotFound => return .done,
            else => return err,
        };
        defer current.deinit();
        if (current.value.data) |data| {
            if (std.mem.eql(u8, data.map.get("mode") orelse "", "safe")) {
                self.synced.set(ctx.io);
                return .done;
            }
        }

        const version = (current.value.metadata orelse return error.InvalidObject).resourceVersion orelse return error.InvalidObject;
        const body = try kube.client.encode(ctx.scratch, .{
            .metadata = .{ .resourceVersion = version },
            .data = .{ .mode = "safe" },
        });
        const change = try maps.patch(req.name, .merge, body, .{});
        defer change.deinit();
        return .{ .requeue_after_ns = std.time.ns_per_ms };
    }
};

pub fn main(init: std.process.Init) !void {
    var api_server: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = path, .reply = initial },
        .{ .path = path, .method = .PATCH, .content_type = "application/merge-patch+json", .body = patch, .reply = updated },
        .{ .path = path, .reply = updated },
    } };
    var r: Reconciler = .{ .client = api_server.rest(init.gpa) };
    const builder = comptime ctrl.Builder(Reconciler).forResource(ConfigMap).withPredicate(ctrl.predicates.resourceVersionChanged);
    var c = builder.complete(init.gpa, init.io, &r, .{});
    defer c.deinit();
    var manager = kube.Manager.init(init.gpa, init.io, .{});
    defer manager.deinit();
    try manager.addController(&c);
    try c.onEvent(.{ .resource = ConfigMap.resource, .after = .{ .namespace = "demo", .name = "settings" } });
    try manager.start();
    try r.synced.waitTimeout(init.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try manager.stop();
    try api_server.verify();
    if (c.metrics().attempts != 2 or c.metrics().errors != 0) return error.UnexpectedAttempts;
    std.debug.print("demo/settings converged in two reads and one patch\n", .{});
}
