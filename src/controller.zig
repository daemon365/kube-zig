//! Key-based reconciliation, resource event routing, predicates and lifecycle.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const Str = []const u8;
const api = @import("api.zig");
const Meta = api.meta.v1.ObjectMeta;
const wq = @import("workqueue.zig");
const t = std.testing;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

/// Borrowed during a single reconcile call. Empty namespace means cluster scope.
pub const Request = struct {
    namespace: Str = "",
    name: Str,

    pub fn parse(key: Str) !Request {
        if (key.len == 0) return error.InvalidKey;
        const sep = std.mem.indexOfScalar(u8, key, '/') orelse return .{ .name = key };
        if (sep == 0 or sep + 1 == key.len or std.mem.indexOfScalar(u8, key[sep + 1 ..], '/') != null)
            return error.InvalidKey;
        return .{ .namespace = key[0..sep], .name = key[sep + 1 ..] };
    }

    pub fn fromMeta(m: Meta) !Request {
        return .{ .namespace = m.namespace orelse "", .name = m.name orelse return error.MissingName };
    }
};

/// Scratch allocations are freed after each attempt. Use ctx.io for all
/// cancellation points. No references may escape the reconcile call.
pub const Context = struct {
    io: Io,
    scratch: A,
    attempt: u32,
};

pub const Result = union(enum) {
    done,
    requeue,
    requeue_after_ns: u64,
};

pub const Decision = enum { retry, drop, fail };
pub const ErrorPolicy = *const fn (anyerror) Decision;

pub const Options = struct {
    max_concurrent_reconciles: usize = 1,
    reconcile_timeout_ns: ?u64 = null,
    queue: wq.Queue.Options = .{ .max_retries = 15 },
    error_policy: ?ErrorPolicy = null,
};

pub const Metrics = struct {
    attempts: u64 = 0,
    active: usize = 0,
    errors: u64 = 0,
    timed_out: u64 = 0,
    dropped: u64 = 0,
    duration_ns: u128 = 0,
};

/// Add has only after, delete only before, update both. Borrowed until onEvent returns.
pub const Event = struct {
    resource: api.Resource,
    before: ?Meta = null,
    after: ?Meta = null,

    fn changedIdentity(e: Event) bool {
        if (e.before == null or e.after == null) return true;
        const a = e.before.?;
        const b = e.after.?;
        return !eq(a.uid orelse "", b.uid orelse "") or
            ((a.deletionTimestamp == null) != (b.deletionTimestamp == null));
    }
};

pub const Predicate = *const fn (Event) bool;

pub const predicates = struct {
    /// Add, delete, replacement and a newly pending deletion always pass.
    pub fn generationChanged(e: Event) bool {
        return e.changedIdentity() or e.before.?.generation != e.after.?.generation;
    }

    pub fn resourceVersionChanged(e: Event) bool {
        return e.changedIdentity() or !eq(e.before.?.resourceVersion orelse "", e.after.?.resourceVersion orelse "");
    }

    fn sameMap(a: ?std.json.ArrayHashMap(Str), b: ?std.json.ArrayHashMap(Str)) bool {
        if (a == null or b == null) return a == null and b == null;
        if (a.?.map.count() != b.?.map.count()) return false;
        var it = a.?.map.iterator();
        while (it.next()) |kv| {
            if (!eq(kv.value_ptr.*, b.?.map.get(kv.key_ptr.*) orelse return false)) return false;
        }
        return true;
    }

    pub fn labelsChanged(e: Event) bool {
        return e.changedIdentity() or !sameMap(e.before.?.labels, e.after.?.labels);
    }

    pub fn annotationsChanged(e: Event) bool {
        return e.changedIdentity() or !sameMap(e.before.?.annotations, e.after.?.annotations);
    }

    pub fn all(comptime a: Predicate, comptime b: Predicate) Predicate {
        return struct {
            fn check(e: Event) bool {
                return a(e) and b(e);
            }
        }.check;
    }

    pub fn either(comptime a: Predicate, comptime b: Predicate) Predicate {
        return struct {
            fn check(e: Event) bool {
                return a(e) or b(e);
            }
        }.check;
    }

    pub fn negate(comptime a: Predicate) Predicate {
        return struct {
            fn check(e: Event) bool {
                return !a(e);
            }
        }.check;
    }
};

/// A mapper can emit zero or more keys. Emitted bytes are copied immediately.
pub const Emitter = struct {
    queue: *wq.Queue,

    pub fn emit(self: Emitter, req: Request) !void {
        if (req.name.len == 0 or std.mem.indexOfScalar(u8, req.name, '/') != null or
            std.mem.indexOfScalar(u8, req.namespace, '/') != null) return error.InvalidKey;
        if (req.namespace.len == 0) return self.queue.add(req.name);
        var stack: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&stack, "{s}/{s}", .{ req.namespace, req.name }) catch return error.KeyTooLong;
        try self.queue.add(key);
    }
};

pub const MapFunc = *const fn (Meta, Emitter) anyerror!void;
const Route = struct { resource: api.Resource, map: ?MapFunc = null };

/// Compile-time routing. Pass generated resource types or CRD types with a
/// compatible resource declaration. A null mapping denotes controller ownership.
pub fn Builder(comptime R: type) type {
    return struct {
        const Self = @This();
        primary: ?api.Resource = null,
        routes: []const Route = &.{},
        filter: ?Predicate = null,

        pub fn forResource(comptime T: type) Self {
            return .{ .primary = T.resource };
        }

        pub fn owns(comptime self: Self, comptime T: type) Self {
            return .{ .primary = self.primary, .filter = self.filter, .routes = self.routes ++ [_]Route{.{ .resource = T.resource }} };
        }

        pub fn watches(comptime self: Self, comptime T: type, comptime map: MapFunc) Self {
            return .{ .primary = self.primary, .filter = self.filter, .routes = self.routes ++ [_]Route{.{ .resource = T.resource, .map = map }} };
        }

        pub fn withPredicate(comptime self: Self, comptime filter: Predicate) Self {
            return .{ .primary = self.primary, .routes = self.routes, .filter = filter };
        }

        pub fn complete(comptime self: Self, a: A, io: Io, reconciler: *R, options: Options) Controller(R) {
            var c = Controller(R).init(a, io, reconciler, options);
            c.routing = self;
            return c;
        }
    };
}

fn sameType(a: api.Resource, b: api.Resource) bool {
    return eq(a.group, b.group) and eq(a.version, b.version) and eq(a.kind, b.kind);
}

fn enqueueOwner(m: Meta, primary: api.Resource, out: Emitter) !void {
    for (m.ownerReferences orelse return) |ref| {
        if (!(ref.controller orelse false) or !eq(ref.kind orelse continue, primary.kind)) continue;
        const gv = ref.apiVersion orelse continue;
        const group = if (std.mem.indexOfScalar(u8, gv, '/')) |i| gv[0..i] else "";
        if (!eq(group, primary.group)) continue;
        try out.emit(.{
            .name = ref.name orelse return error.MissingName,
            .namespace = if (primary.namespaced) m.namespace orelse return error.MissingNamespace else "",
        });
    }
}

/// R implements reconcile(*R, Context, Request) !Result and must be safe for
/// concurrent calls on different keys when using more than one worker.
pub fn Controller(comptime R: type) type {
    return struct {
        const Self = @This();
        allocator: A,
        io: Io,
        reconciler: *R,
        options: Options,
        queue: wq.Queue,
        routing: Builder(R) = .{},
        workers: Io.Group = .init,
        started: bool = false,
        joined: bool = false,
        mutex: Io.Mutex = .init,
        counters: Metrics = .{},
        failure: ?anyerror = null,
        failure_event: ?*Io.Event = null,

        /// Borrow reconciler until deinit. Do not move after registration or start.
        pub fn init(a: A, io: Io, reconciler: *R, options: Options) Self {
            return .{ .allocator = a, .io = io, .reconciler = reconciler, .options = options, .queue = .init(a, io, options.queue) };
        }

        /// Stop any remaining workers before freeing queued keys.
        pub fn deinit(self: *Self) void {
            self.cancel();
            self.queue.deinit();
            self.* = undefined;
        }

        /// Safe for concurrent external producers.
        pub fn enqueue(self: *Self, key: Str) !void {
            _ = try Request.parse(key);
            try self.queue.add(key);
        }

        /// Route an event from any source. Both sides of an owner transfer
        /// are mapped, so the previous owner also gets a chance to reconcile.
        pub fn onEvent(self: *Self, event: Event) !void {
            const primary = self.routing.primary orelse return error.MissingPrimary;
            if (event.before == null and event.after == null) return error.EmptyEvent;
            if (self.routing.filter) |filter| if (!filter(event)) return;
            const out: Emitter = .{ .queue = &self.queue };
            if (sameType(primary, event.resource)) {
                const req = try Request.fromMeta(event.after orelse event.before.?);
                if (primary.namespaced != (req.namespace.len > 0)) return error.InvalidScope;
                try out.emit(req);
            }
            for (self.routing.routes) |r| {
                if (!sameType(event.resource, r.resource)) continue;
                for ([_]?Meta{ event.before, event.after }) |maybe| {
                    const m = maybe orelse continue;
                    if (r.map) |map| try map(m, out) else try enqueueOwner(m, primary, out);
                }
            }
        }

        /// Launch the configured worker group once. Lifecycle methods except
        /// shutDown need a single owner. Scheduling failure cancels the group.
        pub fn start(self: *Self) !void {
            if (self.started or self.joined) return error.AlreadyStarted;
            if (self.options.max_concurrent_reconciles == 0) return error.InvalidConcurrency;
            self.started = true;
            errdefer self.cancel();
            for (0..self.options.max_concurrent_reconciles) |_| try self.workers.concurrent(self.io, worker, .{self});
        }

        pub fn shutDown(self: *Self) void {
            self.queue.shutDown();
        }

        /// Request cancellation of all in-flight calls and wait for them.
        pub fn cancel(self: *Self) void {
            if (self.joined) return;
            self.shutDown();
            self.workers.cancel(self.io);
            self.joined = true;
        }

        /// Await workers and propagate the first fatal reconciliation error.
        pub fn join(self: *Self) !void {
            if (!self.started) return error.NotStarted;
            if (!self.joined) {
                defer self.joined = true;
                try self.workers.await(self.io);
            }
            if (self.failure) |err| return err;
        }

        pub fn metrics(self: *Self) Metrics {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.counters;
        }

        fn fail(self: *Self, err: anyerror) void {
            self.mutex.lockUncancelable(self.io);
            if (self.failure == null) self.failure = err;
            self.mutex.unlock(self.io);
            self.shutDown();
            if (self.failure_event) |event| event.set(self.io);
        }

        fn worker(self: *Self) Io.Cancelable!void {
            while (try self.queue.get()) |key| {
                defer self.queue.done(key);
                self.process(key) catch |err| switch (err) {
                    error.ShutDown => self.queue.forget(key),
                    error.Canceled => return error.Canceled,
                    else => self.fail(err),
                };
            }
        }

        fn invoke(self: *Self, ctx: Context, req: Request) anyerror!Result {
            return self.reconciler.reconcile(ctx, req);
        }

        fn attempt(self: *Self, key: Str) anyerror!Result {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const ctx: Context = .{ .io = self.io, .scratch = arena.allocator(), .attempt = self.queue.numRequeues(key) +| 1 };
            const req = try Request.parse(key);
            const limit = self.options.reconcile_timeout_ns orelse return self.invoke(ctx, req);
            const Outcome = union(enum) { result: anyerror!Result, timer: Io.Cancelable!void };
            var buf: [2]Outcome = undefined;
            var race = Io.Select(Outcome).init(self.io, &buf);
            defer race.cancelDiscard();
            try race.concurrent(.timer, Io.sleep, .{ self.io, .fromNanoseconds(limit), .awake });
            try race.concurrent(.result, invoke, .{ self, ctx, req });
            switch (try race.await()) {
                .result => |r| return r,
                .timer => |timer| {
                    try timer;
                    return error.ReconcileTimeout;
                },
            }
        }

        fn drop(self: *Self, key: Str) void {
            self.queue.forget(key);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.counters.dropped +|= 1;
        }

        fn process(self: *Self, key: Str) !void {
            self.mutex.lockUncancelable(self.io);
            self.counters.attempts +|= 1;
            self.counters.active += 1;
            self.mutex.unlock(self.io);
            const start_time = Io.Clock.awake.now(self.io);
            const outcome = self.attempt(key);
            const duration = start_time.untilNow(self.io, .awake);
            self.mutex.lockUncancelable(self.io);
            self.counters.duration_ns +|= @intCast(duration.nanoseconds);
            self.counters.active -= 1;
            if (outcome) |_| {} else |err| {
                self.counters.errors +|= 1;
                if (err == error.ReconcileTimeout) self.counters.timed_out +|= 1;
            }
            self.mutex.unlock(self.io);
            const result = outcome catch |err| result: {
                if (err == error.Canceled) return error.Canceled;
                const decision = if (self.options.error_policy) |policy| policy(err) else Decision.retry;
                switch (decision) {
                    .fail => return self.fail(err),
                    .drop => return self.drop(key),
                    .retry => break :result Result.requeue,
                }
            };
            switch (result) {
                .done => self.queue.forget(key),
                .requeue => if (!try self.queue.addRateLimited(key)) self.drop(key),
                .requeue_after_ns => |delay| {
                    self.queue.forget(key);
                    try self.queue.addAfter(key, delay);
                },
            }
        }
    };
}

test "idempotent reconciliation, transient errors, timed requeue and retry reset" {
    const R = struct {
        writes: u32 = 0,
        calls: u32 = 0,
        synced: Io.Event = .unset,

        pub fn reconcile(r: *@This(), ctx: Context, req: Request) !Result {
            try t.expectEqualStrings("test", req.namespace);
            try t.expectEqualStrings("example", req.name);
            r.calls += 1;
            if (r.calls == 1) return error.Conflict;
            if (r.writes == 0) {
                try t.expectEqual(2, ctx.attempt);
                r.writes += 1;
                return .{ .requeue_after_ns = std.time.ns_per_ms };
            }
            try t.expectEqual(1, ctx.attempt);
            r.synced.set(ctx.io);
            return .done;
        }
    };
    var r: R = .{};
    var c = Controller(R).init(t.allocator, t.io, &r, .{ .max_concurrent_reconciles = 3 });
    defer c.deinit();
    try t.expectError(error.InvalidKey, c.enqueue("/a"));
    try t.expectError(error.InvalidKey, c.enqueue("b/a/c"));
    try c.enqueue("test/example");
    try c.start();
    try r.synced.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try c.queue.shutDownWithDrainFor(std.time.ns_per_s);
    try c.join();
    try t.expectEqual(1, r.writes);
    try t.expectEqual(3, c.metrics().attempts);
    try t.expectEqual(1, c.metrics().errors);
    try t.expectEqual(1, c.queue.metrics().retries);
}

/// Add or remove a finalizer without mutating shared slices. The replacement
/// slice lives in the caller's arena. Strings are borrowed from the inputs.
pub fn setFinalizer(arena: A, m: *Meta, name: Str, present: bool) !bool {
    if (name.len == 0) return error.InvalidFinalizer;
    const old = m.finalizers orelse &.{};
    var found: usize = 0;
    for (old) |s| {
        if (eq(s, name)) found += 1;
    }
    if (present == (found != 0)) return false;
    if (present and m.deletionTimestamp != null) return error.DeletionInProgress;
    const updated = try arena.alloc(Str, if (present) old.len + 1 else old.len - found);
    var i: usize = 0;
    for (old) |s| {
        if (!eq(s, name)) {
            updated[i] = s;
            i += 1;
        }
    }
    if (present) updated[i] = name;
    m.finalizers = updated;
    return true;
}

/// Set the controlling owner without replacing another controller. Allocates
/// a new slice in arena and borrows the source names and UIDs.
pub fn setControllerReference(arena: A, comptime Parent: type, owner: Meta, child: *Meta) !bool {
    const r = Parent.resource;
    const ns = owner.namespace orelse "";
    if (r.namespaced != (ns.len != 0) or (r.namespaced and !eq(ns, child.namespace orelse ""))) return error.InvalidScope;
    const uid = owner.uid orelse return error.MissingUID;
    const name = owner.name orelse return error.MissingName;
    if (uid.len == 0 or name.len == 0) return error.InvalidOwner;
    const gv: Str = comptime if (r.group.len == 0) r.version else r.group ++ "/" ++ r.version;
    const old = child.ownerReferences orelse &.{};
    var replace: ?usize = null;
    for (old, 0..) |ref, i| {
        if (eq(ref.uid orelse "", uid)) {
            replace = i;
        } else if (ref.controller orelse false) return error.AlreadyOwned;
    }
    if (replace) |i| {
        const existing = old[i];
        if ((existing.controller orelse false) and eq(existing.kind orelse "", r.kind) and
            eq(existing.name orelse "", name) and eq(existing.apiVersion orelse "", gv)) return false;
    }

    const updated = try arena.alloc(api.meta.v1.OwnerReference, old.len + @as(usize, @intFromBool(replace == null)));
    @memcpy(updated[0..old.len], old);
    updated[replace orelse old.len] = .{
        .uid = uid,
        .apiVersion = gv,
        .kind = r.kind,
        .name = name,
        .controller = true,
        .blockOwnerDeletion = if (replace) |i| old[i].blockOwnerDeletion else null,
    };
    child.ownerReferences = updated;
    return true;
}

test "builder routes primary, owner transfer and cross-resource mapping" {
    const R = struct {
        fn map(m: Meta, out: Emitter) !void {
            try out.emit(.{ .namespace = m.namespace.?, .name = "shared" });
        }

        pub fn reconcile(_: *@This(), _: Context, _: Request) !Result {
            return error.UnexpectedWorker;
        }
    };
    var r: R = .{};
    const p = predicates;
    const builder = comptime Builder(R).forResource(api.Deployment).owns(api.Pod).watches(api.ConfigMap, R.map)
        .withPredicate(p.either(p.resourceVersionChanged, p.all(p.generationChanged, p.negate(p.labelsChanged))));
    var c = builder.complete(t.allocator, t.io, &r, .{});
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old: Meta = .{ .name = "old", .namespace = "ns", .uid = "o" };
    const new: Meta = .{ .name = "new", .namespace = "ns", .uid = "n" };
    var pod1: Meta = .{ .name = "child", .namespace = "ns", .resourceVersion = "v1" };
    var pod2: Meta = .{ .name = "child", .namespace = "ns", .resourceVersion = "v2" };
    try t.expect(try setControllerReference(a, api.Deployment, old, &pod1));
    try t.expect(!try setControllerReference(a, api.Deployment, old, &pod1));
    try t.expectError(error.AlreadyOwned, setControllerReference(a, api.Deployment, new, &pod1));
    try t.expect(try setControllerReference(a, api.Deployment, new, &pod2));
    try t.expect(try setFinalizer(a, &pod2, "example.org/cleanup", true));
    try t.expect(!try setFinalizer(a, &pod2, "example.org/cleanup", true));
    try t.expect(try setFinalizer(a, &pod2, "example.org/cleanup", false));
    const duplicate: Event = .{ .resource = api.Deployment.resource, .before = old, .after = old };
    try t.expect(!p.annotationsChanged(duplicate));
    try c.onEvent(duplicate);
    try t.expectEqual(0, c.queue.len());
    try c.onEvent(.{ .resource = api.Pod.resource, .before = pod1, .after = pod2 });
    try c.onEvent(.{ .resource = api.Deployment.resource, .after = old });
    try c.onEvent(.{ .resource = api.ConfigMap.resource, .before = old });
    for ([_]Str{ "ns/old", "ns/new", "ns/shared" }) |key| {
        const item = c.queue.tryGet().?;
        defer c.queue.done(item);
        try t.expectEqualStrings(key, item);
    }
    try t.expectEqual(0, c.queue.len());
}

test "reconcile timeout cancels and joins the callback before failing" {
    const R = struct {
        fn policy(_: anyerror) Decision {
            return .fail;
        }

        pub fn reconcile(_: *@This(), ctx: Context, _: Request) !Result {
            try ctx.io.sleep(.fromSeconds(30), .awake);
            return error.MissedDeadline;
        }
    };
    var r: R = .{};
    var c = Controller(R).init(t.allocator, t.io, &r, .{ .reconcile_timeout_ns = 10 * std.time.ns_per_ms, .error_policy = R.policy });
    defer c.deinit();
    try c.enqueue("key");
    try c.start();
    try t.expectError(error.ReconcileTimeout, c.join());
    try t.expectEqual(1, c.metrics().timed_out);
    try t.expectEqual(0, c.metrics().active);
    try t.expectEqual(1, c.queue.metrics().completed);
}

test "request and emitter reject malformed names without queue side effects" {
    var q = wq.Queue.init(t.allocator, t.io, .{});
    defer q.deinit();
    const out: Emitter = .{ .queue = &q };
    for ([_]Str{ "", "/name", "ns/", "ns/a/b" }) |key| try t.expectError(error.InvalidKey, Request.parse(key));
    try t.expectError(error.MissingName, Request.fromMeta(.{}));
    try t.expectError(error.InvalidKey, out.emit(.{ .name = "a/b" }));
    try t.expectError(error.InvalidKey, out.emit(.{ .name = "ok", .namespace = "a/b" }));
    const too_long: [512]u8 = @splat('a');
    try t.expectError(error.KeyTooLong, out.emit(.{ .name = &too_long, .namespace = "ns" }));
    try t.expectEqual(0, q.len());
    try out.emit(.{ .name = "cluster" });
    const key = q.tryGet().?;
    defer q.done(key);
    try t.expectEqualStrings("cluster", key);
    try t.expectEqualStrings("", (try Request.parse(key)).namespace);
}

test "metadata predicates compare map contents independently of insertion order" {
    const old = try std.json.parseFromSlice(Meta, t.allocator,
        \\{"uid":"u","labels":{"a":"1","b":"2"},"annotations":{"x":"y"}}
    , .{});
    defer old.deinit();
    const reordered = try std.json.parseFromSlice(Meta, t.allocator,
        \\{"uid":"u","labels":{"b":"2","a":"1"},"annotations":{"x":"z"}}
    , .{});
    defer reordered.deinit();
    var event: Event = .{ .resource = api.Pod.resource, .before = old.value, .after = reordered.value };
    try t.expect(!predicates.labelsChanged(event));
    try t.expect(predicates.annotationsChanged(event));
    event.after.?.labels = null;
    try t.expect(predicates.labelsChanged(event));
    event.after = old.value;
    event.after.?.uid = "replacement";
    try t.expect(predicates.generationChanged(event));
    event.after = old.value;
    event.after.?.deletionTimestamp = "2025-01-01T00:00:00Z";
    try t.expect(predicates.resourceVersionChanged(event));
}

test "ownership promotion preserves deletion policy and rejects invalid scope or identity" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original: api.meta.v1.OwnerReference = .{ .uid = "id", .controller = false, .blockOwnerDeletion = true };
    var child: Meta = .{ .namespace = "ns", .ownerReferences = &.{original} };
    try t.expectError(error.InvalidScope, setControllerReference(a, api.Pod, .{ .namespace = "foreign" }, &child));
    try t.expectError(error.MissingUID, setControllerReference(a, api.Namespace, .{}, &child));
    try t.expectError(error.MissingName, setControllerReference(a, api.Namespace, .{ .uid = "id" }, &child));
    try t.expectError(error.InvalidOwner, setControllerReference(a, api.Namespace, .{ .uid = "", .name = "ns" }, &child));
    try t.expect(try setControllerReference(a, api.Namespace, .{ .uid = "id", .name = "ns" }, &child));
    try t.expectEqual(1, child.ownerReferences.?.len);
    const owner = child.ownerReferences.?[0];
    try t.expect(owner.controller.? and owner.blockOwnerDeletion.?);
    try t.expectEqualStrings("v1", owner.apiVersion.?);
    try t.expect(!original.controller.?);
}

test "finalizer removal preserves unrelated entries, forbids additions during deletion and unwinds OOM" {
    var m: Meta = .{ .deletionTimestamp = "2025-01-01T00:00:00Z", .finalizers = &.{ "keep", "own", "own" } };
    try t.expectError(error.InvalidFinalizer, setFinalizer(t.allocator, &m, "", true));
    try t.expectError(error.DeletionInProgress, setFinalizer(t.allocator, &m, "other", true));
    var failed = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, setFinalizer(failed.allocator(), &m, "own", false));
    try t.expectEqual(3, m.finalizers.?.len);
    try t.expect(try setFinalizer(t.allocator, &m, "own", false));
    defer t.allocator.free(m.finalizers.?);
    try t.expectEqual(1, m.finalizers.?.len);
    try t.expectEqualStrings("keep", m.finalizers.?[0]);
}

test "controller rejects empty or unscoped events and unrelated owners" {
    const R = struct {};
    var r: R = .{};
    var raw = Controller(R).init(t.allocator, t.io, &r, .{});
    defer raw.deinit();
    try t.expectError(error.MissingPrimary, raw.onEvent(.{ .resource = api.Pod.resource }));
    const builder = comptime Builder(R).forResource(api.Deployment).owns(api.Pod);
    var c = builder.complete(t.allocator, t.io, &r, .{});
    defer c.deinit();
    try t.expectError(error.EmptyEvent, c.onEvent(.{ .resource = api.Deployment.resource }));
    try t.expectError(error.InvalidScope, c.onEvent(.{ .resource = api.Deployment.resource, .before = .{ .name = "absent" } }));
    try c.onEvent(.{ .resource = api.Pod.resource, .after = .{ .ownerReferences = &.{
        .{ .kind = "Deployment", .apiVersion = "other/v1", .controller = true, .name = "unrelated" },
        .{ .kind = "Deployment", .apiVersion = "apps/v1", .controller = false, .name = "not-controller" },
    } } });
    try t.expectError(error.MissingNamespace, c.onEvent(.{ .resource = api.Pod.resource, .before = .{ .ownerReferences = &.{
        .{ .kind = "Deployment", .apiVersion = "apps/v1", .controller = true, .name = "owner" },
    } } }));
    try t.expectEqual(0, c.queue.len());
}

test "terminal policy and exhausted retries clear failure history without rescheduling" {
    const R = struct {
        fn policy(err: anyerror) Decision {
            return if (err == error.InvalidSpec) .drop else .retry;
        }

        pub fn reconcile(_: *@This(), _: Context, req: Request) !Result {
            if (eq(req.name, "terminal")) return error.InvalidSpec;
            return .requeue;
        }
    };
    var r: R = .{};
    var c = Controller(R).init(t.allocator, t.io, &r, .{ .queue = .{ .max_retries = 0 }, .error_policy = R.policy, .reconcile_timeout_ns = 5 * std.time.ns_per_s });
    defer c.deinit();
    try t.expectError(error.NotStarted, c.join());
    for ([_]Str{ "terminal", "retry" }) |key| {
        try c.enqueue(key);
        const held = c.queue.tryGet().?;
        defer c.queue.done(held);
        try c.process(held);
        try t.expectEqual(0, c.queue.numRequeues(held));
    }
    try t.expectEqual(2, c.metrics().dropped);
    try t.expectEqual(1, c.metrics().errors);
    try t.expectEqual(1, c.queue.metrics().exhausted);
    try t.expectEqual(0, c.queue.len());
    try t.expectEqual(0, c.queue.metrics().delayed);
}
