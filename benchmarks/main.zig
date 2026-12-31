//! Locally timed single-worker queue and typed Pod JSON microbenchmarks.

const std = @import("std");
const kube = @import("kube");
const Clock = std.Io.Clock;

fn report(label: []const u8, samples: []u64, elapsed: i96) void {
    std.mem.sortUnstable(u64, samples, {}, std.sort.asc(u64));
    std.debug.print("{s} n={d} elapsed_ns={d} p50_ns={d} p95_ns={d} p99_ns={d}\n", .{ label, samples.len, elapsed, samples[samples.len * 50 / 100], samples[samples.len * 95 / 100], samples[samples.len * 99 / 100] });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.gpa;
    const samples = try a.alloc(u64, 100000);
    defer a.free(samples);
    var queue = kube.workqueue.TypedQueue(u64).init(a, io, .{});
    defer queue.deinit();
    const start = Clock.awake.now(io);
    for (samples, 0..) |*sample, i| {
        const before = Clock.awake.now(io);
        try queue.add(i);
        try queue.add(i);
        const key = queue.tryGet() orelse return error.MissingItem;
        if (key != i) return error.InvalidItem;
        queue.done(key);
        sample.* = @intCast(before.durationTo(Clock.awake.now(io)).toNanoseconds());
    }
    report("queue:add+duplicate+get+done", samples, start.durationTo(Clock.awake.now(io)).toNanoseconds());
    const pod =
        \\{"apiVersion":"v1","kind":"Pod","metadata":{"name":"demo","namespace":"default","resourceVersion":"rv"},"spec":{"containers":[{"name":"server","image":"example.invalid/image:v1"}]}}
    ;
    for ([_]usize{ 1000, 10000, 100000 }) |n| {
        const begin = Clock.awake.now(io);
        for (samples[0..n]) |*sample| {
            const before = Clock.awake.now(io);
            const p = try std.json.parseFromSlice(kube.api.Pod, a, pod, .{ .allocate = .alloc_always });
            std.mem.doNotOptimizeAway(p.value.metadata.?.name.?);
            p.deinit();
            sample.* = @intCast(before.durationTo(Clock.awake.now(io)).toNanoseconds());
        }
        report("pod:decode+free", samples[0..n], begin.durationTo(Clock.awake.now(io)).toNanoseconds());
    }
}
