//! One writer per informer. Readers may call getCopy/count/hasSynced from any
//! task. Listeners run synchronously outside the lock and must not re-enter writes.

const std = @import("std");
const m = @import("machinery.zig");
const watch = @import("watch.zig");
const api = @import("api.zig");
const client = @import("client.zig");
const transport = @import("transport.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Io = std.Io;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub const Object = struct {
    key: Str,
    uid: Str,
    rv: Str,
    json: Str,

    fn init(a: A, v: m.Value) !Object {
        const meta = m.field(v, "metadata") orelse return error.MissingMetadata;
        const name = m.string(meta, "name") orelse return error.MissingName;
        const ns: Str = m.string(meta, "namespace") orelse "";
        if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null or std.mem.findScalar(u8, ns, '/') != null) return error.InvalidKey;
        const key = if (ns.len == 0) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ ns, name });
        errdefer a.free(key);
        const uid = try a.dupe(u8, m.string(meta, "uid") orelse "");
        errdefer a.free(uid);
        const rv = try a.dupe(u8, m.string(meta, "resourceVersion") orelse return error.MissingResourceVersion);
        errdefer a.free(rv);
        return .{ .key = key, .uid = uid, .rv = rv, .json = try std.json.Stringify.valueAlloc(a, v, .{}) };
    }

    fn free(self: Object, a: A) void {
        a.free(self.key);
        a.free(self.uid);
        a.free(self.rv);
        a.free(self.json);
    }
};

const Map = std.StringHashMapUnmanaged(Object);

fn clear(a: A, map: *Map) void {
    var it = map.valueIterator();
    while (it.next()) |v| v.free(a);
    map.deinit(a);
}

/// Values are read-only and valid only during the notification.
pub const Change = struct {
    kind: enum { added, modified, deleted, resync },
    current: Object,
    previous: ?Object = null,
    tombstone: bool = false,
};

pub const Listener = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque, Change) void,
};

/// Snapshot of the local cache and its list/watch loop.
pub const Metrics = struct {
    objects: usize,
    lists: u64,
    reconnects: u64,
    synced: bool,
    initial_sync_ns: ?u128,
};

pub const SharedInformer = struct {
    allocator: A,
    io: Io,
    listeners: []const Listener = &.{},
    mutex: Io.Mutex = .init,
    map: Map = .empty,
    version: ?Str = null,
    synced: bool = false,
    initialized: Io.Event = .unset,
    lists: u64 = 0,
    reconnects: u64 = 0,
    initial_sync_ns: ?u128 = null,

    /// Listeners and their contexts must outlive the writer. The allocator
    /// must be thread-safe. Call deinit after all readers and writer exit.
    pub fn init(a: A, io: Io, listeners: []const Listener) SharedInformer {
        return .{ .allocator = a, .io = io, .listeners = listeners };
    }

    pub fn deinit(self: *SharedInformer) void {
        clear(self.allocator, &self.map);
        if (self.version) |v| self.allocator.free(v);
        self.* = undefined;
    }

    fn lock(self: *SharedInformer) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *SharedInformer) void {
        self.mutex.unlock(self.io);
    }

    pub fn hasSynced(self: *SharedInformer) bool {
        self.lock();
        defer self.unlock();
        return self.synced;
    }

    pub fn count(self: *SharedInformer) usize {
        self.lock();
        defer self.unlock();
        return self.map.count();
    }

    /// Concurrent readers obtain all counters under the same lock.
    pub fn metrics(self: *SharedInformer) Metrics {
        self.lock();
        defer self.unlock();
        return .{
            .objects = self.map.count(),
            .lists = self.lists,
            .reconnects = self.reconnects,
            .synced = self.synced,
            .initial_sync_ns = self.initial_sync_ns,
        };
    }

    pub fn getCopy(self: *SharedInformer, a: A, key: Str) !?[]u8 {
        self.lock();
        defer self.unlock();
        const obj = self.map.get(key) orelse return null;
        return try a.dupe(u8, obj.json);
    }

    pub fn lastSyncResourceVersion(self: *SharedInformer, a: A) !?[]u8 {
        self.lock();
        defer self.unlock();
        return try a.dupe(u8, self.version orelse return null);
    }

    fn notify(self: *SharedInformer, e: Change) void {
        for (self.listeners) |listener| listener.notify(listener.context, e);
    }

    fn change(self: *SharedInformer, old: ?Object, new: Object) void {
        if (old) |o| {
            if (eq(o.uid, new.uid)) {
                if (!eq(o.rv, new.rv)) self.notify(.{ .kind = .modified, .current = new, .previous = o });
                return;
            }
            self.notify(.{ .kind = .deleted, .current = o, .tombstone = true });
        }
        self.notify(.{ .kind = .added, .current = new });
    }

    /// Re-emit current objects without contacting the API server. Writer only.
    pub fn resync(self: *SharedInformer) void {
        var it = self.map.valueIterator();
        while (it.next()) |obj| self.notify(.{ .kind = .resync, .current = obj.* });
    }

    fn commit(self: *SharedInformer, v: Str) void {
        if (self.version) |s| self.allocator.free(s);
        self.version = v;
    }

    /// Build a complete paginated snapshot off-lock, then atomically install it.
    /// A failed page leaves the old objects and cursor intact.
    pub fn relist(self: *SharedInformer, c: client.DynamicClient, options: @import("rest.zig").Options) !void {
        const begin = Io.Clock.awake.now(self.io);
        const a = self.allocator;
        var stage: Map = .empty;
        defer clear(a, &stage);
        var rv: ?Str = null;
        defer if (rv) |v| a.free(v);
        var opts = options;
        opts.@"continue" = null;
        opts.watch = null;
        var token: ?Str = null;
        defer if (token) |s| a.free(s);
        while (true) {
            try self.io.checkCancel();
            self.lock();
            self.lists +|= 1;
            self.unlock();
            var r = try c.list(opts);
            defer r.deinit();
            try client.check(r.status);
            const page = try std.json.parseFromSlice(m.UnstructuredList, a, r.body, .{ .ignore_unknown_fields = true, .parse_numbers = false });
            defer page.deinit();
            const meta = page.value.metadata orelse return error.MissingMetadata;
            const version = meta.resourceVersion orelse return error.MissingResourceVersion;
            if (version.len == 0) return error.MissingResourceVersion;
            if (rv) |v| {
                if (!eq(v, version)) return error.SnapshotChanged;
            } else rv = try a.dupe(u8, version);
            for (page.value.items) |v| {
                const obj = try Object.init(a, v);
                errdefer obj.free(a);
                const slot = try stage.getOrPut(a, obj.key);
                if (slot.found_existing) return error.DuplicateObject;
                slot.value_ptr.* = obj;
            }

            const next = meta.@"continue" orelse break;
            if (next.len == 0) break;
            if (eq(next, token orelse "")) return error.RepeatedContinue;
            const owned = try a.dupe(u8, next);
            if (token) |v| a.free(v);
            token = owned;
            opts.@"continue" = owned;
        }
        self.lock();
        std.mem.swap(Map, &stage, &self.map);
        self.commit(rv.?);
        rv = null;
        self.unlock();
        var old = stage.valueIterator();
        while (old.next()) |obj| if (!self.map.contains(obj.key)) self.notify(.{ .kind = .deleted, .current = obj.*, .tombstone = true });
        var current = self.map.valueIterator();
        while (current.next()) |obj| self.change(stage.get(obj.key), obj.*);
        self.lock();
        if (!self.synced) self.initial_sync_ns = @intCast(begin.untilNow(self.io, .awake).nanoseconds);
        self.synced = true;
        self.unlock();
        self.initialized.set(self.io);
    }

    /// Apply a single decoded frame. Duplicate versions are coalesced. A stale
    /// delete for an old UID cannot erase the replacement.
    pub fn onEvent(self: *SharedInformer, event: watch.Event) !void {
        if (event.type == .ERROR) return if (event.expired()) error.Expired else error.WatchError;
        const a = self.allocator;
        const version = try a.dupe(u8, try event.resourceVersion());
        errdefer a.free(version);
        if (event.type == .BOOKMARK) {
            self.lock();
            self.commit(version);
            self.unlock();
            return;
        }

        const obj = try Object.init(a, event.object);
        var retained = false;
        defer if (!retained) obj.free(a);
        self.lock();
        const old = self.map.get(obj.key);
        if (event.type == .DELETED and old != null and !eq(old.?.uid, obj.uid)) {
            self.unlock();
            a.free(version);
            return;
        }
        if (event.type != .DELETED) {
            self.map.ensureUnusedCapacity(a, 1) catch |err| {
                self.unlock();
                return err;
            };
        }
        _ = self.map.remove(obj.key);
        if (event.type != .DELETED) {
            self.map.putAssumeCapacity(obj.key, obj);
            retained = true;
        }
        self.commit(version);
        self.unlock();
        defer if (old) |prev| prev.free(a);
        if (event.type == .DELETED) {
            self.notify(.{ .kind = .deleted, .current = obj, .previous = old, .tombstone = old == null });
        } else self.change(old, obj);
    }

    fn readStream(ctx: *anyopaque, r: *Io.Reader) anyerror!void {
        const self: *SharedInformer = @ptrCast(@alignCast(ctx));
        try watch.consume(self.allocator, r, 16 << 20, self);
    }

    /// Continuously LIST and WATCH a single collection until std.Io cancellation.
    /// Relist on HTTP or in-stream 410. Other transient errors use bounded jitter.
    pub fn run(self: *SharedInformer, http: *transport.Client, route: @import("rest.zig").Route, filters: Filters) !void {
        var relist_needed = true;
        var delay: u32 = 100;
        while (true) {
            try self.io.checkCancel();
            const start = Io.Clock.awake.now(self.io);
            self.cycle(http, route, filters, &relist_needed) catch |err| switch (err) {
                error.Expired => relist_needed = true,
                error.Canceled, error.OutOfMemory, error.Unauthorized, error.Forbidden, error.InvalidSegment, error.ClusterScoped, error.NotFound, error.BadRequest, error.Invalid, error.StreamTooLong => return err,
                else => {},
            };
            self.lock();
            self.reconnects +|= 1;
            self.unlock();
            if (start.durationTo(Io.Clock.awake.now(self.io)).toMilliseconds() > 10_000) delay = 100;
            var random: u32 = undefined;
            self.io.random(std.mem.asBytes(&random));
            try self.io.sleep(.fromMilliseconds(delay + random % delay), .awake);
            delay = @min(15_000, delay * 2);
        }
    }

    pub const Filters = struct { labelSelector: ?Str = null, fieldSelector: ?Str = null, limit: u64 = 500, timeoutSeconds: u32 = 20 };

    fn cycle(self: *SharedInformer, http: *transport.Client, route: @import("rest.zig").Route, f: Filters, need: *bool) !void {
        const a = self.allocator;
        if (need.*) {
            const rest = client.RESTClient.init(a, http);
            try self.relist(rest.dynamic(route.resource, route.namespace), .{ .limit = f.limit, .labelSelector = f.labelSelector, .fieldSelector = f.fieldSelector });
            need.* = false;
        }

        const path = try route.path(a, .GET, null, null, .{
            .labelSelector = f.labelSelector,
            .fieldSelector = f.fieldSelector,
            .watch = true,
            .allowWatchBookmarks = true,
            .resourceVersion = self.version,
            .timeoutSeconds = f.timeoutSeconds,
        });
        defer a.free(path);
        var r = try http.stream(a, path, .{ .context = self, .consume = readStream });
        defer r.deinit();
        if (r.status >= 400) {
            const doc = m.decode(a, r.body) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return client.check(r.status),
            };
            defer doc.deinit();
            if ((watch.Event{ .type = .ERROR, .object = doc.value }).expired()) return error.Expired;
        }
        try client.check(r.status);
    }
};

/// One-shot adapter for Manager.addCache. The manager borrows this service,
/// its informer and its HTTP client. All three must have stable addresses.
pub const Service = struct {
    informer: *SharedInformer,
    http: *transport.Client,
    route: @import("rest.zig").Route,
    filters: SharedInformer.Filters = .{},
    task: ?Io.Future(void) = null,
    stopped: Io.Event = .unset,
    failure: ?anyerror = null,

    fn work(self: *Service, wake: *Io.Event) void {
        const io = self.informer.io;
        self.informer.run(self.http, self.route, self.filters) catch |err| {
            if (err != error.Canceled) self.failure = err;
        };
        self.stopped.set(io);
        self.informer.initialized.set(io);
        wake.set(io);
    }

    pub fn startManaged(self: *Service, wake: *Io.Event) !void {
        if (self.task != null or self.stopped.isSet() or self.informer.hasSynced()) return error.AlreadyStarted;
        self.task = try self.informer.io.concurrent(work, .{ self, wake });
    }

    pub fn waitForSync(self: *Service, timeout_ns: u64) !void {
        try self.informer.initialized.waitTimeout(self.informer.io, .{
            .duration = .{ .clock = .awake, .raw = .fromNanoseconds(timeout_ns) },
        });
        if (self.stopped.isSet()) return self.failure orelse error.Canceled;
        if (!self.informer.hasSynced()) return error.CacheNotSynced;
    }

    pub fn cancel(self: *Service) void {
        if (self.task) |*running| running.cancel(self.informer.io);
        self.task = null;
    }

    /// Read after cancellation and join.
    pub fn serviceFailure(self: *Service) ?anyerror {
        return self.failure;
    }
};

test "relist rejects inconsistent pages and duplicate keys before publication" {
    const t = std.testing;
    const base = "/api/v1/nodes";
    var fake: @import("testing.zig").FakeClient = .{ .script = &.{
        .{ .path = base, .reply =
        \\{"metadata":{"resourceVersion":"a","continue":"p"},"items":[]}
        },
        .{ .path = base ++ "?continue=p", .reply =
        \\{"metadata":{"resourceVersion":"b"},"items":[]}
        },
        .{ .path = base, .reply =
        \\{"metadata":{"resourceVersion":"c"},"items":[{"metadata":{"name":"x","resourceVersion":"1"}},{"metadata":{"name":"x","resourceVersion":"2"}}]}
        },
        .{ .path = base, .reply =
        \\{"metadata":{},"items":[]}
        },
    } };
    var cache = SharedInformer.init(t.allocator, t.io, &.{});
    defer cache.deinit();
    const nodes = fake.rest(t.allocator).dynamic(api.Node.resource, null);

    try t.expectError(error.SnapshotChanged, cache.relist(nodes, .{}));
    try t.expectError(error.DuplicateObject, cache.relist(nodes, .{}));
    try t.expectError(error.MissingResourceVersion, cache.relist(nodes, .{}));
    try t.expect(!cache.hasSynced());
    try t.expectEqual(0, cache.count());
    try t.expectEqual(null, try cache.lastSyncResourceVersion(t.allocator));
    try fake.verify();
}

test "resync and deletion observe copied snapshots and tombstones" {
    const t = std.testing;
    var receiver = struct {
        updates: usize = 0,
        resyncs: usize = 0,
        tombstones: usize = 0,

        fn notify(ctx: *anyopaque, change: Change) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (change.kind == .modified and change.previous != null) self.updates += 1;
            if (change.kind == .resync) self.resyncs += 1;
            if (change.tombstone) self.tombstones += 1;
        }
    }{};
    var cache = SharedInformer.init(t.allocator, t.io, &.{.{ .context = &receiver, .notify = @TypeOf(receiver).notify }});
    defer cache.deinit();

    var stream = Io.Reader.fixed(
        \\{"type":"ADDED","object":{"metadata":{"name":"n","uid":"x","resourceVersion":"a"}}}
        \\{"type":"MODIFIED","object":{"metadata":{"name":"n","uid":"x","resourceVersion":"b"}}}
    );
    try watch.consume(t.allocator, &stream, 512, &cache);
    cache.resync();
    const copy = (try cache.getCopy(t.allocator, "n")).?;
    defer t.allocator.free(copy);

    var deletes = Io.Reader.fixed(
        \\{"type":"DELETED","object":{"metadata":{"name":"n","uid":"x","resourceVersion":"c"}}}
        \\{"type":"DELETED","object":{"metadata":{"name":"missing","uid":"y","resourceVersion":"d"}}}
    );
    try watch.consume(t.allocator, &deletes, 512, &cache);
    try t.expectEqual(null, try cache.getCopy(t.allocator, "n"));
    try t.expect(std.mem.find(u8, copy, "\"b\"") != null);
    try t.expectEqual(1, receiver.updates);
    try t.expectEqual(1, receiver.resyncs);
    try t.expectEqual(1, receiver.tombstones);
}
