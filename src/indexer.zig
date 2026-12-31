//! Concurrent store with multi-valued secondary indexes. Updates replace one
//! object's memberships atomically. Returned data never borrows the store.

const std = @import("std");
const m = @import("machinery.zig");
const cache = @import("cache.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;
const t = std.testing;

/// The callback may allocate its output in scratch or borrow from obj.
/// Callback results live only until upsert returns. Duplicate values coalesce.
pub const IndexFunc = *const fn (scratch: A, obj: m.Value) anyerror![]const Str;

pub const Index = struct {
    name: Str,
    extract: IndexFunc,
};

/// Independent copies. Ordering is unspecified. Call deinit when finished.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    items: []const cache.Object,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const Membership = struct {
    key: Str,
    record: *Record,
    prev: ?*Membership = null,
    next: ?*Membership = null,
};

const Record = struct {
    arena: std.heap.ArenaAllocator,
    obj: cache.Object,
    terms: []Membership,

    fn create(a: A, indexes: []const Index, data: Str) !*Record {
        const r = try a.create(Record);
        errdefer a.destroy(r);
        r.arena = std.heap.ArenaAllocator.init(a);
        errdefer r.arena.deinit();
        const owned = r.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const v = try std.json.parseFromSliceLeaky(m.Value, tmp, data, .{ .parse_numbers = false });
        const meta = m.field(v, "metadata") orelse return error.MissingMetadata;
        const name = m.string(meta, "name") orelse return error.MissingName;
        const ns: Str = m.string(meta, "namespace") orelse "";
        if (name.len == 0 or std.mem.findAny(u8, name, "/\x00") != null or std.mem.findAny(u8, ns, "/\x00") != null) return error.InvalidKey;
        r.obj = .{
            .key = if (ns.len == 0) try owned.dupe(u8, name) else try std.fmt.allocPrint(owned, "{s}/{s}", .{ ns, name }),
            .uid = try owned.dupe(u8, m.string(meta, "uid") orelse ""),
            .rv = try owned.dupe(u8, m.string(meta, "resourceVersion") orelse ""),
            .json = try owned.dupe(u8, data),
        };
        var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
        try keys.put(tmp, try composite(tmp, "namespace", ns), {});
        for (indexes) |index| {
            const values = try index.extract(tmp, v);
            for (values) |value| try keys.put(tmp, try composite(tmp, index.name, value), {});
        }
        r.terms = try owned.alloc(Membership, keys.count());
        for (r.terms, keys.keys()) |*term, key| term.* = .{ .key = try owned.dupe(u8, key), .record = r };
        return r;
    }

    fn destroy(r: *Record, a: A) void {
        r.arena.deinit();
        a.destroy(r);
    }
};

fn composite(a: A, name: Str, value: Str) ![]u8 {
    return std.mem.concat(a, u8, &.{ name, "\x00", value });
}

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

/// Thread-safe when the allocator and custom extractors are thread-safe.
/// Use one store per cluster and GVR. Cluster-scoped objects use namespace "".
pub const Indexer = struct {
    allocator: A,
    io: Io,
    indexes: []const Index,
    objects: std.StringHashMapUnmanaged(*Record) = .empty,
    buckets: std.StringHashMapUnmanaged(*Membership) = .empty,
    lock: Io.RwLock = .init,
    json_bytes: usize = 0,

    /// Index definitions and names are borrowed until deinit.
    pub fn init(a: A, io: Io, indexes: []const Index) !Indexer {
        for (indexes, 0..) |index, i| {
            if (eq(index.name, "namespace") or index.name.len == 0 or std.mem.findScalar(u8, index.name, 0) != null) return error.InvalidIndexName;
            for (indexes[0..i]) |other| if (eq(index.name, other.name)) return error.DuplicateIndex;
        }
        return .{ .allocator = a, .io = io, .indexes = indexes };
    }

    /// Requires exclusive access after all readers and writers have stopped.
    pub fn deinit(self: *Indexer) void {
        self.buckets.deinit(self.allocator);
        var it = self.objects.valueIterator();
        while (it.next()) |p| p.*.destroy(self.allocator);
        self.objects.deinit(self.allocator);
        self.* = undefined;
    }

    /// Build all keys off-lock. Reserve both maps before replacing any records.
    pub fn upsert(self: *Indexer, data: Str) !void {
        const a = self.allocator;
        const fresh = try Record.create(a, self.indexes, data);
        errdefer fresh.destroy(a);
        try self.lock.lock(self.io);
        defer self.lock.unlock(self.io);
        try self.objects.ensureUnusedCapacity(a, 1);
        try self.buckets.ensureUnusedCapacity(a, @intCast(fresh.terms.len));
        if (self.objects.get(fresh.obj.key)) |old| self.unlink(old);
        self.objects.putAssumeCapacityNoClobber(fresh.obj.key, fresh);
        for (fresh.terms) |*term| {
            if (self.buckets.fetchRemove(term.key)) |head| {
                term.next = head.value;
                head.value.prev = term;
            }
            self.buckets.putAssumeCapacityNoClobber(term.key, term);
        }
        self.json_bytes += data.len;
    }

    fn unlink(self: *Indexer, old: *Record) void {
        _ = self.objects.remove(old.obj.key);
        for (old.terms) |*term| {
            if (term.prev) |prev| {
                prev.next = term.next;
            } else {
                // The map borrows the head's key. Replace that key before freeing it.
                _ = self.buckets.remove(term.key);
                if (term.next) |next| self.buckets.putAssumeCapacityNoClobber(next.key, next);
            }
            if (term.next) |next| next.prev = term.prev;
        }
        self.json_bytes -= old.obj.json.len;
        old.destroy(self.allocator);
    }

    /// A non-null UID protects replacements against delayed deletion events.
    pub fn remove(self: *Indexer, key: Str, uid: ?Str) !bool {
        try self.lock.lock(self.io);
        defer self.lock.unlock(self.io);
        const old = self.objects.get(key) orelse return false;
        if (uid) |id| if (!eq(id, old.obj.uid)) return false;
        self.unlink(old);
        return true;
    }

    /// Apply a borrowed informer notification. Propagate errors to the caller
    /// so it can rebuild or retry rather than silently losing a membership.
    pub fn apply(self: *Indexer, change: cache.Change) !void {
        if (change.kind == .deleted) {
            _ = try self.remove(change.current.key, change.current.uid);
        } else try self.upsert(change.current.json);
    }

    /// Caller frees the returned JSON bytes with a.
    pub fn getCopy(self: *Indexer, a: A, key: Str) !?[]u8 {
        try self.lock.lockShared(self.io);
        defer self.lock.unlockShared(self.io);
        const record = self.objects.get(key) orelse return null;
        return try a.dupe(u8, record.obj.json);
    }

    pub fn byIndex(self: *Indexer, a: A, name: Str, value: Str) !Snapshot {
        if (!eq(name, "namespace")) {
            for (self.indexes) |idx| {
                if (eq(name, idx.name)) break;
            } else return error.UnknownIndex;
        }
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const tmp = arena.allocator();
        const key = try composite(tmp, name, value);
        var items: std.ArrayList(cache.Object) = .empty;
        try self.lock.lockShared(self.io);
        defer self.lock.unlockShared(self.io);
        var head = self.buckets.get(key);
        while (head) |term| : (head = term.next) {
            try self.io.checkCancel();
            const obj = term.record.obj;
            try items.append(tmp, .{
                .key = try tmp.dupe(u8, obj.key),
                .uid = try tmp.dupe(u8, obj.uid),
                .rv = try tmp.dupe(u8, obj.rv),
                .json = try tmp.dupe(u8, obj.json),
            });
        }
        return .{ .arena = arena, .items = items.items };
    }

    pub const Stats = struct { objects: usize, buckets: usize, json_bytes: usize };

    /// Payload bytes exclude index storage, keys, hash tables and allocator costs.
    pub fn stats(self: *Indexer) !Stats {
        try self.lock.lockShared(self.io);
        defer self.lock.unlockShared(self.io);
        return .{ .objects = self.objects.count(), .buckets = self.buckets.count(), .json_bytes = self.json_bytes };
    }
};

const first =
    \\{"metadata":{"name":"a","namespace":"ns","uid":"old"},"zone":"east"}
;
const second =
    \\{"metadata":{"name":"b","namespace":"ns","uid":"b"},"zone":"east"}
;
const updated =
    \\{"metadata":{"name":"a","namespace":"ns","uid":"new"},"zone":"west"}
;

fn byZone(a: A, obj: m.Value) ![]const Str {
    const zone = m.string(obj, "zone") orelse return error.MissingZone;
    const values = try a.alloc(Str, 3);
    values[0] = zone;
    values[1] = zone;
    values[2] = "all";
    return values;
}

const zone_indexes = [_]Index{.{ .name = "zone", .extract = byZone }};

fn checkUpdate(a: A) !void {
    var index = try Indexer.init(a, t.io, &zone_indexes);
    defer index.deinit();
    try index.upsert(first);
    try index.upsert(second);
    var east = try index.byIndex(a, "zone", "east");
    defer east.deinit();
    try t.expectEqual(2, east.items.len);
    try t.expectEqual(3, (try index.stats()).buckets);
    index.upsert(updated) catch |err| {
        const previous = (try index.getCopy(t.allocator, "ns/a")).?;
        defer t.allocator.free(previous);
        try t.expectEqualStrings(first, previous);
        return err;
    };
    try t.expect(!try index.remove("ns/a", "old"));
    var remaining = try index.byIndex(a, "zone", "east");
    defer remaining.deinit();
    try t.expectEqual(1, remaining.items.len);
    try t.expectEqualStrings("ns/b", remaining.items[0].key);
    try t.expect(try index.remove("ns/a", "new"));
    try index.apply(.{ .kind = .deleted, .current = .{ .key = "ns/b", .uid = "b", .rv = "", .json = second } });
    try t.expectEqual(0, (try index.stats()).buckets);
    try t.expectEqual(0, (try index.stats()).json_bytes);
    try t.expectEqualStrings("old", east.items[1].uid);
}

test "multivalue index, duplicate keys, replacement, delayed deletes, snapshot lifetime and OOM" {
    try t.checkAllAllocationFailures(t.allocator, checkUpdate, .{});
}

fn updateLoop(store: *Indexer) !void {
    for (0..100) |i| try store.upsert(if (i % 2 == 0) first else updated);
}

test "concurrent namespace snapshots, invalid index and extractor failure" {
    var store = try Indexer.init(t.allocator, t.io, &zone_indexes);
    defer store.deinit();
    try store.upsert(first);
    var writer = try t.io.concurrent(updateLoop, .{&store});
    defer _ = writer.cancel(t.io) catch {};
    for (0..100) |_| {
        var ns = try store.byIndex(t.allocator, "namespace", "ns");
        defer ns.deinit();
        try t.expectEqual(1, ns.items.len);
        const obj = ns.items[0];
        try t.expectEqualStrings(if (eq(obj.uid, "old")) first else updated, obj.json);
    }
    try writer.await(t.io);
    try t.expectError(error.UnknownIndex, store.byIndex(t.allocator, "bad", "x"));
    try t.expectError(error.MissingZone, store.upsert(
        \\{"metadata":{"name":"a","namespace":"ns"}}
    ));
    const current = (try store.getCopy(t.allocator, "ns/a")).?;
    defer t.allocator.free(current);
    try t.expectEqualStrings(updated, current);
}
