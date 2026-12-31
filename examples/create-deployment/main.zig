const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{.{
        .method = .POST,
        .path = "/apis/apps/v1/namespaces/demo/deployments?dryRun=All",
        .reply =
        \\{"metadata":{"name":"web"}}
        ,
    }} };
    const rest = fake.rest(init.gpa);

    const deployments = rest.typed(kube.api.Deployment, "demo");
    var labels: std.json.ArrayHashMap([]const u8) = .{};
    defer labels.map.deinit(init.gpa);
    try labels.map.put(init.gpa, "app", "web");

    const created = try deployments.create(.{
        .apiVersion = "apps/v1",
        .kind = "Deployment",
        .metadata = .{ .name = "web", .namespace = "demo" },
        .spec = .{
            .replicas = 1,
            .selector = .{ .matchLabels = labels },
            .template = .{
                .metadata = .{ .labels = labels },
                .spec = .{ .containers = &.{.{ .name = "web", .image = "example.invalid/web:v1" }} },
            },
        },
    }, .{ .dryRun = .All });
    defer created.deinit();

    std.debug.print("{s}\n", .{created.value.metadata.?.name.?});

    try fake.verify();
}
