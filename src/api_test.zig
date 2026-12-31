const std = @import("std");
const api = @import("api.zig");
const t = std.testing;

const Counts = struct {
    schemas: usize,
    routes: usize,
    messages: usize,
    fields: usize,
};

const version = std.SemanticVersion.parse(@import("release.zig").version) catch unreachable;
const expected: Counts = switch (version.minor) {
    35 => .{ .schemas = 735, .routes = 90, .messages = 878, .fields = 3043 },
    36 => .{ .schemas = 771, .routes = 95, .messages = 912, .fields = 3153 },
    37 => .{ .schemas = 862, .routes = 100, .messages = 976, .fields = 3332 },
    38 => .{ .schemas = 838, .routes = 97, .messages = 924, .fields = 3116 },
    else => @compileError("No validated layout counts for this release"),
};

test "all selected definitions have a concrete layout, including recursive JSONSchemaProps" {
    @setEvalBranchQuota(100000);
    const decls = comptime std.meta.declarations(api.models);
    try t.expectEqual(expected.schemas, decls.len);
    inline for (decls) |decl| {
        const T = @field(api.models, decl);
        _ = @sizeOf(T);
    }
    try t.expectEqual(expected.routes, api.resources.len);
}

test "scope and plural derive from collection paths, including namespaced DRA" {
    try t.expectEqualStrings("", api.Pod.resource.group);
    try t.expectEqualStrings("pods", api.Pod.resource.plural);
    try t.expectEqualStrings("PodList", api.Pod.resource.list_kind.?);
    try t.expect(api.Pod.resource.namespaced);
    try t.expect(!api.Namespace.resource.namespaced);
    try t.expectEqualStrings("resource.k8s.io", api.ResourceClaim.resource.group);
    try t.expectEqualStrings("resourceclaims", api.ResourceClaim.resource.plural);
    try t.expect(api.ResourceClaim.resource.namespaced);
    try t.expect(api.ResourceClaimTemplate.resource.namespaced);
    try t.expect(!api.DeviceClass.resource.namespaced);
    try t.expect(!api.ResourceSlice.resource.namespaced);
    try t.expectEqualStrings("v1beta2", api.resource.v1beta2.ResourceClaim.resource.version);
    try t.expectEqualStrings("v1", api.ResourceClaim.resource.version);
    try t.expect(!@hasDecl(api.autoscaling.v1.Scale, "resource"));
    for (api.resources, 0..) |route, i| {
        for (api.resources[0..i]) |previous| {
            const eq = std.mem.eql;
            if (eq(u8, route.group, previous.group) and eq(u8, route.version, previous.version)) {
                try t.expect(!eq(u8, route.kind, previous.kind));
                try t.expect(!eq(u8, route.plural, previous.plural));
            }
        }
    }
}

test "Pod JSON decodes typed containers, empty collections and map values" {
    const pod = try std.json.parseFromSlice(api.Pod, t.allocator,
        \\{"kind":"Pod","metadata":{"name":"demo","labels":{"key":"value"}},
        \\"spec":{"containers":[{"name":"app","args":[],"stdin":false}]}}
    , .{});
    defer pod.deinit();
    try t.expectEqualStrings("value", pod.value.metadata.?.labels.?.map.get("key").?);
    const container = pod.value.spec.?.containers.?[0];
    try t.expectEqualStrings("app", container.name.?);
    try t.expectEqual(0, container.args.?.len);
    try t.expect(!container.stdin.?);
    try t.expect(container.command == null);
}

test "deepCopy detaches metadata and string maps" {
    var source = "foo".*;
    var cm: api.ConfigMap = .{ .metadata = .{ .name = &source }, .data = .{} };
    defer cm.data.?.deinit(t.allocator);
    try cm.data.?.map.put(t.allocator, "key", &source);
    const owned = try api.deepCopy(t.allocator, cm);
    defer owned.deinit();
    source[0] = 'X';
    try t.expectEqualStrings("foo", owned.value.metadata.?.name.?);
    try t.expectEqualStrings("foo", owned.value.data.?.map.get("key").?);
}

test "DRA typed nested requests preserve empty arrays and scalar count" {
    const claim = try std.json.parseFromSlice(api.ResourceClaim, t.allocator,
        \\{"spec":{"devices":{"requests":[{"name":"gpu","exactly":{"deviceClassName":"gpu.example.com","count":1,"selectors":[]}}]}}}
    , .{});
    defer claim.deinit();
    const target = claim.value.spec.?.devices.?.requests.?[0].exactly.?;
    try t.expectEqualStrings("gpu.example.com", target.deviceClassName.?);
    try t.expectEqual(1, target.count.?);
    try t.expectEqual(0, target.selectors.?.len);
}

test "official Kubernetes field numbers do not include the JSON type metadata" {
    @setEvalBranchQuota(100000);
    const messages = comptime std.meta.declarations(api.protobuf);
    try t.expectEqual(expected.messages, messages.len);
    const fields = comptime blk: {
        var total: usize = 0;
        for (messages) |message| total += @field(api.protobuf, message).len;
        break :blk total;
    };
    try t.expectEqual(expected.fields, fields);
    const claim = api.ResourceClaim.protobuf_fields;
    try t.expectEqual(3, claim.len);
    try t.expectEqualStrings("metadata", claim[0].name);
    try t.expectEqualStrings("spec", claim[1].name);
    try t.expectEqualStrings("status", claim[2].name);
    try t.expectEqual(1, claim[0].number);
    try t.expectEqual(2, claim[1].number);
    try t.expectEqual(3, claim[2].number);
    try t.expectEqualStrings("optional ResourceClaimSpec", claim[1].declaration);
}
