//! One-shot lifecycle management for borrowed cache services and controllers.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const ctrl = @import("controller.zig");
const t = std.testing;

pub const Options = struct {
    sync_timeout_ns: u64 = 120 * std.time.ns_per_s,
    drain_timeout_ns: u64 = 30 * std.time.ns_per_s,
};

const Service = struct {
    ptr: *anyopaque,
    start: *const fn (*anyopaque, *Io.Event) anyerror!void,
    failure: *const fn (*anyopaque) ?anyerror,
    sync: *const fn (*anyopaque, u64) anyerror!void,
    cancel: *const fn (*anyopaque) void,
};

const Managed = struct {
    ptr: *anyopaque,
    start: *const fn (*anyopaque, *Io.Event) anyerror!void,
    close: *const fn (*anyopaque) void,
    drain: *const fn (*anyopaque, u64) anyerror!void,
    join: *const fn (*anyopaque) anyerror!void,
    cancel: *const fn (*anyopaque) void,
};

/// Owns registration lists, borrows services, controllers and std.Io.
/// Keep all addresses stable. Only ready and requestStop are thread-safe
/// against the single lifecycle owner.
pub const Manager = struct {
    allocator: A,
    io: Io,
    options: Options,
    services: std.ArrayList(Service) = .empty,
    controllers: std.ArrayList(Managed) = .empty,
    active_services: usize = 0,
    active_controllers: usize = 0,
    state: enum { configuring, starting, running, stopped } = .configuring,
    wake: Io.Event = .unset,
    synced: std.atomic.Value(bool) = .init(false),

    pub fn init(allocator: A, io: Io, options: Options) Manager {
        return .{ .allocator = allocator, .io = io, .options = options };
    }

    /// Cancel any remaining workers before releasing registrations.
    pub fn deinit(self: *Manager) void {
        self.cancel();
        self.services.deinit(self.allocator);
        self.controllers.deinit(self.allocator);
        self.* = undefined;
    }

    fn validate(self: *Manager, ptr: *anyopaque) !void {
        if (self.state != .configuring) return error.RegistrationClosed;
        for (self.services.items) |s| if (ptr == s.ptr) return error.DuplicateRegistration;
        for (self.controllers.items) |c| if (ptr == c.ptr) return error.DuplicateRegistration;
    }

    /// Register a shared dependency providing start() !void,
    /// waitForSync(timeout_ns: u64) !void and cancel() void. start must roll
    /// back on failure. cancel must stop and join all of its own tasks.
    pub fn addCache(self: *Manager, service: anytype) !void {
        const P = @TypeOf(service);
        const Adapter = struct {
            fn start(ptr: *anyopaque, wake: *Io.Event) !void {
                const s: P = @ptrCast(@alignCast(ptr));
                if (@hasDecl(@TypeOf(s.*), "startManaged")) {
                    try s.startManaged(wake);
                } else try s.start();
            }

            fn failure(ptr: *anyopaque) ?anyerror {
                const s: P = @ptrCast(@alignCast(ptr));
                if (@hasDecl(@TypeOf(s.*), "serviceFailure")) return s.serviceFailure();
                return null;
            }

            fn sync(ptr: *anyopaque, timeout: u64) !void {
                const s: P = @ptrCast(@alignCast(ptr));
                try s.waitForSync(timeout);
            }

            fn cancel(ptr: *anyopaque) void {
                const s: P = @ptrCast(@alignCast(ptr));
                s.cancel();
            }
        };
        try self.validate(service);
        try self.services.append(self.allocator, .{ .ptr = service, .start = Adapter.start, .sync = Adapter.sync, .failure = Adapter.failure, .cancel = Adapter.cancel });
    }

    /// Register a controller that uses the same std.Io as this manager.
    pub fn addController(self: *Manager, controller: anytype) !void {
        const P = @TypeOf(controller);
        const Adapter = struct {
            fn cast(ptr: *anyopaque) P {
                return @ptrCast(@alignCast(ptr));
            }

            fn start(ptr: *anyopaque, event: *Io.Event) !void {
                const c = cast(ptr);
                if (c.started or c.joined) return error.AlreadyStarted;
                c.failure_event = event;
                errdefer c.failure_event = null;
                try c.start();
            }

            fn close(ptr: *anyopaque) void {
                cast(ptr).shutDown();
            }

            fn drain(ptr: *anyopaque, timeout: u64) !void {
                try cast(ptr).queue.shutDownWithDrainFor(timeout);
            }

            fn join(ptr: *anyopaque) !void {
                const c = cast(ptr);
                defer c.failure_event = null;
                try c.join();
            }

            fn cancel(ptr: *anyopaque) void {
                const c = cast(ptr);
                c.cancel();
                c.failure_event = null;
            }
        };
        try self.validate(controller);
        try self.controllers.append(self.allocator, .{
            .ptr = controller,
            .start = Adapter.start,
            .close = Adapter.close,
            .drain = Adapter.drain,
            .join = Adapter.join,
            .cancel = Adapter.cancel,
        });
    }

    fn remaining(self: *Manager, since: Io.Timestamp, limit: u64) u64 {
        const elapsed = since.untilNow(self.io, .awake).nanoseconds;
        return @intCast(@max(0, @as(i96, limit) - elapsed));
    }

    /// Start shared services, wait for all caches to sync, then launch workers.
    /// Any failure cancels components already started in reverse order.
    pub fn start(self: *Manager) !void {
        if (self.state != .configuring) return error.AlreadyStarted;
        self.state = .starting;
        errdefer self.cancel();
        const begin = Io.Clock.awake.now(self.io);
        for (self.services.items) |s| {
            try s.start(s.ptr, &self.wake);
            self.active_services += 1;
        }
        for (self.services.items) |s| try s.sync(s.ptr, self.remaining(begin, self.options.sync_timeout_ns));
        for (self.controllers.items) |c| {
            try c.start(c.ptr, &self.wake);
            self.active_controllers += 1;
        }
        self.state = .running;
        self.synced.store(true, .release);
    }

    /// Block until a stop request, fatal reconciliation failure or cancellation.
    /// Cancellation takes the immediate shutdown path.
    pub fn run(self: *Manager) !void {
        try self.start();
        errdefer self.cancel();
        try self.wake.wait(self.io);
        try self.stop();
    }

    /// Signal run from another task. Wait for run to return before deinit.
    pub fn requestStop(self: *Manager) void {
        self.wake.set(self.io);
    }

    /// Readiness requires successful cache sync and all workers launched.
    pub fn ready(self: *Manager) bool {
        return self.synced.load(.acquire) and !self.wake.isSet();
    }

    fn stopServices(self: *Manager) void {
        while (self.active_services > 0) {
            self.active_services -= 1;
            const s = self.services.items[self.active_services];
            s.cancel(s.ptr);
        }
        self.state = .stopped;
    }

    /// Reject new work on every controller before draining. All controllers
    /// share one timeout budget. On timeout cancel and join remaining workers.
    pub fn stop(self: *Manager) !void {
        if (self.state != .running) return error.NotRunning;
        self.synced.store(false, .release);
        const begin = Io.Clock.awake.now(self.io);
        for (self.controllers.items) |c| c.close(c.ptr);
        errdefer self.cancel();
        var failure: ?anyerror = null;
        while (self.active_controllers > 0) {
            const c = self.controllers.items[self.active_controllers - 1];
            try c.drain(c.ptr, self.remaining(begin, self.options.drain_timeout_ns));
            c.join(c.ptr) catch |err| {
                if (err == error.Canceled) return err;
                if (failure == null) failure = err;
            };
            self.active_controllers -= 1;
        }
        self.stopServices();
        for (self.services.items) |s| {
            if (failure == null) failure = s.failure(s.ptr);
        }
        if (failure) |err| return err;
    }

    /// Cancel and join workers without waiting for queued work to drain.
    pub fn cancel(self: *Manager) void {
        self.synced.store(false, .release);
        while (self.active_controllers > 0) {
            self.active_controllers -= 1;
            const c = self.controllers.items[self.active_controllers];
            c.cancel(c.ptr);
        }
        self.stopServices();
    }
};

const TestCache = struct {
    fail: bool = false,
    phase: enum { idle, starting, synced, closed } = .idle,

    fn start(self: *TestCache) !void {
        try t.expectEqual(.idle, self.phase);
        self.phase = .starting;
    }

    fn waitForSync(self: *TestCache, timeout: u64) !void {
        try t.expectEqual(.starting, self.phase);
        if (self.fail or timeout == 0) return error.SyncFailure;
        self.phase = .synced;
    }

    fn cancel(self: *TestCache) void {
        self.phase = .closed;
    }
};

test "cache sync precedes two controllers, drain precedes cache stop" {
    const R = struct {
        cache: *TestCache,
        calls: u32 = 0,

        pub fn reconcile(self: *@This(), _: ctrl.Context, _: ctrl.Request) !ctrl.Result {
            if (self.cache.phase != .synced) return error.Unsynced;
            self.calls += 1;
            return .done;
        }
    };
    var cache: TestCache = .{};
    var r1: R = .{ .cache = &cache };
    var r2: R = .{ .cache = &cache };
    var c1 = ctrl.Controller(R).init(t.allocator, t.io, &r1, .{});
    defer c1.deinit();
    var c2 = ctrl.Controller(R).init(t.allocator, t.io, &r2, .{});
    defer c2.deinit();
    var m = Manager.init(t.allocator, t.io, .{});
    defer m.deinit();
    try m.addCache(&cache);
    try m.addController(&c1);
    try t.expectError(error.DuplicateRegistration, m.addController(&c1));
    try m.addController(&c2);
    try c1.enqueue("alpha");
    try c2.enqueue("beta");
    try m.start();
    try t.expect(m.ready());
    try t.expectError(error.RegistrationClosed, m.addCache(&cache));
    try m.stop();
    try t.expect(!m.ready());
    try t.expectEqual(1, r1.calls);
    try t.expectEqual(1, r2.calls);
    try t.expectEqual(.closed, cache.phase);
}

test "failed sync rolls back all shared services" {
    var a: TestCache = .{};
    var b: TestCache = .{ .fail = true };
    var m = Manager.init(t.allocator, t.io, .{});
    defer m.deinit();
    try m.addCache(&a);
    try m.addCache(&b);
    try t.expectError(error.SyncFailure, m.start());
    try t.expectEqual(.closed, a.phase);
    try t.expectEqual(.closed, b.phase);
}

test "fatal controller error terminates manager and stops other workers" {
    const R = struct {
        fn fail(_: anyerror) ctrl.Decision {
            return .fail;
        }

        pub fn reconcile(_: *@This(), _: ctrl.Context, _: ctrl.Request) !ctrl.Result {
            return error.InvalidConfiguration;
        }
    };
    var r: R = .{};
    var c = ctrl.Controller(R).init(t.allocator, t.io, &r, .{ .error_policy = R.fail, .max_concurrent_reconciles = 2 });
    defer c.deinit();
    var m = Manager.init(t.allocator, t.io, .{});
    defer m.deinit();
    try m.addController(&c);
    try c.enqueue("key");
    try t.expectError(error.InvalidConfiguration, m.run());
    try t.expect(c.joined);
    try t.expect(!m.ready());
}

test "drain deadline cancels in-flight reconciliation and joins" {
    const R = struct {
        entered: Io.Event = .unset,

        pub fn reconcile(r: *@This(), ctx: ctrl.Context, _: ctrl.Request) !ctrl.Result {
            r.entered.set(ctx.io);
            try ctx.io.sleep(.fromSeconds(30), .awake);
            return error.WaitExpired;
        }
    };
    var r: R = .{};
    var c = ctrl.Controller(R).init(t.allocator, t.io, &r, .{});
    defer c.deinit();
    var m = Manager.init(t.allocator, t.io, .{ .drain_timeout_ns = std.time.ns_per_ms });
    defer m.deinit();
    try m.addController(&c);
    try c.enqueue("key");
    try m.start();
    try r.entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try t.expectError(error.Timeout, m.stop());
    try t.expect(c.joined);
    try t.expectEqual(0, c.metrics().active);
    try t.expectEqual(1, c.queue.metrics().completed);
}

test "manager pre-signaled stop drains once and rejects lifecycle reuse" {
    var service: TestCache = .{};
    var m = Manager.init(t.allocator, t.io, .{});
    defer m.deinit();
    try t.expectError(error.NotRunning, m.stop());
    try m.addCache(&service);
    try t.expectError(error.DuplicateRegistration, m.addCache(&service));
    m.requestStop();
    try m.run();
    try t.expect(!m.ready());
    try t.expectEqual(.closed, service.phase);
    try t.expectError(error.AlreadyStarted, m.start());
    try t.expectError(error.NotRunning, m.stop());
}

test "manager propagates a managed service failure after joining the service" {
    const ServiceProbe = struct {
        signal: ?*Io.Event = null,
        stopped: bool = false,

        pub fn startManaged(self: *@This(), wake: *Io.Event) !void {
            self.signal = wake;
        }

        fn waitForSync(self: *@This(), _: u64) !void {
            const signal = self.signal orelse return error.NotStarted;
            signal.set(t.io);
        }

        fn cancel(self: *@This()) void {
            self.stopped = true;
        }

        pub fn serviceFailure(self: *@This()) ?anyerror {
            return if (self.stopped) error.WatchFailed else error.UnjoinedService;
        }
    };
    var service: ServiceProbe = .{};
    var m = Manager.init(t.allocator, t.io, .{});
    defer m.deinit();
    try m.addCache(&service);
    try t.expectError(error.WatchFailed, m.run());
    try t.expect(service.stopped);
    try t.expectEqual(0, m.active_services);
}

test "controller startup failure cancels launched peers and unregisters failure signals" {
    const R = struct {
        pub fn reconcile(_: *@This(), _: ctrl.Context, _: ctrl.Request) !ctrl.Result {
            return error.UnexpectedWork;
        }
    };
    var r: R = .{};
    var c1 = ctrl.Controller(R).init(t.allocator, t.io, &r, .{});
    defer c1.deinit();
    var c2 = ctrl.Controller(R).init(t.allocator, t.io, &r, .{ .max_concurrent_reconciles = 0 });
    defer c2.deinit();
    var service: TestCache = .{};
    var m = Manager.init(t.allocator, t.io, .{});
    defer m.deinit();
    try m.addCache(&service);
    try m.addController(&c1);
    try m.addController(&c2);
    try t.expectError(error.InvalidConcurrency, m.start());
    try t.expect(c1.joined and !c2.started);
    try t.expect(c1.failure_event == null and c2.failure_event == null);
    try t.expectEqual(.closed, service.phase);
    try t.expectEqual(0, m.active_controllers);
    try t.expect(!m.ready());
}

test "failed manager registration frees all earlier allocations" {
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn exercise(a: A) !void {
            var services: [24]TestCache = @splat(.{});
            var m = Manager.init(a, t.io, .{});
            defer m.deinit();
            for (&services, 0..) |*service, i| {
                errdefer std.debug.assert(m.services.items.len == i);
                try m.addCache(service);
            }
            try m.start();
            try m.stop();
            for (services) |service| try t.expectEqual(.closed, service.phase);
        }
    }.exercise, .{});
}
