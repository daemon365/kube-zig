const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .method = .DELETE,
        .path = "/api/v1/namespaces/demo/configmaps/old",
        .reply =
        \\{"status":"Success"}
        ,
    }} };
    const rest = fake.rest(init.gpa);

    const maps = rest.typed(kube.api.ConfigMap, "demo");
    try maps.delete("old", .{
        .dryRun = &.{"All"},
        .preconditions = .{ .uid = "original-uid" },
        .propagationPolicy = "Background",
    });

    try fake.verify();
}
