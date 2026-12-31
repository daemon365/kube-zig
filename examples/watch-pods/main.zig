const std = @import("std");
const kube = @import("kube");

const Handler = struct {
    pub fn onEvent(_: *@This(), event: kube.watch.Event) !void {
        if (event.type == .ERROR) return error.WatchError;
        std.debug.print("{s} rv={s}\n", .{ @tagName(event.type), try event.resourceVersion() });
    }
};

pub fn main(init: std.process.Init) !void {
    var stream = std.Io.Reader.fixed(
        \\{"type":"ADDED","object":{"kind":"Pod","metadata":{"name":"web","resourceVersion":"rv-a"}}}
        \\{"type":"BOOKMARK","object":{"metadata":{"resourceVersion":"rv-b"}}}
    );
    var handler: Handler = .{};

    try kube.watch.consume(init.gpa, &stream, 1 << 20, &handler);
}
