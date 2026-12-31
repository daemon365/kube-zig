//! Reconcile Banner.spec.message into a ConfigMap owned by that Banner.

const std = @import("std");
const kube = @import("kube");
const ctrl = kube.controller;
const Map = kube.api.ConfigMap;
const Banner = kube.crd.Resource(.{
    .group = "ui.example.com",
    .version = "v1",
    .kind = "Banner",
    .plural = "banners",
}, struct { message: []const u8 }, struct { observedGeneration: ?i64 = null });

const Reconciler = struct {
    client: kube.RESTClient,
    synced: std.Io.Event = .unset,

    pub fn reconcile(self: *@This(), ctx: ctrl.Context, req: ctrl.Request) !ctrl.Result {
        const banners = self.client.typed(Banner, req.namespace);
        const parent = banners.get(req.name, .{}) catch |err| switch (err) {
            error.NotFound => return .done,
            else => return err,
        };
        defer parent.deinit();
        const owner = parent.value.metadata;
        if (owner.deletionTimestamp != null) return .done;
        const message = parent.value.spec.message;
        const maps = self.client.typed(Map, req.namespace);

        const current = maps.get(req.name, .{}) catch |err| switch (err) {
            error.NotFound => {
                var child: Map = .{
                    .apiVersion = "v1",
                    .kind = "ConfigMap",
                    .metadata = .{ .name = req.name, .namespace = req.namespace },
                    .data = .{},
                };
                _ = try ctrl.setControllerReference(ctx.scratch, Banner, owner, &child.metadata.?);
                try child.data.?.map.put(ctx.scratch, "message", message);
                const created = try maps.create(child, .{});
                created.deinit();
                return .{ .requeue_after_ns = std.time.ns_per_ms };
            },
            else => return err,
        };
        defer current.deinit();

        var meta = current.value.metadata orelse return error.MissingMetadata;
        if (try ctrl.setControllerReference(ctx.scratch, Banner, owner, &meta)) return error.UnmanagedConfigMap;
        if (meta.deletionTimestamp != null) return .{ .requeue_after_ns = std.time.ns_per_s };
        if (current.value.data) |data| {
            if (data.map.get("message")) |actual| {
                if (std.mem.eql(u8, message, actual)) {
                    self.synced.set(ctx.io);
                    return .done;
                }
            }
        }

        const body = try kube.client.encode(ctx.scratch, .{
            .metadata = .{ .resourceVersion = meta.resourceVersion orelse return error.MissingVersion },
            .data = .{ .message = message },
        });
        const changed = try maps.patch(req.name, .merge, body, .{});
        changed.deinit();
        return .{ .requeue_after_ns = std.time.ns_per_ms };
    }
};

const parent_path = "/apis/ui.example.com/v1/namespaces/demo/banners/welcome";
const map_path = "/api/v1/namespaces/demo/configmaps/welcome";
const banner =
    \\{"metadata":{"name":"welcome","namespace":"demo","uid":"uid-1"},"spec":{"message":"Hello!"}}
;
const owner_fields =
    \\"name":"welcome","namespace":"demo","ownerReferences":[{"apiVersion":"ui.example.com/v1","kind":"Banner","name":"welcome","controller":true,"uid":"uid-1"}]
;
const before = "{\"metadata\":{" ++ owner_fields ++ ",\"resourceVersion\":\"a\"},\"data\":{\"message\":\"old\",\"other\":\"keep\"}}";
const after = "{\"metadata\":{" ++ owner_fields ++ ",\"resourceVersion\":\"b\"},\"data\":{\"message\":\"Hello!\",\"other\":\"keep\"}}";

pub fn main(init: std.process.Init) !void {
    var server: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = parent_path, .reply = banner },
        .{ .path = map_path, .reply = before },
        .{
            .path = map_path,
            .method = .PATCH,
            .content_type = "application/merge-patch+json",
            .body = "{\"metadata\":{\"resourceVersion\":\"a\"},\"data\":{\"message\":\"Hello!\"}}",
            .reply = after,
        },
        .{ .path = parent_path, .reply = banner },
        .{ .path = map_path, .reply = after },
    } };
    var reconciler: Reconciler = .{ .client = server.rest(init.gpa) };
    const builder = comptime ctrl.Builder(Reconciler).forResource(Banner).owns(Map);
    var c = builder.complete(init.gpa, init.io, &reconciler, .{});
    defer c.deinit();
    var manager = kube.Manager.init(init.gpa, init.io, .{});
    defer manager.deinit();

    try manager.addController(&c);
    try c.onEvent(.{ .resource = Banner.resource, .after = .{ .namespace = "demo", .name = "welcome" } });
    try manager.start();
    try reconciler.synced.waitTimeout(init.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try manager.stop();
    try server.verify();
    if (c.metrics().attempts != 2 or c.metrics().errors != 0) return error.DidNotConverge;
    std.debug.print("Banner converged after one ConfigMap patch and a read-only verification.\n", .{});
}
