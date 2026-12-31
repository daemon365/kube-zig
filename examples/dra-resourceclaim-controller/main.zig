//! Mirror the number of allocations from one driver to an annotation.
//! Offline, synthetic claim documents and one optimistic concurrency conflict.

const std = @import("std");
const kube = @import("kube");
const ctrl = kube.controller;
const Claim = kube.api.resource.v1.ResourceClaim;
const driver = "gpu.example.com";
const annotation = "gpu.example.com/allocation-count";
const path = "/apis/resource.k8s.io/v1/namespaces/lab/resourceclaims/training";

fn allocationCount(item: Claim) usize {
    const status = item.status orelse return 0;
    const allocation = status.allocation orelse return 0;
    const devices = allocation.devices orelse return 0;
    var count: usize = 0;
    for (devices.results orelse &.{}) |result| {
        if (std.mem.eql(u8, result.driver orelse "", driver)) count += 1;
    }
    return count;
}

const Reconciler = struct {
    client: kube.RESTClient,
    synced: std.Io.Event = .unset,

    pub fn reconcile(self: *@This(), ctx: ctrl.Context, request: ctrl.Request) !ctrl.Result {
        const claims = self.client.typed(Claim, request.namespace);
        const doc = claims.get(request.name, .{}) catch |err| switch (err) {
            error.NotFound => return .done,
            else => return err,
        };
        defer doc.deinit();
        const meta = doc.value.metadata orelse return error.MissingMetadata;
        if (meta.deletionTimestamp != null) return .done;
        const count = allocationCount(doc.value);
        const desired = try std.fmt.allocPrint(ctx.scratch, "{d}", .{count});
        const observed = if (meta.annotations) |labels| labels.map.get(annotation) else null;
        if ((count == 0 and observed == null) or std.mem.eql(u8, observed orelse "", desired)) {
            self.synced.set(ctx.io);
            return .done;
        }

        const patch = try kube.client.encode(ctx.scratch, .{
            .metadata = .{
                .resourceVersion = meta.resourceVersion orelse return error.MissingResourceVersion,
                .annotations = .{ .@"gpu.example.com/allocation-count" = desired },
            },
        });
        const changed = claims.patch(request.name, .merge, patch, .{}) catch |err| switch (err) {
            error.Conflict => return .requeue,
            error.NotFound => return .done,
            else => return err,
        };
        defer changed.deinit();
        return .{ .requeue_after_ns = std.time.ns_per_ms };
    }
};

const allocated =
    \\"status":{"allocation":{"devices":{"results":[{"request":"worker","driver":"gpu.example.com","device":"gpu-1","pool":"pool-a"},{"request":"net","driver":"nic.example.com","device":"nic-1","pool":"pool-a"}]}}}}
;

fn claim(comptime rv: []const u8, comptime annotated: bool) []const u8 {
    return "{\"kind\":\"ResourceClaim\",\"apiVersion\":\"resource.k8s.io/v1\",\"metadata\":{\"name\":\"training\",\"namespace\":\"lab\",\"resourceVersion\":\"" ++ rv ++ "\"" ++
        (if (annotated) ",\"annotations\":{\"gpu.example.com/allocation-count\":\"1\"}" else "") ++ "}," ++ allocated;
}

fn expectedPatch(comptime rv: []const u8) []const u8 {
    return "{\"metadata\":{\"resourceVersion\":\"" ++ rv ++ "\",\"annotations\":{\"gpu.example.com/allocation-count\":\"1\"}}}";
}

pub fn main(init: std.process.Init) !void {
    var server: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = path, .reply = claim("rv-a", false) },
        .{ .path = path, .method = .PATCH, .content_type = "application/merge-patch+json", .body = expectedPatch("rv-a"), .status = 409, .reply = "{}" },
        .{ .path = path, .reply = claim("rv-b", false) },
        .{ .path = path, .method = .PATCH, .content_type = "application/merge-patch+json", .body = expectedPatch("rv-b"), .reply = claim("rv-c", true) },
        .{ .path = path, .reply = claim("rv-c", true) },
    } };
    var reconciler = Reconciler{ .client = server.rest(init.gpa) };
    const builder = comptime ctrl.Builder(Reconciler).forResource(Claim).withPredicate(ctrl.predicates.resourceVersionChanged);
    var controller = builder.complete(init.gpa, init.io, &reconciler, .{});
    defer controller.deinit();
    var manager = kube.Manager.init(init.gpa, init.io, .{});
    defer manager.deinit();
    try manager.addController(&controller);
    try controller.onEvent(.{ .resource = Claim.resource, .after = .{ .name = "training", .namespace = "lab" } });
    try manager.start();
    try reconciler.synced.waitTimeout(init.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try manager.stop();
    try server.verify();
    if (controller.metrics().attempts != 3 or controller.metrics().errors != 0) return error.UnexpectedReconcile;
    std.debug.print("lab/training converged after one conflict and one successful patch\n", .{});
}
