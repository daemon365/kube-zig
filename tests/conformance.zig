//! Offline consistency between the checked-in Swagger operations and generated routes.

const std = @import("std");
const kube = @import("kube");
const t = std.testing;
const m = kube.machinery;

test "every generated collection resolves to a matching Kubernetes operation" {
    const doc = try m.decode(t.allocator, @embedFile("swagger"));
    defer doc.deinit();
    const paths = m.field(doc.value, "paths").?;
    for (kube.api.resources) |r| {
        const route: kube.rest.Route = .{ .resource = r, .namespace = if (r.namespaced) "{namespace}" else null };
        const encoded = try route.path(t.allocator, .GET, null, null, .{});
        defer t.allocator.free(encoded);
        const path = try std.mem.replaceOwned(u8, t.allocator, encoded, "%7Bnamespace%7D", "{namespace}");
        defer t.allocator.free(path);
        const ops = m.field(paths, path) orelse return error.MissingRoute;
        const op = m.field(ops, "get") orelse m.field(ops, "post") orelse return error.MissingOperation;
        const gvk = m.field(op, "x-kubernetes-group-version-kind").?;
        try t.expectEqualStrings(r.group, m.string(gvk, "group").?);
        try t.expectEqualStrings(r.version, m.string(gvk, "version").?);
        try t.expectEqualStrings(r.kind, m.string(gvk, "kind").?);
    }
}
