//! One manager, independent clients and queues, identical object keys.

const std = @import("std");
const kube = @import("kube");
const ctrl = kube.controller;
const ConfigMap = kube.api.ConfigMap;

const Region = struct {
    client: kube.RESTClient,
    desired: []const u8,
    synced: std.Io.Event = .unset,

    pub fn reconcile(self: *@This(), ctx: ctrl.Context, req: ctrl.Request) !ctrl.Result {
        const maps = self.client.typed(ConfigMap, req.namespace);
        const current = maps.get(req.name, .{}) catch |err| switch (err) {
            error.NotFound => return .done,
            else => return err,
        };
        defer current.deinit();
        const meta = current.value.metadata orelse return error.MissingMetadata;
        if (meta.deletionTimestamp != null) return .done;
        if (meta.labels) |labels| {
            if (std.mem.eql(u8, labels.map.get("example.org/region") orelse "", self.desired)) {
                self.synced.set(ctx.io);
                return .done;
            }
        }

        const patch = try kube.client.encode(ctx.scratch, .{ .metadata = .{
            .resourceVersion = meta.resourceVersion orelse return error.MissingResourceVersion,
            .labels = .{ .@"example.org/region" = self.desired },
        } });
        const changed = try maps.patch(req.name, .merge, patch, .{});
        defer changed.deinit();
        return .{ .requeue_after_ns = std.time.ns_per_ms };
    }
};

pub fn main(init: std.process.Init) !void {
    const path = "/api/v1/namespaces/demo/configmaps/settings";
    const accepted =
        \\{"metadata":{"resourceVersion":"w2","labels":{"example.org/region":"west"}}}
    ;
    var east_api: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = path, .reply =
        \\{"metadata":{"resourceVersion":"e1","labels":{"example.org/region":"east"}}}
        },
    } };
    var west_api: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = path, .reply =
        \\{"metadata":{"resourceVersion":"w1","labels":{"example.org/region":"east"}}}
        },
        .{ .method = .PATCH, .path = path, .body =
        \\{"metadata":{"resourceVersion":"w1","labels":{"example.org/region":"west"}}}
        , .reply = accepted },
        .{ .path = path, .reply = accepted },
    } };
    var east: Region = .{ .client = east_api.rest(init.gpa), .desired = "east" };
    var west: Region = .{ .client = west_api.rest(init.gpa), .desired = "west" };
    var east_controller = ctrl.Controller(Region).init(init.gpa, init.io, &east, .{});
    defer east_controller.deinit();
    var west_controller = ctrl.Controller(Region).init(init.gpa, init.io, &west, .{});
    defer west_controller.deinit();
    var m = kube.Manager.init(init.gpa, init.io, .{});
    defer m.deinit();
    try m.addController(&east_controller);
    try m.addController(&west_controller);
    try east_controller.enqueue("demo/settings");
    try west_controller.enqueue("demo/settings");
    try m.start();
    const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
    try east.synced.waitTimeout(init.io, timeout);
    try west.synced.waitTimeout(init.io, timeout);
    try m.stop();
    try east_api.verify();
    try west_api.verify();
    if (east_controller.metrics().attempts != 1 or west_controller.metrics().attempts != 2)
        return error.UnexpectedAttempts;
    std.debug.print("same key reconciled independently, only west required a patch\n", .{});
}
