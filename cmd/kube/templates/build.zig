const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const kube = for (b.available_deps) |dep| {
        if (std.mem.eql(u8, dep[0], "kube"))
            break b.dependency("kube", .{ .target = target, .optimize = optimize }).module("kube");
    } else b.createModule(.{ .root_source_file = b.path("vendor/kube/root.zig"), .target = target, .optimize = optimize });
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "kube", .module = kube }},
    });
    const exe = b.addExecutable(.{ .name = "operator", .root_module = module });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Emit manifests as newline-delimited JSON").dependOn(&run.step);
    b.step("test", "Check resource definitions").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
}
