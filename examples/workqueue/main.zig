//! Offline workqueue example with one transient reconciliation failure.

const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var queue = kube.workqueue.Queue.init(init.gpa, init.io, .{ .max_retries = 3 });
    defer queue.deinit();

    // The two notifications refer to one logical resource.
    try queue.add("default/example");
    try queue.add("default/example");

    while (try queue.getFor(5 * std.time.ns_per_s)) |key| {
        defer queue.done(key);
        if (queue.numRequeues(key) == 0) {
            std.debug.print("retry {s}\n", .{key});
            if (!try queue.addRateLimited(key)) {
                queue.forget(key);
                return error.RetriesExhausted;
            }
            continue;
        }
        queue.forget(key);
        std.debug.print("reconciled {s}\n", .{key});
        queue.shutDown();
    }
    try queue.shutDownWithDrain();
    const counts = queue.metrics();
    if (counts.completed != 2 or counts.retries != 1) return error.UnexpectedWorkCount;
}
