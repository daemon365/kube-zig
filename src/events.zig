//! Synchronous Kubernetes events with bounded series aggregation and rate limiting.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const Str = []const u8;
const api = @import("api.zig");
const client = @import("client.zig");
const microTime = @import("leaderelection.zig").microTime;
const Bucket = @import("workqueue.zig").BucketRateLimiter;
const t = std.testing;

pub const Kind = enum { Normal, Warning };

pub const Api = enum { events_v1, core_v1 };

pub const Outcome = enum { created, aggregated, limited };

/// The caller owns all fields. Keep credentials and sensitive data out of notes.
pub const Event = struct {
    regarding: api.core.v1.ObjectReference,
    kind: Kind,
    reason: Str,
    action: Str,
    note: Str,
};

pub const Options = struct {
    reporting_controller: Str,
    reporting_instance: Str,
    default_namespace: Str = "default",
    api_version: Api = .events_v1,
    qps: u32 = 10,
    burst: u32 = 25,
    max_series: usize = 256,
    series_window_ns: u64 = 5 * std.time.ns_per_min,
};

const Series = struct {
    key: Str,
    name: Str,
    version: Str,
    count: i32,
    last: i96,

    fn deinit(self: Series, a: A) void {
        a.free(self.key);
        a.free(self.name);
        a.free(self.version);
    }
};

/// Borrows options and REST transport. Calls are serialized, including network
/// I/O. The recorder owns its bounded history. Deinit after all users stop.
pub const EventRecorder = struct {
    io: Io,
    rest: client.RESTClient,
    options: Options,
    mutex: Io.Mutex = .init,
    limiter: Bucket,
    history: std.ArrayList(Series) = .empty,

    pub fn init(io: Io, rest: client.RESTClient, options: Options) !EventRecorder {
        if (options.qps == 0 or options.burst == 0 or options.default_namespace.len == 0 or
            options.reporting_controller.len == 0 or options.reporting_controller.len > 128 or
            options.reporting_instance.len == 0 or options.reporting_instance.len > 128) return error.InvalidOptions;
        return .{
            .io = io,
            .rest = rest,
            .options = options,
            .limiter = .{ .qps = options.qps, .burst = options.burst },
        };
    }

    pub fn deinit(self: *EventRecorder) void {
        for (self.history.items) |s| s.deinit(self.rest.allocator);
        self.history.deinit(self.rest.allocator);
        self.* = undefined;
    }

    fn remove(self: *EventRecorder, index: usize) void {
        self.history.swapRemove(index).deinit(self.rest.allocator);
    }

    fn create(self: *EventRecorder, ns: Str, event: Event, stamp: Str) !std.json.Parsed(api.meta.v1.ObjectMeta) {
        const meta: api.meta.v1.ObjectMeta = .{ .namespace = ns, .generateName = "kube-zig-" };
        const o = self.options;
        switch (o.api_version) {
            .events_v1 => {
                const reply = try self.rest.typed(api.events.v1.Event, ns).create(.{
                    .apiVersion = "events.k8s.io/v1",
                    .kind = "Event",
                    .metadata = meta,
                    .eventTime = stamp,
                    .regarding = event.regarding,
                    .action = event.action,
                    .note = event.note,
                    .reason = event.reason,
                    .reportingController = o.reporting_controller,
                    .reportingInstance = o.reporting_instance,
                    .type = @tagName(event.kind),
                }, .{});
                errdefer reply.deinit();
                return .{ .arena = reply.arena, .value = reply.value.metadata orelse return error.InvalidEventResponse };
            },
            .core_v1 => {
                const reply = try self.rest.typed(api.core.v1.Event, ns).create(.{
                    .apiVersion = "v1",
                    .kind = "Event",
                    .metadata = meta,
                    .eventTime = stamp,
                    .involvedObject = event.regarding,
                    .action = event.action,
                    .message = event.note,
                    .reason = event.reason,
                    .reportingComponent = o.reporting_controller,
                    .reportingInstance = o.reporting_instance,
                    .type = @tagName(event.kind),
                }, .{});
                errdefer reply.deinit();
                return .{ .arena = reply.arena, .value = reply.value.metadata orelse return error.InvalidEventResponse };
            },
        }
    }

    fn aggregate(self: *EventRecorder, index: usize, ns: Str, stamp: Str, at: i96) !Outcome {
        const s = &self.history.items[index];
        const a = self.rest.allocator;
        const body = try client.encode(a, .{
            .metadata = .{ .resourceVersion = s.version },
            .series = .{ .count = s.count + 1, .lastObservedTime = stamp },
        });
        defer a.free(body);
        const resource = switch (self.options.api_version) {
            .events_v1 => api.events.v1.Event.resource,
            .core_v1 => api.core.v1.Event.resource,
        };
        var response = try self.rest.dynamic(resource, ns).patch(s.name, null, .merge, body, .{});
        defer response.deinit();
        // A lost response may have committed. Never repeat an ambiguous count
        // increment with a newer version. Start a new series on the next record.
        if (response.status == 404 or response.status == 409) self.remove(index);
        const parsed = try client.decode(struct { metadata: api.meta.v1.ObjectMeta }, a, response);
        defer parsed.deinit();
        const rv = try a.dupe(u8, parsed.value.metadata.resourceVersion orelse return error.InvalidEventResponse);
        a.free(s.version);
        s.version = rv;
        s.count += 1;
        s.last = at;
        return .aggregated;
    }

    /// Emit one occurrence. The content and full object reference identify
    /// the series. A limited call performs no HTTP request.
    pub fn record(self: *EventRecorder, event: Event) !Outcome {
        if ((event.regarding.name orelse return error.InvalidEvent).len == 0 or (event.regarding.uid orelse return error.InvalidEvent).len == 0 or
            event.reason.len == 0 or event.reason.len > 128 or event.action.len == 0 or event.action.len > 128 or
            event.note.len > 1024) return error.InvalidEvent;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const at = Io.Clock.awake.now(self.io).nanoseconds;
        var reservation = self.limiter;
        if (reservation.when(0, at) != 0) return .limited;
        self.limiter = reservation;
        var buf: [27]u8 = undefined;
        const stamp = try microTime(&buf, Io.Clock.real.now(self.io));
        const a = self.rest.allocator;
        const object_ns = event.regarding.namespace orelse "";
        const ns = if (object_ns.len == 0) self.options.default_namespace else object_ns;
        const key = try client.encode(a, event);
        var keep = false;
        defer if (!keep) a.free(key);
        const o = self.options;
        var oldest: usize = 0;
        for (self.history.items, 0..) |s, i| {
            if (at - s.last <= o.series_window_ns and s.count < std.math.maxInt(i32) and std.mem.eql(u8, s.key, key))
                return self.aggregate(i, ns, stamp, at);
            if (s.last < self.history.items[oldest].last) oldest = i;
        }
        if (self.history.items.len < o.max_series) try self.history.ensureUnusedCapacity(a, 1);
        const reply = try self.create(ns, event, stamp);
        defer reply.deinit();
        if (o.max_series == 0) return .created;
        const name = try a.dupe(u8, reply.value.name orelse return error.InvalidEventResponse);
        errdefer a.free(name);
        const version = try a.dupe(u8, reply.value.resourceVersion orelse return error.InvalidEventResponse);
        if (self.history.items.len == o.max_series) self.remove(oldest);
        self.history.appendAssumeCapacity(.{ .key = key, .name = name, .version = version, .count = 1, .last = at });
        keep = true;
        return .created;
    }
};

/// Borrowed event sink. The callback is synchronous and owns no input bytes.
pub const EventSink = struct {
    context: *anyopaque,
    send: *const fn (*anyopaque, Event) anyerror!Outcome,

    pub fn recorder(r: *EventRecorder) EventSink {
        return .{ .context = r, .send = struct {
            fn send(ctx: *anyopaque, e: Event) !Outcome {
                const sink: *EventRecorder = @ptrCast(@alignCast(ctx));
                return sink.record(e);
            }
        }.send };
    }
};

/// Synchronous fan-out. Report each delivery independently in caller-owned
/// storage. A failed sink does not suppress delivery to subsequent sinks.
pub const EventBroadcaster = struct {
    sinks: []const EventSink,

    pub fn broadcast(self: EventBroadcaster, e: Event, outcomes: []anyerror!Outcome) !void {
        if (outcomes.len != self.sinks.len) return error.InvalidOutcomeCount;
        for (self.sinks, outcomes) |sink, *out| out.* = sink.send(sink.context, e);
    }
};

const Fake = @import("testing.zig").FakeClient;
const opts: Options = .{ .reporting_controller = "example.org/operator", .reporting_instance = "operator-one" };
const event1: Event = .{
    .regarding = .{ .kind = "Pod", .apiVersion = "v1", .namespace = "demo", .name = "pod", .uid = "uid" },
    .kind = .Normal,
    .reason = "Ready",
    .action = "Reconcile",
    .note = "Pod reached the desired state",
};

const collection = "/apis/events.k8s.io/v1/namespaces/demo/events";
const created =
    \\{"metadata":{"name":"e","resourceVersion":"v1"}}
;
const patched =
    \\{"metadata":{"name":"e","resourceVersion":"v2"}}
;

test "event recorder aggregates, reports conflicts, limits calls and recreates" {
    var fake: Fake = .{ .script = &.{
        .{ .path = collection, .method = .POST, .reply = created },
        .{ .path = collection ++ "/e", .method = .PATCH, .reply = patched },
        .{ .path = collection ++ "/e", .method = .PATCH, .status = 409, .reply = "{}" },
        .{ .path = collection, .method = .POST, .reply = created },
    } };
    var o = opts;
    o.burst = 4;
    o.qps = 1;
    var r = try EventRecorder.init(t.io, fake.rest(t.allocator), o);
    defer r.deinit();
    try t.expectEqual(.created, try r.record(event1));
    try t.expectEqual(.aggregated, try r.record(event1));
    try t.expectEqual(2, r.history.items[0].count);
    try t.expectEqualStrings("v2", r.history.items[0].version);
    try t.expectError(error.Conflict, r.record(event1));
    try t.expectEqual(0, r.history.items.len);
    try t.expectEqual(.created, try r.record(event1));
    try t.expectEqual(.limited, try r.record(event1));
    try fake.verify();
}

test "event broadcaster preserves failures while delivering to core API" {
    var fake: Fake = .{ .script = &.{
        .{ .path = collection, .method = .POST, .status = 403, .reply = "{}" },
        .{ .path = "/api/v1/namespaces/demo/events", .method = .POST, .reply = created },
    } };
    var first = try EventRecorder.init(t.io, fake.rest(t.allocator), opts);
    defer first.deinit();
    var o = opts;
    o.api_version = .core_v1;
    var second = try EventRecorder.init(t.io, fake.rest(t.allocator), o);
    defer second.deinit();
    const b: EventBroadcaster = .{ .sinks = &.{ .recorder(&first), .recorder(&second) } };
    var outcomes: [2]anyerror!Outcome = undefined;
    var warning = event1;
    warning.kind = .Warning;
    try b.broadcast(warning, &outcomes);
    try t.expectError(error.Forbidden, outcomes[0]);
    try t.expectEqual(.created, try outcomes[1]);
    try fake.verify();
}

fn allocationCase(a: A) !void {
    var fake: Fake = .{ .script = &.{
        .{ .path = collection, .method = .POST, .reply = created },
        .{ .path = collection ++ "/e", .method = .PATCH, .reply = patched },
    } };
    var r = try EventRecorder.init(t.io, fake.rest(a), opts);
    defer r.deinit();
    _ = try r.record(event1);
    _ = try r.record(event1);
}

test "event creation and series update unwind allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, allocationCase, .{});
}
