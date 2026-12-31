const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .method = .GET,
        .path = "/api/v1/namespaces/demo/pods/example",
        .reply =
        \\{"status":{"phase":"Running"}}
        ,
    }} };
    const rest = fake.rest(init.gpa);

    const pods = rest.typed(kube.api.Pod, "demo");
    const pod = try pods.get("example", .{});
    defer pod.deinit();

    std.debug.print("{s}\n", .{pod.value.status.?.phase.?});

    try fake.verify();
}
