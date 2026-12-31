const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .method = .PATCH,
        .path = "/apis/apps/v1/namespaces/demo/deployments/web?dryRun=All",
        .reply =
        \\{"spec":{"replicas":3}}
        ,
    }} };
    const rest = fake.rest(init.gpa);

    const deployments = rest.typed(kube.api.Deployment, "demo");
    const updated = try deployments.patch("web", .merge,
        \\{"metadata":{"resourceVersion":"last-seen"},"spec":{"replicas":3}}
    , .{ .dryRun = .All });
    defer updated.deinit();

    std.debug.print("replicas={d}\n", .{updated.value.spec.?.replicas.?});

    try fake.verify();
}
