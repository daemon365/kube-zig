const std = @import("std");
const kube = @import("kube");

fn byNode(a: std.mem.Allocator, pod: std.json.Value) ![]const []const u8 {
    const spec = kube.machinery.field(pod, "spec") orelse return &.{};
    const node = kube.machinery.string(spec, "nodeName") orelse return &.{};
    const values = try a.alloc([]const u8, 1);
    values[0] = node;
    return values;
}

pub fn main(init: std.process.Init) !void {
    var store = try kube.indexer.Indexer.init(init.gpa, init.io, &.{.{ .name = "node", .extract = byNode }});
    defer store.deinit();
    try store.upsert(
        \\{"kind":"Pod","metadata":{"name":"worker","namespace":"demo","uid":"a"},"spec":{"nodeName":"gpu-1"}}
    );
    var found = try store.byIndex(init.gpa, "node", "gpu-1");
    defer found.deinit();
    for (found.items) |item| std.debug.print("{s}\n", .{item.key});
}
