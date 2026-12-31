//! Cooperative leader election using coordination.k8s.io/v1 Leases.
//! The Lease is not a fencing token. See docs/leader-election.md.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const Str = []const u8;
const api = @import("api.zig");
const Lease = api.coordination.v1.Lease;
const client = @import("client.zig");
const second = std.time.ns_per_s;
const t = std.testing;

pub const Options = struct {
    namespace: Str,
    name: Str,
    /// Unique per live contender, including after a process restart.
    identity: Str,
    lease_duration_seconds: i32 = 15,
    renew_deadline_ns: u64 = 10 * second,
    retry_period_ns: u64 = 2 * second,
    release_on_cancel: bool = false,
};

/// onStartedLeading owns all leader-only work. It must propagate cancellation
/// and join all its child tasks before returning. Other callbacks must be fast.
pub const Callbacks = struct {
    context: *anyopaque,
    onStartedLeading: *const fn (*anyopaque, Io) anyerror!void,
    onStoppedLeading: ?*const fn (*anyopaque) void = null,
    onNewLeader: ?*const fn (*anyopaque, Str) void = null,
};

pub const Metrics = struct {
    leading: bool = false,
    acquisitions: u64 = 0,
    renewals: u64 = 0,
    conflicts: u64 = 0,
    errors: u64 = 0,
    losses: u64 = 0,
    release_errors: u64 = 0,
};

/// Format the UTC timestamp used by Kubernetes MicroTime fields.
pub fn microTime(buffer: *[27]u8, timestamp: Io.Timestamp) !Str {
    const secs = timestamp.toSeconds();
    if (timestamp.nanoseconds < 0 or secs > 253402300799) return error.InvalidTimestamp;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(secs) };
    const yd = epoch.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const day = epoch.getDaySeconds();
    const us: u32 = @intCast(@divTrunc(@mod(timestamp.nanoseconds, second), 1000));
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(), us,
    });
}

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

/// A single election session. Borrow options and transport until deinit.
/// Only metrics() and healthy() may be called concurrently with run().
pub const LeaderElector = struct {
    allocator: A,
    io: Io,
    leases: client.TypedClient(Lease),
    options: Options,
    callbacks: Callbacks,
    started: bool = false,
    observed_rv: ?Str = null,
    holder: ?Str = null,
    observed_at: i96 = 0,
    mutex: Io.Mutex = .init,
    counters: Metrics = .{},
    renewed_at: i96 = 0,
    stopping: Io.Event = .unset,

    pub fn init(io: Io, rest: client.RESTClient, options: Options, callbacks: Callbacks) !LeaderElector {
        if (options.name.len == 0 or options.namespace.len == 0 or options.identity.len == 0 or options.identity.len > 128)
            return error.InvalidIdentity;
        if (options.retry_period_ns == 0 or options.lease_duration_seconds <= 0 or
            options.renew_deadline_ns >= @as(i96, options.lease_duration_seconds) * second or
            options.renew_deadline_ns <= @divTrunc(@as(i96, options.retry_period_ns) * 12, 10))
            return error.InvalidTiming;
        return .{ .allocator = rest.allocator, .io = io, .leases = rest.typed(Lease, options.namespace), .options = options, .callbacks = callbacks };
    }

    pub fn deinit(self: *LeaderElector) void {
        if (self.observed_rv) |v| self.allocator.free(v);
        if (self.holder) |v| self.allocator.free(v);
        self.* = undefined;
    }

    fn now(self: *LeaderElector) i96 {
        return Io.Clock.boot.now(self.io).nanoseconds;
    }

    pub fn metrics(self: *LeaderElector) Metrics {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.counters;
    }

    /// A follower is healthy. A leader is unhealthy past its renewal bound.
    pub fn healthy(self: *LeaderElector) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return !self.counters.leading or self.now() < self.renewed_at + self.options.renew_deadline_ns;
    }

    fn observe(self: *LeaderElector, obj: Lease, at: i96) !void {
        const meta = obj.metadata orelse return error.InvalidLease;
        const rv = meta.resourceVersion orelse return error.InvalidLease;
        if (rv.len == 0 or meta.deletionTimestamp != null) return error.InvalidLease;
        const spec = obj.spec orelse return error.InvalidLease;
        if (spec.strategy != null or spec.preferredHolder != null) return error.CoordinatedElectionUnsupported;
        const holder = spec.holderIdentity orelse "";
        const rv_changed = self.observed_rv == null or !eq(rv, self.observed_rv.?);
        const owner_changed = self.holder == null or !eq(holder, self.holder.?);
        if (owner_changed and !rv_changed) return error.InvalidLease;
        if (!rv_changed) return;
        // Publish version and holder atomically with respect to allocation failure.
        const new_rv = try self.allocator.dupe(u8, rv);
        errdefer self.allocator.free(new_rv);
        const new_holder = if (owner_changed) try self.allocator.dupe(u8, holder) else null;
        if (self.observed_rv) |old| self.allocator.free(old);
        self.observed_rv = new_rv;
        self.observed_at = at;
        if (new_holder) |owned| {
            if (self.holder) |old| self.allocator.free(old);
            self.holder = owned;
            if (self.callbacks.onNewLeader) |notify| notify(self.callbacks.context, owned);
        }
    }

    fn create(self: *LeaderElector, stamp: Str) !std.json.Parsed(Lease) {
        const o = self.options;
        return self.leases.create(.{
            .apiVersion = "coordination.k8s.io/v1",
            .kind = "Lease",
            .metadata = .{ .namespace = o.namespace, .name = o.name },
            .spec = .{ .holderIdentity = o.identity, .acquireTime = stamp, .renewTime = stamp, .leaseDurationSeconds = o.lease_duration_seconds, .leaseTransitions = 0 },
        }, .{});
    }

    fn patch(self: *LeaderElector, spec: api.coordination.v1.LeaseSpec) !std.json.Parsed(Lease) {
        const data = try client.encode(self.allocator, .{ .metadata = .{ .resourceVersion = self.observed_rv.? }, .spec = spec });
        defer self.allocator.free(data);
        return self.leases.patch(self.options.name, .merge, data, .{});
    }

    fn attempt(self: *LeaderElector, renewing: bool, simulated_time: ?i96) !bool {
        const o = self.options;
        const since = simulated_time orelse self.now();
        const current = self.leases.get(o.name, .{}) catch |err| switch (err) {
            error.NotFound => if (renewing) return error.LeaseLost else null,
            else => return err,
        };
        defer if (current) |obj| obj.deinit();
        var buf: [27]u8 = undefined;
        const stamp = try microTime(&buf, Io.Clock.real.now(self.io));
        const written = if (current) |obj| write: {
            // Start the expiry interval only once the read has completed.
            const at = simulated_time orelse self.now();
            try self.observe(obj.value, at);
            const spec = obj.value.spec.?;
            const ours = eq(self.holder.?, o.identity);
            if (!ours and renewing) return error.LeaseLost;
            if (!ours and self.holder.?.len != 0) {
                const duration = spec.leaseDurationSeconds orelse return error.InvalidLease;
                if (duration <= 0) return error.InvalidLease;
                if (at - self.observed_at < @as(i96, duration) * second) return false;
            }
            break :write try self.patch(.{
                .holderIdentity = o.identity,
                .leaseDurationSeconds = o.lease_duration_seconds,
                .renewTime = stamp,
                .acquireTime = if (ours) spec.acquireTime orelse stamp else stamp,
                .leaseTransitions = if (ours) spec.leaseTransitions else (spec.leaseTransitions orelse 0) +| 1,
            });
        } else try self.create(stamp);
        defer written.deinit();
        try self.observe(written.value, simulated_time orelse self.now());
        if (!eq(self.holder.?, o.identity) or written.value.spec.?.leaseDurationSeconds != o.lease_duration_seconds) return error.InvalidLease;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const completed = simulated_time orelse self.now();
        // Count the entire write latency against the time budget. A late
        // response must never extend an already expired term.
        if (completed - since >= o.renew_deadline_ns or (renewing and completed - self.renewed_at >= o.renew_deadline_ns))
            return error.LeaseLost;
        self.renewed_at = since;
        self.counters.leading = true;
        if (renewing) self.counters.renewals +|= 1 else self.counters.acquisitions +|= 1;
        return true;
    }

    fn poll(self: *LeaderElector, renewing: bool) !bool {
        return self.attempt(renewing, null) catch |err| {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.counters.errors +|= 1;
            if (err == error.Conflict) self.counters.conflicts +|= 1;
            switch (err) {
                error.InvalidLease, error.CoordinatedElectionUnsupported, error.LeaseLost, error.OutOfMemory, error.Unauthorized, error.Forbidden, error.Invalid, error.BadRequest, error.Canceled => return err,
                else => return false,
            }
        };
    }

    // Cancellation of a select loser can race with a completed I/O call.
    // Latch shutdown separately so a retry cannot begin after the term ended.
    fn waitWhileLeading(self: *LeaderElector, ns: i96) !void {
        self.stopping.waitTimeout(self.io, .{
            .duration = .{ .clock = .boot, .raw = .fromNanoseconds(ns) },
        }) catch |err| switch (err) {
            error.Timeout => {
                if (self.stopping.isSet()) return error.Canceled;
                return;
            },
            else => return err,
        };
        return error.Canceled;
    }

    fn renew(self: *LeaderElector) anyerror!void {
        while (true) {
            try self.waitWhileLeading(self.options.retry_period_ns);
            if (!self.healthy()) return error.LeaseLost;
            _ = try self.poll(true);
        }
    }

    // Independent timer so a blocked GET cannot defer task cancellation.
    fn watchdog(self: *LeaderElector) anyerror!void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const remaining = self.renewed_at + self.options.renew_deadline_ns - self.now();
            self.mutex.unlock(self.io);
            if (remaining <= 0) return error.LeaseLost;
            try self.waitWhileLeading(remaining);
        }
    }

    fn work(self: *LeaderElector) anyerror!void {
        try self.io.checkCancel();
        if (self.stopping.isSet()) return error.Canceled;
        if (!self.healthy()) return error.LeaseLost;
        try self.callbacks.onStartedLeading(self.callbacks.context, self.io);
    }

    fn serve(self: *LeaderElector) !void {
        const Outcome = union(enum) { work: anyerror!void, renew: anyerror!void, timer: anyerror!void };
        var buf: [3]Outcome = undefined;
        var race = Io.Select(Outcome).init(self.io, &buf);
        defer race.cancelDiscard();
        defer self.stopping.set(self.io);
        try race.concurrent(.timer, watchdog, .{self});
        try race.concurrent(.renew, renew, .{self});
        try race.concurrent(.work, work, .{self});
        switch (try race.await()) {
            .work, .timer, .renew => |out| return out,
        }
    }

    fn release(self: *LeaderElector) !void {
        const response = try self.patch(.{ .holderIdentity = "", .leaseDurationSeconds = 1 });
        response.deinit();
    }

    /// Wait for leadership, run the leader task, then stop permanently.
    /// Returns LeaseLost on takeover, Lease deletion or missed renewal bound.
    pub fn run(self: *LeaderElector) !void {
        if (self.started) return error.AlreadyStarted;
        self.started = true;
        while (!try self.poll(false)) {
            var byte: [1]u8 = undefined;
            self.io.random(&byte);
            const retry: i96 = self.options.retry_period_ns;
            try self.io.sleep(.fromNanoseconds(retry + @divTrunc(retry * byte[0], 1275)), .boot);
        }

        const result = self.serve();
        const voluntary = if (result) |_| true else |err| err == error.Canceled;
        const release_now = voluntary and self.options.release_on_cancel and self.healthy();
        self.mutex.lockUncancelable(self.io);
        self.counters.leading = false;
        if (!voluntary) self.counters.losses +|= 1;
        self.mutex.unlock(self.io);
        if (self.callbacks.onStoppedLeading) |stop| stop(self.callbacks.context);
        if (release_now and eq(self.holder orelse "", self.options.identity)) self.release() catch {
            self.mutex.lockUncancelable(self.io);
            self.counters.release_errors +|= 1;
            self.mutex.unlock(self.io);
        };
        return result;
    }
};

const Fake = @import("testing.zig").FakeClient;
const collection = "/apis/coordination.k8s.io/v1/namespaces/demo/leases";
const path = collection ++ "/lock";
const mine =
    \\{"metadata":{"resourceVersion":"owned"},"spec":{"holderIdentity":"me","leaseDurationSeconds":15}}
;
const other =
    \\{"metadata":{"resourceVersion":"old"},"spec":{"holderIdentity":"peer","leaseDurationSeconds":15,"renewTime":"1970-01-01T00:00:00.000000Z"}}
;
const opt: Options = .{ .identity = "me", .name = "lock", .namespace = "demo" };
const Probe = struct {
    started: bool = false,
    stopped: bool = false,
    waited: bool = false,
    long: bool = false,

    fn callbacks(self: *Probe) Callbacks {
        return .{ .context = self, .onStartedLeading = run, .onStoppedLeading = stop };
    }

    fn run(ctx: *anyopaque, io: Io) !void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.started = true;
        defer p.waited = true;
        if (p.long) try io.sleep(.fromSeconds(20), .awake);
    }

    fn stop(ctx: *anyopaque) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.stopped = p.waited;
    }
};

test "lease UTC precision and election settings" {
    var buf: [27]u8 = undefined;
    try t.expectEqualStrings("1970-01-01T00:00:00.123456Z", try microTime(&buf, .fromNanoseconds(123456789)));
    var fake: Fake = .{ .script = &.{} };
    var p: Probe = .{};
    var invalid = opt;
    invalid.retry_period_ns = invalid.renew_deadline_ns;
    try t.expectError(error.InvalidTiming, LeaderElector.init(t.io, fake.rest(t.allocator), invalid, p.callbacks()));
}

test "lease create, run and release with opaque version precondition" {
    var fake: Fake = .{ .script = &.{
        .{ .path = path, .status = 404, .reply = "{}" },
        .{ .path = collection, .method = .POST, .status = 201, .reply = mine },
        .{ .path = path, .method = .PATCH, .content_type = "application/merge-patch+json", .body =
        \\{"metadata":{"resourceVersion":"owned"},"spec":{"holderIdentity":"","leaseDurationSeconds":1}}
        , .reply = "{}" },
    } };
    var options = opt;
    options.release_on_cancel = true;
    var probe: Probe = .{};
    var e = try LeaderElector.init(t.io, fake.rest(t.allocator), options, probe.callbacks());
    defer e.deinit();
    try e.run();
    try fake.verify();
    try t.expect(probe.stopped and probe.started);
    try t.expect(!e.metrics().leading and e.healthy());
    try t.expectEqual(1, e.metrics().acquisitions);
    try t.expectEqual(0, e.metrics().release_errors);
}

test "lease conservative expiry, patch conflict, retry and takeover" {
    var fake: Fake = .{ .script = &.{
        .{ .path = path, .reply = other },
        .{ .path = path, .reply = other },
        .{ .path = path, .reply = other },
        .{ .path = path, .method = .PATCH, .status = 409, .reply = "{}" },
        .{ .path = path, .reply = other },
        .{ .path = path, .method = .PATCH, .reply = mine },
        .{ .path = path, .reply = mine },
        .{ .path = path, .method = .PATCH, .reply = mine },
        .{ .path = path, .reply = other },
    } };
    var p: Probe = .{};
    var e = try LeaderElector.init(t.io, fake.rest(t.allocator), opt, p.callbacks());
    defer e.deinit();
    try t.expect(!try e.attempt(false, 0));
    try t.expect(!try e.attempt(false, 14 * second));
    try t.expectError(error.Conflict, e.attempt(false, 15 * second));
    try t.expect(try e.attempt(false, 16 * second));
    try t.expect(try e.attempt(true, 18 * second));
    try t.expectError(error.LeaseLost, e.attempt(true, 19 * second));
    try fake.verify();
}

test "lease loss joins the canceled leader callback" {
    var fake: Fake = .{ .script = &.{
        .{ .path = path, .status = 404, .reply = "{}" },
        .{ .path = collection, .method = .POST, .reply = mine },
        .{ .path = path, .reply = other },
    } };
    var options = opt;
    options.retry_period_ns = 20 * std.time.ns_per_ms;
    var p: Probe = .{ .long = true };
    var e = try LeaderElector.init(t.io, fake.rest(t.allocator), options, p.callbacks());
    defer e.deinit();
    try t.expectError(error.LeaseLost, e.run());
    try t.expect(p.started and p.stopped);
    try t.expectEqual(1, e.metrics().losses);
    try fake.verify();
}

fn observeAllocations(a: A) !void {
    var fake: Fake = .{ .script = &.{} };
    var p: Probe = .{};
    var e = try LeaderElector.init(t.io, fake.rest(a), opt, p.callbacks());
    defer e.deinit();
    try e.observe(.{ .metadata = .{ .resourceVersion = "x" }, .spec = .{ .holderIdentity = "me" } }, 1);
    errdefer {
        std.debug.assert(eq(e.holder.?, "me") and eq(e.observed_rv.?, "x") and e.observed_at == 1);
    }
    try e.observe(.{ .metadata = .{ .resourceVersion = "y" }, .spec = .{ .holderIdentity = "other" } }, 2);
}

test "lease holder and opaque version are committed together on OOM" {
    try t.checkAllAllocationFailures(t.allocator, observeAllocations, .{});
}

test "lease renewal deadline cancels work when API becomes unavailable" {
    const Outage = struct {
        calls: usize = 0,

        pub fn request(self: *@This(), a: A, method: std.http.Method, _: Str, _: ?Str, _: Str) !@import("transport.zig").Response {
            self.calls += 1;
            const status: u16 = switch (self.calls) {
                1 => if (method == .GET) 404 else return error.UnexpectedRequest,
                2 => if (method == .POST) 201 else return error.UnexpectedRequest,
                else => 503,
            };
            return .{ .allocator = a, .status = status, .body = try a.dupe(u8, if (status == 201) mine else "{}") };
        }
    };
    var api_server: Outage = .{};
    var options = opt;
    options.retry_period_ns = 10 * std.time.ns_per_ms;
    options.renew_deadline_ns = 250 * std.time.ns_per_ms;
    var p: Probe = .{ .long = true };
    var e = try LeaderElector.init(t.io, .init(t.allocator, &api_server), options, p.callbacks());
    defer e.deinit();
    try t.expectError(error.LeaseLost, e.run());
    try t.expect(p.stopped and p.started);
    try t.expect(e.metrics().errors > 0);
    try t.expect(!e.metrics().leading);
}

test "lease renewal stops before another request once the term ends" {
    var fake: Fake = .{ .script = &.{} };
    var probe: Probe = .{};
    var elector = try LeaderElector.init(t.io, fake.rest(t.allocator), opt, probe.callbacks());
    defer elector.deinit();

    elector.stopping.set(t.io);
    try t.expectError(error.Canceled, elector.renew());
    try t.expectEqual(0, elector.metrics().errors);
    try fake.verify();
}

test "lease malformed records cannot advance the observation clock or replace the holder" {
    var fake: Fake = .{ .script = &.{} };
    var probe: Probe = .{};
    var e = try LeaderElector.init(t.io, fake.rest(t.allocator), opt, probe.callbacks());
    defer e.deinit();
    const original: Lease = .{ .metadata = .{ .resourceVersion = "a" }, .spec = .{ .holderIdentity = "one" } };
    try e.observe(original, 1);
    try e.observe(original, 2);
    for ([_]Lease{
        .{},
        .{ .metadata = .{} },
        .{ .metadata = .{ .resourceVersion = "" }, .spec = .{} },
        .{ .metadata = .{ .resourceVersion = "b" } },
        .{ .metadata = .{ .resourceVersion = "a" }, .spec = .{ .holderIdentity = "two" } },
        .{ .metadata = .{ .resourceVersion = "c", .deletionTimestamp = "2026-01-01T00:00:00Z" }, .spec = .{} },
    }) |bad| try t.expectError(error.InvalidLease, e.observe(bad, 3));
    try t.expectError(error.CoordinatedElectionUnsupported, e.observe(.{
        .metadata = .{ .resourceVersion = "d" },
        .spec = .{ .strategy = "OldestEmulationVersion" },
    }, 4));
    try t.expectEqualStrings("one", e.holder.?);
    try t.expectEqualStrings("a", e.observed_rv.?);
    try t.expectEqual(1, e.observed_at);
}

test "lease create race retries on conflict and stops on permanent authorization errors" {
    var fake: Fake = .{ .script = &.{
        .{ .path = path, .status = 404, .reply = "{}" },
        .{ .path = collection, .method = .POST, .status = 409, .reply = "{}" },
        .{ .path = path, .status = 403, .reply = "{}" },
    } };
    var probe: Probe = .{};
    var options = opt;
    options.retry_period_ns = std.time.ns_per_ms;
    var e = try LeaderElector.init(t.io, fake.rest(t.allocator), options, probe.callbacks());
    defer e.deinit();
    try t.expectError(error.Forbidden, e.run());
    try t.expectError(error.AlreadyStarted, e.run());
    try t.expectEqual(1, e.metrics().conflicts);
    try t.expectEqual(2, e.metrics().errors);
    try t.expect(!probe.started and !e.metrics().leading);
    try fake.verify();
}

test "lease session rejects invalid identities and clocks outside the UTC wire range" {
    var fake: Fake = .{ .script = &.{} };
    var probe: Probe = .{};
    var options = opt;
    const long: [129]u8 = @splat('x');
    for ([_]Str{ "", &long }) |id| {
        options.identity = id;
        try t.expectError(error.InvalidIdentity, LeaderElector.init(t.io, fake.rest(t.allocator), options, probe.callbacks()));
    }
    var buf: [27]u8 = undefined;
    try t.expectError(error.InvalidTimestamp, microTime(&buf, .fromNanoseconds(-1)));
    try t.expectError(error.InvalidTimestamp, microTime(&buf, .fromNanoseconds(253402300800 * second)));
    try t.expectEqualStrings("2000-02-29T00:00:00.000000Z", try microTime(&buf, .fromNanoseconds(951782400 * second)));
}
