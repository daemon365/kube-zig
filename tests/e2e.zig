//! Real TCP on ephemeral loopback. Does not load cluster credentials.

const std = @import("std");
const kube = @import("kube");
const t = std.testing;
const io = t.io;
const list = "/api/v1/namespaces/dev/configmaps?limit=500";
const base = "/api/v1/namespaces/dev/configmaps?resourceVersion=";
const tail = "&timeoutSeconds=20&watch=true&allowWatchBookmarks=true";
const Step = struct { target: []const u8, code: std.http.Status = .ok, body: []const u8 };

fn serve(server: *std.Io.net.Server) !void {
    const steps = [_]Step{
        .{ .target = list, .body =
        \\{"metadata":{"resourceVersion":"first"},"items":[]}
        },
        .{ .target = base ++ "first" ++ tail, .body =
        \\{"type":"ADDED","object":{"metadata":{"name":"one","namespace":"dev","uid":"a","resourceVersion":"two/3"}}}
        },
        .{ .target = base ++ "two%2F3" ++ tail, .body =
        \\{"type":"BOOKMARK","object":{"metadata":{"resourceVersion":"token+"}}}
        },
        .{ .target = base ++ "token%2B" ++ tail, .code = .gone, .body =
        \\{"code":410,"reason":"Expired"}
        },
        .{ .target = list, .body =
        \\{"metadata":{"resourceVersion":"new"},"items":[]}
        },
        .{ .target = base ++ "new" ++ tail, .code = .forbidden, .body = "{}" },
    };
    for (steps) |step| {
        const socket = try server.accept(io);
        defer socket.close(io);
        var rb: [4096]u8 = undefined;
        var wb: [4096]u8 = undefined;
        var in = socket.reader(io, &rb);
        var out = socket.writer(io, &wb);
        var s = std.http.Server.init(&in.interface, &out.interface);
        var req = try s.receiveHead();
        try t.expectEqualStrings(step.target, req.head.target);
        try req.respond(step.body, .{ .status = step.code, .keep_alive = false });
    }
}

test "HTTP ListWatch reconnects at bookmark then relists after 410" {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serve, .{&server});
    defer _ = serving.cancel(io) catch {};
    const url = try std.fmt.allocPrint(t.allocator, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer t.allocator.free(url);
    var http = try kube.transport.Client.init(t.allocator, io, .{ .server = url, .timeout_ms = 2000 });
    defer http.deinit();
    var cache = kube.cache.SharedInformer.init(t.allocator, io, &.{});
    defer cache.deinit();
    const runner = struct {
        fn run(informer: *kube.cache.SharedInformer, c: *kube.transport.Client) !void {
            try informer.run(c, .{ .resource = kube.api.ConfigMap.resource, .namespace = "dev" }, .{});
        }
    };

    const Result = union(enum) { watch: anyerror!void, timer: std.Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var race = std.Io.Select(Result).init(io, &buffer);
    defer race.cancelDiscard();
    try race.concurrent(.timer, std.Io.sleep, .{ io, .fromSeconds(12), .awake });
    try race.concurrent(.watch, runner.run, .{ &cache, &http });
    switch (try race.await()) {
        .timer => return error.Timeout,
        .watch => |r| try t.expectError(error.Forbidden, r),
    }
    try serving.await(io);
    try t.expectEqual(2, cache.lists);
    try t.expectEqual(3, cache.reconnects);
    try t.expectEqual(0, cache.count());
    const version = (try cache.lastSyncResourceVersion(t.allocator)).?;
    defer t.allocator.free(version);
    try t.expectEqualStrings("new", version);
}
