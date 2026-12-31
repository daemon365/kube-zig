const std = @import("std");
const kube = @import("kube");

fn observe(ctx: *anyopaque, change: kube.cache.Change) void {
    const total: *usize = @ptrCast(@alignCast(ctx));
    total.* += 1;
    std.debug.print("{s} {s}\n", .{ @tagName(change.kind), change.current.key });
}

pub fn main(init: std.process.Init) !void {
    var first: usize = 0;
    var second: usize = 0;
    var cache = kube.cache.SharedInformer.init(init.gpa, init.io, &.{
        .{ .context = &first, .notify = observe },
        .{ .context = &second, .notify = observe },
    });
    defer cache.deinit();

    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .path = "/api/v1/pods",
        .reply =
        \\{"metadata":{"resourceVersion":"b"},"items":[{"metadata":{"name":"web","namespace":"ns","resourceVersion":"a","uid":"id"}}]}
        ,
    }} };
    const pods = fake.rest(init.gpa).dynamic(kube.api.Pod.resource, null);

    try cache.relist(pods, .{});
    try fake.verify();
    if (first != 1 or second != 1 or cache.count() != 1) return error.UnexpectedState;
}
