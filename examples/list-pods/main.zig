const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .method = .GET,
        .path = "/api/v1/namespaces/demo/pods?limit=100",
        .reply =
        \\{"items":[{"metadata":{"name":"example"}}]}
        ,
    }} };
    const rest = fake.rest(init.gpa);

    const pods = rest.typed(kube.api.Pod, "demo");
    const page = try pods.list(.{ .limit = 100 });
    defer page.deinit();

    for (page.value.items) |pod| {
        std.debug.print("{s}\n", .{pod.metadata.?.name.?});
    }

    try fake.verify();
}
