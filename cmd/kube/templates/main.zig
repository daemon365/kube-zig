const std = @import("std");
const resources = @import("resources.zig").all;

/// Output one manifest per line for kube-zig generate.
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const mode = if (args.len >= 2) args[1] else "all";
    const ns = if (args.len >= 3) args[2] else "default";
    if (resources.len == 0) return error.NoResources;
    inline for (resources) |T| {
        if (std.mem.eql(u8, mode, "all") or std.mem.eql(u8, mode, "crd"))
            try emit(init.io, try T.manifestJson(a));
        if (std.mem.eql(u8, mode, "all") or std.mem.eql(u8, mode, "rbac"))
            try emit(init.io, try T.rbacJson(a, .{
                .name = T.resource.plural ++ "-reader",
                .namespace = if (T.resource.namespaced) ns else null,
            }));
    }
}

fn emit(io: std.Io, bytes: []const u8) !void {
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, bytes);
    try stdout.writeStreamingAll(io, "\n");
}

test "resource identity and structural schemas round trip" {
    inline for (resources) |T| {
        const a = std.testing.allocator;
        const data = try T.manifestJson(a);
        defer a.free(data);
        const manifest = try std.json.parseFromSlice(std.json.Value, a, data, .{});
        defer manifest.deinit();
        const spec = manifest.value.object.get("spec").?.object;
        try std.testing.expectEqualStrings(T.resource.kind, spec.get("names").?.object.get("kind").?.string);
        try std.testing.expectEqualStrings(T.resource.group, spec.get("group").?.string);
    }
}
