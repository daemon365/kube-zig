const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .method = .GET,
        .path = "/api/v1/namespaces/demo/pods/example/log?container=app&tailLines=10",
        .reply =
        \\ready
        ,
    }} };
    const rest = fake.rest(init.gpa);

    const pods = rest.dynamic(kube.api.Pod.resource, "demo");
    var response = try pods.logs("example", .{ .container = "app", .tailLines = 10 });
    defer response.deinit();

    try kube.client.check(response.status);
    std.debug.print("{s}\n", .{response.body});

    try fake.verify();
}
