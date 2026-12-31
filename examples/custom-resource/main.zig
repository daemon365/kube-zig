const std = @import("std");
const kube = @import("kube");

const Spec = struct {
    deviceClassName: []const u8,
    replicas: i32 = 1,
    mode: enum { shared, exclusive } = .exclusive,
    nodeSelector: ?[]const u8 = null,

    pub const kube_schema = .{
        .deviceClassName = .{ .description = "DRA DeviceClass name", .minLength = 1 },
    };
};

const Status = struct { replicas: i32 = 0, selector: ?[]const u8 = null };
const GPUCluster = kube.crd.Resource(.{
    .group = "infra.example.com",
    .version = "v1alpha1",
    .kind = "GPUCluster",
    .plural = "gpuclusters",
    .short_names = &.{"gpuc"},
    .columns = &.{.{ .name = "Replicas", .type = .integer, .jsonPath = ".status.replicas" }},
    .scale = .{ .specReplicasPath = ".spec.replicas", .statusReplicasPath = ".status.replicas", .labelSelectorPath = ".status.selector" },
    .validations = &.{.{ .rule = "self.spec.replicas >= 0", .message = "replicas cannot be negative" }},
}, Spec, Status);

pub fn main(init: std.process.Init) !void {
    const manifest = try GPUCluster.manifestYaml(init.gpa);
    defer init.gpa.free(manifest);
    const role = try GPUCluster.rbacYaml(init.gpa, .{ .name = "gpu-observer", .namespace = "demo" });
    defer init.gpa.free(role);
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(init.io, manifest);
    try stdout.writeStreamingAll(init.io, "---\n");
    try stdout.writeStreamingAll(init.io, role);
}
