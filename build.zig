const std = @import("std");

const Minor = enum {
    @"1.35",
    @"1.36",
    @"1.37",
    @"1.38",

    fn release(self: Minor) []const u8 {
        return switch (self) {
            .@"1.35" => "1.35.12",
            .@"1.36" => "1.36.8",
            .@"1.37" => "1.37.4",
            .@"1.38" => "1.38.0",
        };
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const minor = b.option(Minor, "kubernetes", "Kubernetes API minor (default 1.38)") orelse .@"1.38";
    const release = minor.release();
    const swagger = b.path(b.fmt("spec/v{s}.json", .{release}));

    const gen = b.createModule(.{ .root_source_file = b.path("cmd/codegen/main.zig"), .target = b.graph.host });
    const codegen = b.addExecutable(.{ .name = "kube-codegen", .root_module = gen });
    const runner = b.addRunArtifact(codegen);
    runner.addFileArg(swagger);
    const output = runner.addOutputFileArg("api.zig");
    runner.addDirectoryArg(b.path(b.fmt("spec/v{s}-proto", .{release})));

    const codegen_step = b.step("codegen", "Regenerate Kubernetes API models");
    var source = b.path("src/root.zig");
    var models = b.path("src/api.zig");
    if (minor == .@"1.38") {
        const update = b.addUpdateSourceFiles();
        update.addCopyFileToSource(output, "src/api.zig");
        codegen_step.dependOn(&update.step);
    } else {
        // Keep the checked-in default and concurrent dependency builds independent.
        const tree = b.addWriteFiles();
        const dir = tree.addCopyDirectory(b.path("src"), "src", .{
            .exclude_extensions = &.{ "api.zig", "release.zig" },
        });
        models = tree.addCopyFile(output, "src/api.zig");
        _ = tree.add("src/release.zig", b.fmt("pub const version = \"{s}\";\n", .{release}));
        source = dir.path(b, "root.zig");
        const install = b.addInstallFile(output, b.fmt("api/v{s}.zig", .{release}));
        codegen_step.dependOn(&install.step);
    }

    const kube = b.addModule("kube", .{ .root_source_file = source, .target = target, .optimize = optimize });
    kube.addImport("yaml", b.createModule(.{
        .root_source_file = b.path("vendor/yaml/yaml.zig"),
        .target = target,
        .optimize = optimize,
    }));

    const tests = b.addTest(.{ .root_module = kube });
    const unit = b.step("test-unit", "Run library unit tests");
    unit.dependOn(&b.addRunArtifact(tests).step);
    const all = b.step("test", "Run isolated offline tests");
    all.dependOn(unit);

    const check = b.step("check", "Check formatting and compile tests");
    check.dependOn(&tests.step);
    check.dependOn(&b.addFmt(.{ .paths = &.{ b.path("src"), b.path("cmd"), b.path("tests"), b.path("examples"), b.path("benchmarks"), b.path("build.zig") }, .check = true }).step);

    const lib = b.addLibrary(.{ .name = "kube", .root_module = kube });
    const docs = b.addInstallDirectory(.{ .source_dir = lib.getEmittedDocs(), .install_dir = .prefix, .install_subdir = "docs" });
    b.step("docs", "Generate API documentation").dependOn(&docs.step);

    const cli = b.createModule(.{ .root_source_file = b.path("cmd/kube/main.zig"), .target = target, .optimize = optimize });
    cli.addImport("kube", kube);
    cli.addAnonymousImport("sdk_api", .{ .root_source_file = models });
    cli.addAnonymousImport("sdk_crd", .{ .root_source_file = b.path("src/crd.zig") });
    cli.addAnonymousImport("sdk_license", .{ .root_source_file = b.path("LICENSE") });
    cli.addAnonymousImport("sdk_notice", .{ .root_source_file = b.path("NOTICE") });
    b.installArtifact(b.addExecutable(.{ .name = "kube-zig", .root_module = cli }));
    const cli_tests = b.addTest(.{ .root_module = cli });
    unit.dependOn(&b.addRunArtifact(cli_tests).step);
    check.dependOn(&cli_tests.step);

    unit.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gen })).step);

    const offline = b.step("test-examples", "Run all offline examples");
    const examples = b.step("examples", "Compile and install examples");
    for ([_][]const u8{
        "admission-webhook",
        "configmap-controller",
        "conversion-webhook",
        "create-deployment",
        "custom-indexer",
        "custom-resource",
        "custom-resource-controller",
        "delete-resource",
        "deployment-controller",
        "discovery-client",
        "dra-resourceclaim-controller",
        "dynamic-client",
        "finalizer-controller",
        "get-pod",
        "gpu-operator",
        "kubernetes-events",
        "leader-election",
        "list-pods",
        "live-list",
        "metadata",
        "multi-cluster-controller",
        "pod-logs",
        "server-side-apply",
        "shared-informer",
        "update-deployment",
        "watch-pods",
        "workqueue",
    }) |name| {
        const exe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "kube", .module = kube }},
        }) });
        examples.dependOn(&b.addInstallArtifact(exe, .{}).step);
        const run = b.addRunArtifact(exe);
        if (!std.mem.eql(u8, name, "live-list")) offline.dependOn(&b.addRunArtifact(exe).step);
        run.addPassthruArgs();
        b.step(b.fmt("run-{s}", .{name}), b.fmt("Run {s}", .{name})).dependOn(&run.step);
    }

    for ([_][]const u8{ "integration", "e2e", "conformance" }) |name| {
        const suite = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "kube", .module = kube }},
        });
        if (std.mem.eql(u8, name, "conformance")) suite.addAnonymousImport("swagger", .{ .root_source_file = swagger });
        const task = b.addTest(.{ .root_module = suite });
        const step = b.step(b.fmt("test-{s}", .{name}), b.fmt("Run isolated {s} suite", .{name}));
        step.dependOn(&b.addRunArtifact(task).step);
        all.dependOn(step);
        check.dependOn(&task.step);
    }

    const bench = b.addExecutable(.{ .name = "kube-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "kube", .module = kube }},
    }) });
    b.step("bench", "Time queue and Pod decoding").dependOn(&b.addRunArtifact(bench).step);
}
