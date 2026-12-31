//! Resource identities borrow strings. JSON documents own their storage.

const std = @import("std");
const api = @import("api.zig");
const t = std.testing;
const Str = []const u8;
const A = std.mem.Allocator;
pub const UID = Str;
pub const ResourceVersion = Str;
pub const Namespace = Str;
pub const Generation = i64;

pub const GroupKind = struct { group: Str = "", kind: Str };

pub const GroupResource = struct { group: Str = "", resource: Str };

pub const GroupVersionKind = struct { group: Str = "", version: Str, kind: Str };

pub const GroupVersionResource = struct { group: Str = "", version: Str, resource: Str };

pub const TypeMeta = struct { apiVersion: Str, kind: Str };
pub const ObjectMeta = api.meta.v1.ObjectMeta;
pub const Condition = api.meta.v1.Condition;
pub const ListMeta = api.meta.v1.ListMeta;
pub const OwnerReference = api.meta.v1.OwnerReference;
pub const ManagedFieldsEntry = api.meta.v1.ManagedFieldsEntry;
pub const ObjectReference = api.core.v1.ObjectReference;
pub const Status = api.meta.v1.Status;
pub const APIResource = api.meta.v1.APIResource;

pub const PartialObjectMetadata = struct { apiVersion: ?Str = null, kind: ?Str = null, metadata: ObjectMeta };

pub const GroupVersion = struct {
    group: Str = "",
    version: Str,

    /// Split core v1 or group/version, borrowing both substrings.
    pub fn parse(value: Str) !GroupVersion {
        var parts = std.mem.splitScalar(u8, value, '/');
        const first = parts.next().?;
        if (first.len == 0) return error.InvalidGroupVersion;
        const second = parts.next() orelse return .{ .version = first };
        if (second.len == 0 or parts.next() != null) return error.InvalidGroupVersion;
        return .{ .group = first, .version = second };
    }

    pub fn withKind(self: GroupVersion, kind: Str) GroupVersionKind {
        return .{ .group = self.group, .version = self.version, .kind = kind };
    }

    pub fn withResource(self: GroupVersion, resource: Str) GroupVersionResource {
        return .{ .group = self.group, .version = self.version, .resource = resource };
    }
};

/// Static REST mapper. For unknown or disabled resources consult server discovery.
pub const Mapper = struct {
    resources: []const api.Resource = &api.resources,

    pub fn byKind(self: Mapper, key: GroupVersionKind) !api.Resource {
        for (self.resources) |r| if (eq(key.group, r.group) and eq(key.version, r.version) and eq(key.kind, r.kind)) return r;
        return error.NoMatch;
    }

    pub fn byResource(self: Mapper, key: GroupVersionResource) !api.Resource {
        for (self.resources) |r| if (eq(key.group, r.group) and eq(key.version, r.version) and eq(key.resource, r.plural)) return r;
        return error.NoMatch;
    }
};

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub const Value = std.json.Value;
pub const Unstructured = std.json.Parsed(Value);

pub const UnstructuredList = struct { apiVersion: ?Str = null, kind: ?Str = null, metadata: ?ListMeta = null, items: []const Value };

/// Dynamic JSON retains unknown fields and the spelling of numbers. Call deinit().
pub fn decode(a: A, bytes: Str) !Unstructured {
    return std.json.parseFromSlice(Value, a, bytes, .{ .allocate = .alloc_always, .parse_numbers = false });
}

/// Missing keys return null. JSON null is returned as the Value tag .null.
pub fn field(v: Value, name: Str) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

pub fn string(v: Value, name: Str) ?Str {
    const val = field(v, name) orelse return null;
    return if (val == .string) val.string else null;
}

/// RFC 7396. Both inputs can be freed immediately on return. Call deinit on the result.
pub fn mergePatch(a: A, doc: Str, patch: Str) !Unstructured {
    var out = try decode(a, doc);
    errdefer out.deinit();
    const arena = out.arena.allocator();
    const change = try std.json.parseFromSliceLeaky(Value, arena, patch, .{ .allocate = .alloc_always, .parse_numbers = false });
    try merge(arena, &out.value, change, 0);
    return out;
}

fn merge(a: A, target: *Value, patch: Value, depth: usize) !void {
    if (depth > 128) return error.NestingLimit;
    if (patch != .object) {
        target.* = patch;
        return;
    }
    if (target.* != .object) target.* = .{ .object = .empty };
    var it = patch.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (entry.value_ptr.* == .null) {
            _ = target.object.orderedRemove(key);
            continue;
        }

        const slot = try target.object.getOrPut(a, key);
        if (!slot.found_existing) slot.value_ptr.* = .null;
        try merge(a, slot.value_ptr, entry.value_ptr.*, depth + 1);
    }
}

test "GV parsing and bidirectional static mapping" {
    const m: Mapper = .{};
    try t.expectEqualStrings("pods", (try m.byKind((try GroupVersion.parse("v1")).withKind("Pod"))).plural);
    try t.expectEqualStrings("Deployment", (try m.byResource((try GroupVersion.parse("apps/v1")).withResource("deployments"))).kind);
    try t.expectError(error.NoMatch, m.byKind(.{ .kind = "Unknown", .version = "v1" }));
    for ([_]Str{ "", "/v1", "apps/", "apps/v1/x" }) |v| try t.expectError(error.InvalidGroupVersion, GroupVersion.parse(v));
}

test "missing, null, zero and empty array remain distinct" {
    const d = try decode(t.allocator,
        \\{"a":null,"b":0,"c":[]}
    );
    defer d.deinit();
    try t.expect(field(d.value, "unknown") == null);
    try t.expect(field(d.value, "a").? == .null);
    try t.expectEqualStrings("0", field(d.value, "b").?.number_string);
    try t.expectEqual(0, field(d.value, "c").?.array.items.len);
}

fn checkMerge(a: A) !void {
    const result = try mergePatch(a,
        \\{"meta":{"label":"a","other":false},"arr":[1]}
    ,
        \\{"meta":{"label":null,"n":0},"arr":[]}
    );
    defer result.deinit();
    const data = try std.json.Stringify.valueAlloc(a, result.value, .{});
    defer a.free(data);
    try t.expectEqualStrings(
        \\{"meta":{"other":false,"n":0},"arr":[]}
    , data);
}

test "merge patch owns all allocations and unwinds OOM" {
    try t.checkAllAllocationFailures(t.allocator, checkMerge, .{});
}
