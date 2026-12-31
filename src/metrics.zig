//! Fixed-cardinality Prometheus text exposition and optional instrumentation.
//! No names, credentials, HTTP paths or other caller-controlled labels.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Str = []const u8;
const client = @import("client.zig");
const transport = @import("transport.zig");
const cache = @import("cache.zig");
const t = std.testing;

pub const ApiMetrics = struct {
    requests: u64 = 0,
    errors: u64 = 0,
    throttled: u64 = 0,
    duration_ns: u128 = 0,
};

/// Borrow an existing REST client as a backend. Keep this adapter at a stable
/// address. Simultaneous requests require a concurrency-safe backend.
pub const MeasuredTransport = struct {
    io: Io,
    backend: client.RESTClient,
    mutex: Io.Mutex = .init,
    counters: ApiMetrics = .{},

    pub fn rest(self: *MeasuredTransport) client.RESTClient {
        return .init(self.backend.allocator, self);
    }

    pub fn request(self: *MeasuredTransport, a: A, method: std.http.Method, path: Str, body: ?Str, content_type: Str) !transport.Response {
        const start = Io.Clock.awake.now(self.io);
        const response = self.backend.send(self.backend.context, a, method, path, body, content_type);
        const elapsed = start.untilNow(self.io, .awake);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.counters.requests +|= 1;
        self.counters.duration_ns +|= @intCast(elapsed.nanoseconds);
        if (response) |r| {
            if (r.status == 429) self.counters.throttled +|= 1;
            if (r.status < 200 or r.status >= 300) self.counters.errors +|= 1;
        } else |_| {
            self.counters.errors +|= 1;
        }
        return response;
    }

    pub fn metrics(self: *MeasuredTransport) ApiMetrics {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.counters;
    }
};

pub const MemoryMetrics = struct {
    allocations: u64,
    live_bytes: usize,
};

/// Track requested bytes passing through this wrapper, excluding allocator
/// metadata. Concurrency support matches the backing allocator.
pub const CountingAllocator = struct {
    backing: A,
    allocations: std.atomic.Value(u64) = .init(0),
    live: std.atomic.Value(usize) = .init(0),

    /// Keep this wrapper at a stable address until its last allocation is freed.
    pub fn allocator(self: *CountingAllocator) A {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .free = free, .resize = resize, .remap = remap } };
    }

    /// Each counter is read atomically. Concurrent updates can occur between reads.
    pub fn metrics(self: *CountingAllocator) MemoryMetrics {
        return .{ .allocations = self.allocations.load(.monotonic), .live_bytes = self.live.load(.monotonic) };
    }

    fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(n, alignment, ra) orelse return null;
        _ = self.live.fetchAdd(n, .monotonic);
        _ = self.allocations.fetchAdd(1, .monotonic);
        return ptr;
    }

    fn adjust(self: *CountingAllocator, before: usize, after: usize) void {
        if (before < after) {
            _ = self.live.fetchAdd(after - before, .monotonic);
        } else {
            _ = self.live.fetchSub(before - after, .monotonic);
        }
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, n: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(memory, alignment, n, ra)) return false;
        self.adjust(memory.len, n);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(memory, alignment, n, ra) orelse return null;
        self.adjust(memory.len, n);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ra);
        _ = self.live.fetchSub(memory.len, .monotonic);
    }
};

/// Include only observed components. No global registry or implicit zero series.
pub const Snapshot = struct {
    api: ?ApiMetrics = null,
    informer: ?cache.Metrics = null,
    queue: ?@import("workqueue.zig").Metrics = null,
    controller: ?@import("controller.zig").Metrics = null,
    leader: ?@import("leaderelection.zig").Metrics = null,
    memory: ?MemoryMetrics = null,
};

const Type = enum { counter, gauge };

fn header(w: *Io.Writer, comptime name: Str, comptime kind: Type) !void {
    try w.writeAll("# TYPE kube_" ++ name ++ " " ++ @tagName(kind) ++ "\nkube_" ++ name ++ " ");
}

fn integer(w: *Io.Writer, comptime name: Str, comptime kind: Type, value: u64) !void {
    try header(w, name, kind);
    try w.print("{d}\n", .{value});
}

fn seconds(w: *Io.Writer, comptime name: Str, comptime kind: Type, ns: u128) !void {
    try header(w, name, kind);
    try w.print("{d}.{d:0>9}\n", .{ ns / std.time.ns_per_s, ns % std.time.ns_per_s });
}

/// Write Prometheus text format 0.0.4 to caller-owned storage. The returned
/// slice borrows buffer. Discard its contents on error.NoSpaceLeft.
pub fn render(buffer: []u8, s: Snapshot) error{NoSpaceLeft}!Str {
    var writer = Io.Writer.fixed(buffer);
    write(&writer, s) catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn write(w: *Io.Writer, s: Snapshot) !void {
    if (s.api) |m| {
        try integer(w, "api_requests_total", .counter, m.requests);
        try integer(w, "api_errors_total", .counter, m.errors);
        try integer(w, "api_throttled_total", .counter, m.throttled);
        try seconds(w, "api_request_duration_seconds_total", .counter, m.duration_ns);
    }
    if (s.informer) |m| {
        try integer(w, "reflector_list_requests_total", .counter, m.lists);
        try integer(w, "watch_reconnects_total", .counter, m.reconnects);
        try integer(w, "informer_objects", .gauge, m.objects);
        try integer(w, "informer_synced", .gauge, @intFromBool(m.synced));
        if (m.initial_sync_ns) |ns| try seconds(w, "informer_initial_sync_seconds", .gauge, ns);
    }
    if (s.queue) |m| {
        try integer(w, "workqueue_depth", .gauge, m.depth);
        try integer(w, "workqueue_processing", .gauge, m.processing);
        try integer(w, "workqueue_delayed", .gauge, m.delayed);
        try integer(w, "workqueue_adds_total", .counter, m.adds);
        try integer(w, "workqueue_retries_total", .counter, m.retries);
        try integer(w, "workqueue_exhausted_total", .counter, m.exhausted);
        try integer(w, "workqueue_gets_total", .counter, m.gets);
        try integer(w, "workqueue_completed_total", .counter, m.completed);
        try seconds(w, "workqueue_latency_seconds_total", .counter, m.latency_ns);
        try seconds(w, "workqueue_processing_seconds_total", .counter, m.processing_ns);
    }
    if (s.controller) |m| {
        try integer(w, "controller_reconcile_total", .counter, m.attempts);
        try integer(w, "controller_active_workers", .gauge, m.active);
        try integer(w, "controller_reconcile_errors_total", .counter, m.errors);
        try integer(w, "controller_reconcile_timeouts_total", .counter, m.timed_out);
        try integer(w, "controller_dropped_total", .counter, m.dropped);
        try seconds(w, "controller_reconcile_duration_seconds_total", .counter, m.duration_ns);
    }
    if (s.leader) |m| {
        try integer(w, "leader_elected", .gauge, @intFromBool(m.leading));
        try integer(w, "leader_acquisitions_total", .counter, m.acquisitions);
        try integer(w, "leader_renewals_total", .counter, m.renewals);
        try integer(w, "leader_conflicts_total", .counter, m.conflicts);
        try integer(w, "leader_errors_total", .counter, m.errors);
        try integer(w, "leader_losses_total", .counter, m.losses);
        try integer(w, "leader_release_errors_total", .counter, m.release_errors);
    }
    if (s.memory) |m| {
        try integer(w, "memory_allocations_total", .counter, m.allocations);
        try integer(w, "memory_live_bytes", .gauge, m.live_bytes);
    }
}

test "metrics emission is bounded and exact for subsecond durations" {
    var buf: [8192]u8 = undefined;
    const sample: Snapshot = .{
        .api = .{ .requests = std.math.maxInt(u64) },
        .queue = .{ .latency_ns = 1000000001 },
        .controller = .{ .duration_ns = 1 },
        .informer = .{ .objects = 12, .lists = 2, .reconnects = 1, .synced = true, .initial_sync_ns = 2900000000 },
        .leader = .{ .leading = true },
        .memory = .{ .allocations = 1, .live_bytes = 0 },
    };

    const data = try render(&buf, sample);
    try t.expect(std.mem.find(u8, data, "kube_workqueue_latency_seconds_total 1.000000001\n") != null);
    try t.expect(std.mem.find(u8, data, "kube_controller_reconcile_duration_seconds_total 0.000000001\n") != null);
    try t.expect(std.mem.find(u8, data, "kube_informer_initial_sync_seconds 2.900000000\n") != null);
    try t.expect(std.mem.find(u8, data, "kube_leader_elected 1\n") != null);
    try t.expectEqual(34, std.mem.count(u8, data, "# TYPE "));
    try t.expectEqual(0, std.mem.count(u8, data, "{"));
    try t.expectError(error.NoSpaceLeft, render(buf[0 .. data.len - 1], sample));
    try t.expectEqual(0, (try render(&buf, .{})).len);
}

test "metrics for API responses, transport errors and sensitive paths" {
    const path = "/secret-do-not-export";
    var fake: @import("testing.zig").FakeClient = .{ .script = &.{
        .{ .path = path, .status = 429, .reply = "private-response" },
    } };
    var measured: MeasuredTransport = .{ .io = t.io, .backend = fake.rest(t.allocator) };
    var r = try measured.rest().rawRequest(.GET, path, null, "application/json");
    defer r.deinit();
    try t.expectError(error.UnexpectedRequest, measured.rest().rawRequest(.GET, path, null, "application/json"));
    const m = measured.metrics();
    try t.expectEqual(2, m.requests);
    try t.expectEqual(2, m.errors);
    try t.expectEqual(1, m.throttled);
    var buf: [1024]u8 = undefined;
    const data = try render(&buf, .{ .api = m });
    try t.expect(std.mem.find(u8, data, "secret") == null);
    try t.expect(std.mem.find(u8, data, "private") == null);
}

test "metrics track requested bytes through realloc and free" {
    var count: CountingAllocator = .{ .backing = t.allocator };
    const a = count.allocator();
    var b = try a.alloc(u8, 8);
    try t.expectEqual(8, count.metrics().live_bytes);
    b = try a.realloc(b, 4097);
    try t.expectEqual(4097, count.metrics().live_bytes);
    b = try a.realloc(b, 10);
    try t.expectEqual(10, count.metrics().live_bytes);
    a.free(b);
    try t.expectEqual(0, count.metrics().live_bytes);
    try t.expect(count.metrics().allocations > 0);
}

test "metrics read synchronized informer state after a successful snapshot" {
    var fake: @import("testing.zig").FakeClient = .{ .script = &.{
        .{ .path = "/api/v1/pods", .reply =
        \\{"metadata":{"resourceVersion":"abc"},"items":[]}
        },
    } };
    var informer = cache.SharedInformer.init(t.allocator, t.io, &.{});
    defer informer.deinit();
    try t.expect(informer.metrics().initial_sync_ns == null);
    try informer.relist(fake.rest(t.allocator).dynamic(@import("api.zig").Pod.resource, null), .{});
    try t.expect(informer.metrics().initial_sync_ns != null);
    try t.expectEqual(1, informer.metrics().lists);
}
