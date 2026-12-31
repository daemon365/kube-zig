const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedConfigPathAndContext;

    var config = try kube.config.load(init.gpa, init.io, init.environ_map, .{
        .path = args[1],
        .context = args[2],
    });
    defer config.deinit();

    var http = try kube.transport.Client.init(init.gpa, init.io, config.value);
    defer http.deinit();

    const rest = kube.RESTClient.init(init.gpa, &http);
    const pods = rest.typed(kube.api.Pod, config.value.namespace);
    const page = try pods.list(.{ .limit = 100 });
    defer page.deinit();

    std.debug.print("First page contains {d} Pods\n", .{page.value.items.len});
}
