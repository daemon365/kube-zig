const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .method = .GET,
        .path = "/apis/infra.example.com/v1/namespaces/demo/gpuclusters/east",
        .reply =
        \\{"spec":{"model":"test-device"}}
        ,
    }} };
    const rest = fake.rest(init.gpa);

    const clusters = rest.dynamic(.{
        .group = "infra.example.com",
        .version = "v1",
        .plural = "gpuclusters",
        .kind = "GPUCluster",
        .list_kind = "GPUClusterList",
        .namespaced = true,
    }, "demo");

    var response = try clusters.get("east", .{});
    defer response.deinit();
    try kube.client.check(response.status);

    const doc = try kube.machinery.decode(init.gpa, response.body);
    defer doc.deinit();
    const spec = kube.machinery.field(doc.value, "spec") orelse return error.MissingSpec;
    std.debug.print("{s}\n", .{kube.machinery.string(spec, "model") orelse "unknown"});

    try fake.verify();
}
