const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .method = .PATCH,
        .path = "/api/v1/namespaces/demo/configmaps/settings?dryRun=All&fieldManager=example&force=false",
        .reply =
        \\{"metadata":{"name":"settings"}}
        ,
    }} };
    const rest = fake.rest(init.gpa);

    const maps = rest.typed(kube.api.ConfigMap, "demo");
    const applied = try maps.apply("settings", .{
        .apiVersion = "v1",
        .kind = "ConfigMap",
        .metadata = .{ .name = "settings", .namespace = "demo" },
        .immutable = true,
    }, .{ .fieldManager = "example", .force = false, .dryRun = .All });
    defer applied.deinit();

    std.debug.print("{s}\n", .{applied.value.metadata.?.name.?});

    try fake.verify();
}
