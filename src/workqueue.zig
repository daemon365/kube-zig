//! Thread-safe keyed work queue. Ready, processing and scheduled work are
//! independent states. Only one worker at a time can hold a particular key.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const policies = @import("workqueue/limiters.zig");

pub const ItemExponentialFailureRateLimiter = policies.ItemExponentialFailureRateLimiter;
pub const ItemFastSlowRateLimiter = policies.ItemFastSlowRateLimiter;
pub const BucketRateLimiter = policies.BucketRateLimiter;
pub const MaxOfRateLimiter = policies.MaxOfRateLimiter;
pub const WithMaxWaitRateLimiter = policies.WithMaxWaitRateLimiter;
pub const DefaultControllerRateLimiter = policies.DefaultControllerRateLimiter;

/// Copies string keys before returning from add. A key returned by get is
/// borrowed until the matching done call.
pub const Queue = TypedQueue([]const u8);

/// A snapshot under the queue lock. Durations are cumulative nanoseconds.
pub const Metrics = struct {
    depth: usize = 0,
    processing: usize = 0,
    delayed: usize = 0,
    adds: u64 = 0,
    retries: u64 = 0,
    exhausted: u64 = 0,
    gets: u64 = 0,
    completed: u64 = 0,
    latency_ns: u128 = 0,
    processing_ns: u128 = 0,
};

/// A node has separate positions in the ready and timer heaps. Decreasing
/// a deadline or raising a priority only sifts upwards and never allocates.
const Position = struct {
    index: ?usize = null,
    rank: i96 = 0,
    order: u64 = 0,

    fn before(self: Position, other: Position) bool {
        return if (self.rank == other.rank) self.order < other.order else self.rank < other.rank;
    }
};

fn Heap(comptime E: type, comptime field: []const u8) type {
    return struct {
        const Self = @This();
        nodes: std.ArrayList(*E) = .empty,

        fn pos(e: *E) *Position {
            return &@field(e, field);
        }

        fn put(self: *Self, i: usize, e: *E) void {
            self.nodes.items[i] = e;
            pos(e).index = i;
        }

        fn first(self: Self) ?*E {
            return if (self.nodes.items.len > 0) self.nodes.items[0] else null;
        }

        fn promote(self: *Self, e: *E) void {
            var i = pos(e).index orelse self.nodes.items.len;
            if (pos(e).index == null) self.nodes.appendAssumeCapacity(e);
            while (i != 0) {
                const parent = (i - 1) / 2;
                const p = self.nodes.items[parent];
                if (!pos(e).before(pos(p).*)) break;
                self.put(i, p);
                i = parent;
            }
            self.put(i, e);
        }

        fn pop(self: *Self) ?*E {
            const e = self.first() orelse return null;
            pos(e).index = null;
            const last = self.nodes.pop().?;
            const a = self.nodes.items;
            if (a.len == 0) return e;
            var i: usize = 0;
            while (2 * i + 1 < a.len) {
                var next = 2 * i + 1;
                if (next + 1 < a.len and pos(a[next + 1]).before(pos(a[next]).*)) next += 1;
                if (!pos(a[next]).before(pos(last).*)) break;
                self.put(i, a[next]);
                i = next;
            }
            self.put(i, last);
            return e;
        }
    };
}

/// FIFO by default, with optional priority, delayed and rate-limited adds.
/// T must be a value key suitable for std.AutoHashMap or exactly []const u8.
/// Any pointers inside a value key remain caller-owned.
pub fn TypedQueue(comptime T: type) type {
    return QueueWithLimiter(T, DefaultControllerRateLimiter);
}

/// Custom retry policy. Limiter.when(previous_failures: u32, now_ns: i96)
/// returns a delay in nanoseconds. The queue owns the policy value.
pub fn QueueWithLimiter(comptime T: type, comptime Limiter: type) type {
    return struct {
        const Self = @This();
        const strings = T == []const u8;
        const Map = if (strings) std.StringHashMapUnmanaged(*Entry) else std.AutoHashMapUnmanaged(T, *Entry);
        const Entry = struct {
            key: T,
            ready: Position = .{},
            timer: Position = .{},
            dirty: bool = false,
            processing: bool = false,
            failures: u32 = 0,
            queued: i96 = 0,
            started: i96 = 0,
        };

        pub const Options = if (Limiter == DefaultControllerRateLimiter) struct {
            max_retries: ?u32 = null,
            limiter: Limiter = .{ .a = .{}, .b = .{} },
        } else struct {
            max_retries: ?u32 = null,
            limiter: Limiter,
        };

        pub const AddError = Allocator.Error || error{ShutDown};
        const WaitError = Io.Cancelable || error{Timeout};

        allocator: Allocator,
        io: Io,
        options: Options,
        mutex: Io.Mutex = .init,
        changed: Io.Condition = .init,
        drained: Io.Condition = .init,
        entries: Map = .empty,
        ready: Heap(Entry, "ready") = .{},
        timers: Heap(Entry, "timer") = .{},
        sequence: u64 = 0,
        closed: bool = false,
        counters: Metrics = .{},

        /// No tasks are started. Consumers wait on the earliest deadline.
        pub fn init(allocator: Allocator, io: Io, options: Options) Self {
            return .{ .allocator = allocator, .io = io, .options = options };
        }

        /// Call only after all producers and workers have joined.
        pub fn deinit(self: *Self) void {
            std.debug.assert(self.counters.processing == 0);
            var it = self.entries.valueIterator();
            while (it.next()) |e| self.destroy(e.*);
            self.entries.deinit(self.allocator);
            self.ready.nodes.deinit(self.allocator);
            self.timers.nodes.deinit(self.allocator);
            self.* = undefined;
        }

        fn now(self: *Self) i96 {
            return Io.Clock.awake.now(self.io).nanoseconds;
        }

        fn next(self: *Self) u64 {
            self.sequence +%= 1;
            return self.sequence;
        }

        fn destroy(self: *Self, e: *Entry) void {
            if (strings) self.allocator.free(e.key);
            self.allocator.destroy(e);
        }

        fn releaseUnused(self: *Self, e: *Entry) void {
            if (e.dirty or e.processing or e.timer.index != null or e.failures != 0) return;
            const removed = self.entries.remove(e.key);
            std.debug.assert(removed);
            self.destroy(e);
        }

        // Reserve one slot per live key in both heaps. No error path remains
        // after publishing an entry, including Done after a concurrent Add.
        fn acquire(self: *Self, key: T) AddError!*Entry {
            if (self.closed) return error.ShutDown;
            if (self.entries.get(key)) |e| return e;
            const count = @as(usize, self.entries.count()) + 1;
            try self.ready.nodes.ensureTotalCapacity(self.allocator, count);
            try self.timers.nodes.ensureTotalCapacity(self.allocator, count);
            try self.entries.ensureUnusedCapacity(self.allocator, 1);
            const e = try self.allocator.create(Entry);
            errdefer self.allocator.destroy(e);
            e.* = .{ .key = if (strings) try self.allocator.dupe(u8, key) else key };
            self.entries.putAssumeCapacityNoClobber(e.key, e);
            return e;
        }

        fn mark(self: *Self, e: *Entry, priority: i32, at: i96) void {
            const rank = -@as(i96, priority);
            if (e.dirty) {
                if (rank >= e.ready.rank) return;
                e.ready.rank = rank;
                if (!e.processing) self.ready.promote(e);
                return;
            }
            e.dirty = true;
            e.queued = at;
            e.ready = .{ .rank = rank, .order = self.next() };
            self.counters.adds +|= 1;
            if (!e.processing) {
                self.ready.promote(e);
                self.changed.signal(self.io);
            }
        }

        fn schedule(self: *Self, e: *Entry, delay_ns: u64, at: i96) void {
            if (delay_ns == 0) return self.mark(e, 0, at);
            const due = at + delay_ns;
            if (e.timer.index != null and due >= e.timer.rank) return;
            e.timer.rank = due;
            e.timer.order = self.next();
            self.timers.promote(e);
            if (e.timer.index == 0) self.changed.broadcast(self.io);
        }

        fn advance(self: *Self, at: i96) void {
            while (self.timers.first()) |e| {
                if (e.timer.rank > at) break;
                _ = self.timers.pop();
                self.mark(e, 0, e.timer.rank);
            }
        }

        /// Deduplicate a key. Adds during processing coalesce into one rerun.
        pub fn add(self: *Self, key: T) AddError!void {
            try self.addPriority(key, 0);
        }

        /// Higher values run first. Equal priorities preserve insertion order.
        /// A duplicate can raise, but never lower, a pending priority.
        pub fn addPriority(self: *Self, key: T, priority: i32) AddError!void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const e = try self.acquire(key);
            const at = self.now();
            self.advance(at);
            self.mark(e, priority, at);
        }

        /// Schedule a future add. Keeps the earliest pending timer per key.
        /// An immediate add does not cancel an existing future reservation.
        pub fn addAfter(self: *Self, key: T, delay_ns: u64) AddError!void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const e = try self.acquire(key);
            const at = self.now();
            self.advance(at);
            self.schedule(e, delay_ns, at);
        }

        /// False indicates an exhausted retry budget. Call forget to clear
        /// history after success or abandonment.
        pub fn addRateLimited(self: *Self, key: T) AddError!bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const e = try self.acquire(key);
            const at = self.now();
            self.advance(at);
            if (e.failures >= (self.options.max_retries orelse std.math.maxInt(u32))) {
                self.counters.exhausted +|= 1;
                self.releaseUnused(e);
                return false;
            }

            const delay = self.options.limiter.when(e.failures, at);
            e.failures += 1;
            self.counters.retries +|= 1;
            self.schedule(e, delay, at);
            return true;
        }

        /// Clear failure history. Scheduled and dirty work remains pending.
        pub fn forget(self: *Self, key: T) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const e = self.entries.get(key) orelse return;
            e.failures = 0;
            self.releaseUnused(e);
        }

        /// Count accepted retry reservations since the last forget.
        pub fn numRequeues(self: *Self, key: T) u32 {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return if (self.entries.get(key)) |e| e.failures else 0;
        }

        fn take(self: *Self, at: i96) ?T {
            self.advance(at);
            const e = self.ready.pop() orelse return null;
            e.dirty = false;
            e.processing = true;
            e.started = at;
            self.counters.gets +|= 1;
            self.counters.processing += 1;
            self.counters.latency_ns +|= @intCast(at - e.queued);
            return e.key;
        }

        /// Return immediately, borrowing a key until done, or null if empty.
        pub fn tryGet(self: *Self) ?T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.take(self.now());
        }

        /// Wait until a key is ready. Null means shutdown with no ready keys.
        /// Every non-null result requires exactly one call to done.
        pub fn get(self: *Self) Io.Cancelable!?T {
            return self.waitForKey(null) catch |err| switch (err) {
                error.Timeout => unreachable,
                error.Canceled => return error.Canceled,
            };
        }

        /// As get, returning error.Timeout if no key arrives within timeout_ns.
        pub fn getFor(self: *Self, timeout_ns: u64) WaitError!?T {
            return self.waitForKey(self.now() + timeout_ns);
        }

        fn deadline(at: i96) Io.Timeout {
            return .{ .deadline = Io.Timestamp.fromNanoseconds(at).withClock(.awake) };
        }

        fn waitForKey(self: *Self, until: ?i96) WaitError!?T {
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            while (true) {
                try self.io.checkCancel();
                const at = self.now();
                if (self.take(at)) |key| return key;
                if (self.closed) return null;
                if (until) |end| if (at >= end) return error.Timeout;
                var wake = until;
                if (self.timers.first()) |e| wake = @min(wake orelse e.timer.rank, e.timer.rank);
                self.changed.waitTimeout(self.io, &self.mutex, if (wake) |w| deadline(w) else .none) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Timeout => continue,
                };
            }
        }

        /// End exclusive processing. This operation neither fails nor allocates.
        pub fn done(self: *Self, key: T) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const e = self.entries.get(key).?;
            std.debug.assert(e.processing);
            const at = self.now();
            self.advance(at);
            self.counters.processing -= 1;
            self.counters.completed +|= 1;
            self.counters.processing_ns +|= @intCast(at - e.started);
            e.processing = false;
            if (e.dirty) {
                e.ready.order = self.next();
                self.ready.promote(e);
                self.changed.signal(self.io);
            } else {
                self.releaseUnused(e);
            }
            if (self.closed and self.isDrained()) self.drained.broadcast(self.io);
        }

        /// Number of ready keys, excluding in-flight and future work.
        pub fn len(self: *Self) usize {
            return self.metrics().depth;
        }

        /// Consistent, low-cardinality queue statistics.
        pub fn metrics(self: *Self) Metrics {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.advance(self.now());
            var m = self.counters;
            m.depth = self.ready.nodes.items.len;
            m.delayed = self.timers.nodes.items.len;
            return m;
        }

        /// Reject further adds, drop future timers and wake waiting workers.
        /// Ready and already dirty keys can still be processed.
        pub fn shutDown(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closed) return;
            self.closed = true;
            self.advance(self.now());
            while (self.timers.pop()) |e| self.releaseUnused(e);
            self.changed.broadcast(self.io);
        }

        fn isDrained(self: *Self) bool {
            return self.ready.nodes.items.len == 0 and self.counters.processing == 0;
        }

        /// Close, then wait for workers to finish all accepted ready work.
        /// The caller must keep workers running until the wait completes.
        pub fn shutDownWithDrain(self: *Self) Io.Cancelable!void {
            self.shutDown();
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            while (!self.isDrained()) try self.drained.wait(self.io, &self.mutex);
        }

        /// A timeout leaves the queue closed. Join workers before deinit.
        pub fn shutDownWithDrainFor(self: *Self, timeout_ns: u64) WaitError!void {
            const end = deadline(self.now() + timeout_ns);
            self.shutDown();
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            while (!self.isDrained()) try self.drained.waitTimeout(self.io, &self.mutex, end);
        }
    };
}

test "owned string keys, dirty coalescing, FIFO and priority" {
    var q = Queue.init(std.testing.allocator, std.testing.io, .{});
    defer q.deinit();
    var key: [2]u8 = "ab".*;
    try q.add(&key);
    key[1] = 'c';
    try q.add("ab");
    try q.add("first");
    try q.addPriority("first", 1);
    try q.addPriority("later", -1);
    try std.testing.expectEqual(3, q.len());
    const first = (try q.get()).?;
    try std.testing.expectEqualStrings("first", first);
    try q.add(first);
    try q.add("first");
    try std.testing.expectEqual(2, q.len());
    q.done(first);
    for ([_][]const u8{ "ab", "first", "later" }) |want| {
        const item = q.tryGet().?;
        defer q.done(item);
        try std.testing.expectEqualStrings(want, item);
    }
    try std.testing.expectEqual(0, q.entries.count());
    try q.shutDownWithDrain();
    try std.testing.expect((try q.get()) == null);
    try std.testing.expectError(error.ShutDown, q.add("x"));
    try std.testing.expectError(error.ShutDown, q.addAfter("x", 1));
    try std.testing.expectError(error.ShutDown, q.addRateLimited("x"));
}

test "earliest timer wins, due timers coalesce with in-flight changes" {
    var q = TypedQueue(u8).init(std.testing.allocator, std.testing.io, .{});
    defer q.deinit();
    // Drive the internal scheduling clock explicitly, without sleeps.
    const start = q.now() - 100;
    const a = try q.acquire(1);
    const b = try q.acquire(2);
    q.schedule(a, 80, start);
    q.schedule(b, 60, start);
    q.schedule(a, 40, start);
    q.schedule(a, 50, start);
    try std.testing.expectEqual(2, q.timers.nodes.items.len);
    try std.testing.expectEqual(null, q.take(start + 39));
    try std.testing.expectEqual(1, q.take(start + 40).?);
    q.schedule(a, 2, start + 40);
    q.advance(start + 42);
    try std.testing.expectEqual(null, q.take(start + 42));
    try std.testing.expectEqual(2, q.take(start + 60).?);
    q.done(1);
    q.done(2);
    try std.testing.expectEqual(1, q.tryGet().?);
    q.done(1);
    try std.testing.expectEqual(0, q.entries.count());
}

test "timed waits, cancellation, earlier deadline and closure" {
    var q = Queue.init(std.testing.allocator, std.testing.io, .{});
    defer q.deinit();
    try std.testing.expectError(error.Timeout, q.getFor(std.time.ns_per_ms));
    var canceled = try q.io.concurrent(Queue.get, .{&q});
    try std.testing.expectError(error.Canceled, canceled.cancel(q.io));
    try q.addAfter("later", 3600 * std.time.ns_per_s);
    var waiting = try q.io.concurrent(Queue.getFor, .{ &q, 5 * std.time.ns_per_s });
    errdefer _ = waiting.cancel(q.io) catch null;
    try q.addAfter("sooner", std.time.ns_per_ms);
    const k = (try waiting.await(q.io)).?;
    try std.testing.expectEqualStrings("sooner", k);
    try std.testing.expectError(error.Timeout, q.shutDownWithDrainFor(std.time.ns_per_ms));
    q.done(k);
    try q.shutDownWithDrainFor(0);
    try std.testing.expectEqual(0, q.metrics().delayed);
    try std.testing.expectEqual(0, q.entries.count());
}

test "retry budget, forget, delayed and immediate work coexist" {
    const Q = QueueWithLimiter(u8, ItemFastSlowRateLimiter);
    var q = Q.init(std.testing.allocator, std.testing.io, .{
        .max_retries = 2,
        .limiter = .{ .fast_ns = 0, .slow_ns = 3600 * std.time.ns_per_s, .fast_attempts = 1 },
    });
    defer q.deinit();
    try std.testing.expect(try q.addRateLimited(1));
    try std.testing.expectEqual(1, q.tryGet().?);
    try std.testing.expect(try q.addRateLimited(1));
    try std.testing.expect(!try q.addRateLimited(1));
    try std.testing.expectEqual(2, q.numRequeues(1));
    q.done(1);
    try std.testing.expectEqual(null, q.tryGet());
    q.forget(1);
    try std.testing.expectEqual(0, q.numRequeues(1));
    try q.add(1);
    try std.testing.expectEqual(1, q.tryGet().?);
    q.done(1);
    const m = q.metrics();
    try std.testing.expectEqual(1, m.delayed);
    try std.testing.expectEqual(2, m.completed);
    try std.testing.expectEqual(2, m.retries);
    try std.testing.expectEqual(1, m.exhausted);
    try std.testing.expectEqual(0, m.processing);
    q.shutDown();
    try std.testing.expectEqual(0, q.entries.count());
}

test "default retry policy, zero budget and bookkeeping lifecycle" {
    var q = Queue.init(std.testing.allocator, std.testing.io, .{ .max_retries = 0 });
    defer q.deinit();
    try std.testing.expect(!try q.addRateLimited("x"));
    try std.testing.expectEqual(0, q.entries.count());
    var normal = Queue.init(std.testing.allocator, std.testing.io, .{});
    defer normal.deinit();
    try std.testing.expect(try normal.addRateLimited("key"));
    const k = (try normal.getFor(5 * std.time.ns_per_s)).?;
    try std.testing.expectEqual(1, normal.numRequeues(k));
    normal.done(k);
    try std.testing.expectEqual(1, normal.entries.count());
    normal.forget("key");
    try std.testing.expectEqual(0, normal.entries.count());
}

fn exerciseAllocations(a: Allocator) !void {
    var q = Queue.init(a, std.testing.io, .{});
    defer q.deinit();
    try q.add("held");
    const current = q.tryGet().?;
    defer q.done(current);
    try q.add(current);
    for (0..17) |i| {
        const k: [1]u8 = .{@intCast(i)};
        errdefer std.debug.assert(q.entries.count() == i + 1 and q.entries.get(&k) == null);
        if (i % 2 == 0) try q.addAfter(&k, 100 * std.time.ns_per_s) else _ = try q.addRateLimited(&k);
    }
    try std.testing.expectEqual(18, q.entries.count());
}

test "every allocation failure leaves no partially installed key or leak" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseAllocations, .{});
}

// Independent state machine with a linear ready list. Each byte selects
// add, take, or finish and one of 16 keys.
fn runModel(ops: []const u8) !void {
    var q = TypedQueue(u8).init(std.testing.allocator, std.testing.io, .{});
    defer q.deinit();
    const State = enum { idle, waiting, busy, again };
    var state: [16]State = @splat(.idle);
    var ready: [16]u8 = undefined;
    var count: usize = 0;
    for (ops) |op| {
        const k = op & 15;
        switch ((op >> 4) % 4) {
            0, 1 => {
                try q.add(k);
                switch (state[k]) {
                    .idle => {
                        state[k] = .waiting;
                        ready[count] = k;
                        count += 1;
                    },
                    .busy => state[k] = .again,
                    .again, .waiting => {},
                }
            },
            2 => {
                if (count == 0) {
                    try std.testing.expectEqual(null, q.tryGet());
                } else {
                    const next_key = ready[0];
                    try std.testing.expectEqual(next_key, q.tryGet().?);
                    try std.testing.expectEqual(.waiting, state[next_key]);
                    state[next_key] = .busy;
                    count -= 1;
                    std.mem.copyForwards(u8, ready[0..count], ready[1 .. count + 1]);
                }
            },
            3 => if (state[k] == .busy or state[k] == .again) {
                q.done(k);
                if (state[k] == .again) {
                    state[k] = .waiting;
                    ready[count] = k;
                    count += 1;
                } else state[k] = .idle;
            },
            else => unreachable,
        }
        try std.testing.expectEqual(count, q.len());
    }
    for (state, 0..) |s, k| {
        if (s == .busy or s == .again) q.done(@intCast(k));
    }
    q.shutDown();
    while (try q.get()) |k| q.done(k);
    try std.testing.expectEqual(0, q.entries.count());
}

test "compare queue against reference state machine over 50k operations" {
    var ops: [50000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    prng.random().bytes(&ops);
    try runModel(&ops);
}

test "fuzz queue transitions" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            try runModel(buf[0..smith.slice(&buf)]);
        }
    }.one, .{ .corpus = &.{"\x00\x20\x00\x30\x20\x30"} });
}

test "four workers and concurrent producers: single ownership and drain" {
    const Q = TypedQueue(u8);
    const Stress = struct {
        q: *Q,
        active: [32]std.atomic.Value(bool) = @splat(.init(false)),
        counts: [32]std.atomic.Value(u32) = @splat(.init(0)),
        violation: std.atomic.Value(bool) = .init(false),

        fn worker(s: *@This()) Io.Cancelable!void {
            while (try s.q.get()) |key| {
                defer s.q.done(key);
                if (s.active[key].swap(true, .seq_cst)) s.violation.store(true, .seq_cst);
                _ = s.counts[key].fetchAdd(1, .monotonic);
                if (!s.active[key].swap(false, .seq_cst)) s.violation.store(true, .seq_cst);
            }
        }

        fn produce(s: *@This(), seed: usize) Io.Cancelable!void {
            for (0..25000) |i| {
                if (i % 256 == 0) try s.q.io.checkCancel();
                s.q.add(@intCast((i + seed) % 32)) catch {
                    s.violation.store(true, .seq_cst);
                    return;
                };
            }
        }
    };
    var q = Q.init(std.testing.allocator, std.testing.io, .{});
    defer q.deinit();
    var stress: Stress = .{ .q = &q };
    var workers: Io.Group = .init;
    defer workers.cancel(q.io);
    var producers: Io.Group = .init;
    defer producers.cancel(q.io);
    for (0..4) |_| try workers.concurrent(q.io, Stress.worker, .{&stress});
    for (0..4) |i| try producers.concurrent(q.io, Stress.produce, .{ &stress, i });
    try producers.await(q.io);
    try q.shutDownWithDrainFor(30 * std.time.ns_per_s);
    try workers.await(q.io);
    try std.testing.expect(!stress.violation.load(.seq_cst));
    var total: u64 = 0;
    for (&stress.counts) |*counter| {
        const n = counter.load(.monotonic);
        try std.testing.expect(n > 0);
        total += n;
    }

    const m = q.metrics();
    try std.testing.expectEqual(total, m.adds);
    try std.testing.expectEqual(total, m.gets);
    try std.testing.expectEqual(total, m.completed);
    try std.testing.expectEqual(0, q.entries.count());
}
