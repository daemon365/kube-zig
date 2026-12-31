//! Atomic RFC 6902 JSON Patch evaluation with RFC 6901 JSON Pointers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;
const Path = []const Str;
const Op = enum { add, remove, replace, copy, move, @"test" };
const t = std.testing;
const depth_limit = 128;

/// Cumulative copy budgets count repeated copies even if they are later removed.
pub const Limits = struct {
    operations: usize = 10_000,
    copied_nodes: usize = 100_000,
    copied_bytes: usize = 16 * 1024 * 1024,
};

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn token(a: Allocator, raw: Str) !Str {
    if (std.mem.indexOfScalar(u8, raw, '~') == null) return raw;
    const bytes = try a.alloc(u8, raw.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '~') {
            bytes[n] = raw[i];
        } else {
            i += 1;
            if (i == raw.len) return error.InvalidPointer;
            bytes[n] = switch (raw[i]) {
                '0' => '~',
                '1' => '/',
                else => return error.InvalidPointer,
            };
        }
        n += 1;
    }
    return bytes[0..n];
}

fn pointer(a: Allocator, text: Str) !Path {
    if (text.len == 0) return &.{};
    if (text[0] != '/') return error.InvalidPointer;
    const count = std.mem.countScalar(u8, text, '/');
    if (count > depth_limit) return error.NestingLimit;
    const parts = try a.alloc(Str, count);
    var iter = std.mem.splitScalar(u8, text[1..], '/');
    for (parts) |*part| part.* = try token(a, iter.next().?);
    return parts;
}

fn arrayIndex(s: Str, len: usize, insert: bool) !usize {
    if (insert and eq(s, "-")) return len;
    if (s.len == 0 or (s.len > 1 and s[0] == '0')) return error.InvalidIndex;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidIndex;
    const i = std.fmt.parseInt(usize, s, 10) catch return error.IndexOutOfBounds;
    if (i > len or (i == len and !insert)) return error.IndexOutOfBounds;
    return i;
}

fn lookup(root: *Value, path: Path) !*Value {
    var current = root;
    for (path) |part| {
        current = switch (current.*) {
            .object => |obj| obj.getPtr(part) orelse return error.PathNotFound,
            .array => |arr| &arr.items[try arrayIndex(part, arr.items.len, false)],
            else => return error.PathNotFound,
        };
    }
    return current;
}

fn checkDepth(v: Value, level: usize) error{NestingLimit}!void {
    if (level > depth_limit) return error.NestingLimit;
    switch (v) {
        .array => |arr| for (arr.items) |item| try checkDepth(item, level + 1),
        .object => |obj| for (obj.values()) |item| try checkDepth(item, level + 1),
        else => {},
    }
}

fn add(a: Allocator, root: *Value, path: Path, v: Value) !void {
    try checkDepth(v, path.len);
    if (path.len == 0) {
        root.* = v;
        return;
    }

    const parent = try lookup(root, path[0 .. path.len - 1]);
    const last = path[path.len - 1];
    switch (parent.*) {
        .object => |*obj| try obj.put(a, last, v),
        .array => |*arr| try arr.insert(try arrayIndex(last, arr.items.len, true), v),
        else => return error.PathNotFound,
    }
}

fn remove(root: *Value, path: Path) !Value {
    if (path.len == 0) return error.RootRemoval;
    const parent = try lookup(root, path[0 .. path.len - 1]);
    const last = path[path.len - 1];
    return switch (parent.*) {
        .object => |*obj| (obj.fetchOrderedRemove(last) orelse return error.PathNotFound).value,
        .array => |*arr| arr.orderedRemove(try arrayIndex(last, arr.items.len, false)),
        else => error.PathNotFound,
    };
}

fn charge(limits: *Limits, n: usize) !void {
    if (n > limits.copied_bytes) return error.CopyLimit;
    limits.copied_bytes -= n;
}

// Strings and keys are immutable within the result arena. Each mutable
// collection needs its own storage even when copying into a descendant.
fn clone(a: Allocator, v: Value, limits: *Limits) (Allocator.Error || error{CopyLimit})!Value {
    if (limits.copied_nodes == 0) return error.CopyLimit;
    limits.copied_nodes -= 1;
    switch (v) {
        .array => |arr| {
            if (arr.items.len > limits.copied_nodes) return error.CopyLimit;
            var out = try std.json.Array.initCapacity(a, arr.items.len);
            for (arr.items) |item| out.appendAssumeCapacity(try clone(a, item, limits));
            return .{ .array = out };
        },
        .object => |obj| {
            var out: std.json.ObjectMap = .empty;
            for (obj.keys(), obj.values()) |key, item| {
                try charge(limits, key.len);
                try out.put(a, key, try clone(a, item, limits));
            }
            return .{ .object = out };
        },
        .string, .number_string => |bytes| try charge(limits, bytes.len),
        else => {},
    }
    return v;
}

// Compare a base-10 coefficient and exponent directly. Conversion to binary
// floating point would make distinct large resource values compare equal.
const Decimal = struct {
    negative: bool,
    digits: Str,
    scale: i129,

    fn parse(a: Allocator, raw: Str) !Decimal {
        const end = std.mem.findAny(u8, raw, "eE") orelse raw.len;
        const negative = raw[0] == '-';
        const digits = try a.alloc(u8, end);
        var n: usize = 0;
        var fractional: usize = 0;
        var point = false;
        for (raw[@intFromBool(negative)..end]) |c| {
            if (c == '.') {
                point = true;
                continue;
            }
            if (point) fractional += 1;
            if (n == 0 and c == '0') continue;
            digits[n] = c;
            n += 1;
        }
        if (n == 0) return .{ .negative = false, .digits = "", .scale = 0 };
        const exponent: i128 = if (end == raw.len) 0 else std.fmt.parseInt(i128, raw[end + 1 ..], 10) catch return error.ExponentRange;
        var scale = @as(i129, exponent) - @as(i129, fractional);
        while (digits[n - 1] == '0') {
            n -= 1;
            scale += 1;
        }
        return .{ .negative = negative, .digits = digits[0..n], .scale = scale };
    }
};

fn same(a: Allocator, x: Value, y: Value) (Allocator.Error || error{ExponentRange})!bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    switch (x) {
        .null => return true,
        .bool => return x.bool == y.bool,
        .string => return eq(x.string, y.string),
        .number_string => {
            if (eq(x.number_string, y.number_string)) return true;
            const lhs = try Decimal.parse(a, x.number_string);
            const rhs = try Decimal.parse(a, y.number_string);
            return lhs.negative == rhs.negative and lhs.scale == rhs.scale and eq(lhs.digits, rhs.digits);
        },
        .array => |arr| {
            if (arr.items.len != y.array.items.len) return false;
            for (arr.items, y.array.items) |left, right| if (!try same(a, left, right)) return false;
        },
        .object => |obj| {
            if (obj.count() != y.object.count()) return false;
            for (obj.keys(), obj.values()) |key, val| if (!try same(a, val, y.object.get(key) orelse return false)) return false;
        },
        .integer, .float => unreachable, // Both inputs are parsed with parse_numbers=false.
    }
    return true;
}

fn string(obj: std.json.ObjectMap, key: Str) !Str {
    const value = obj.get(key) orelse return error.InvalidOperation;
    return if (value == .string) value.string else error.InvalidOperation;
}

/// Parse and apply an entire patch to a private document. The caller owns the
/// returned arena and may discard both input buffers immediately. On failure no
/// partly patched document escapes. Concurrent calls require a safe allocator.
pub fn apply(allocator: Allocator, document: Str, operations: Str) !std.json.Parsed(Value) {
    return applyWithLimits(allocator, document, operations, .{});
}

/// Like apply with explicit operation and copy budgets. Paths and documents
/// are limited to 128 levels. Root removal leaves no JSON value and fails.
pub fn applyWithLimits(allocator: Allocator, document: Str, operations: Str, limits: Limits) !std.json.Parsed(Value) {
    const opts: std.json.ParseOptions = .{ .allocate = .alloc_always, .parse_numbers = false };
    var parsed = try std.json.parseFromSlice(Value, allocator, document, opts);
    errdefer parsed.deinit();
    const root = &parsed.value;
    const a = parsed.arena.allocator();
    const patch = try std.json.parseFromSliceLeaky(Value, a, operations, opts);
    if (patch != .array) return error.ExpectedPatchArray;
    if (patch.array.items.len > limits.operations) return error.OperationLimit;
    try checkDepth(root.*, 0);

    var remaining = limits;
    for (patch.array.items) |item| {
        if (item != .object) return error.InvalidOperation;
        const obj = item.object;
        const op = std.meta.stringToEnum(Op, try string(obj, "op")) orelse return error.UnknownOperation;
        const path_raw = try string(obj, "path");
        const path = try pointer(a, path_raw);
        switch (op) {
            .add => try add(a, root, path, obj.get("value") orelse return error.MissingValue),
            .remove => _ = try remove(root, path),
            .replace => {
                const value = obj.get("value") orelse return error.MissingValue;
                try checkDepth(value, path.len);
                (try lookup(root, path)).* = value;
            },
            .@"test" => {
                const value = obj.get("value") orelse return error.MissingValue;
                if (!try same(a, (try lookup(root, path)).*, value)) return error.TestFailed;
            },
            .move, .copy => {
                const from_raw = try string(obj, "from");
                const from = try pointer(a, from_raw);
                const src = try lookup(root, from);
                if (op == .copy) {
                    const value = try clone(a, src.*, &remaining);
                    try add(a, root, path, value);
                } else {
                    if (eq(from_raw, path_raw)) continue;
                    if (path_raw.len > from_raw.len and std.mem.startsWith(u8, path_raw, from_raw) and path_raw[from_raw.len] == '/') return error.MoveIntoDescendant;
                    const value = try remove(root, from);
                    try add(a, root, path, value);
                }
            },
        }
    }
    return parsed;
}

fn exercise(a: Allocator) !void {
    const result = try apply(a,
        \\{"a/b":{"~1":[1,2,3]},"":false,"delete":true}
    ,
        \\[
        \\  {"op":"test","path":"/","value":false},
        \\  {"op":"add","path":"/a~1b/~01/1","value":4},
        \\  {"op":"move","from":"/a~1b/~01/0","path":"/a~1b/~01/2"},
        \\  {"op":"copy","from":"/a~1b","path":"/snapshot"},
        \\  {"op":"replace","path":"/a~1b/~01/0","value":null},
        \\  {"op":"add","path":"/a~1b/~01/-","value":6},
        \\  {"op":"remove","path":"/delete"},
        \\  {"op":"test","path":"/snapshot","value":{"~1":[4.0,2e0,1,3]}}
        \\]
    );
    defer result.deinit();
    const bytes = try std.json.Stringify.valueAlloc(a, result.value, .{});
    defer a.free(bytes);
    try t.expectEqualStrings(
        \\{"a/b":{"~1":[null,2,1,3,6]},"":false,"snapshot":{"~1":[4,2,1,3]}}
    , bytes);
}

test "all six operations, escaped pointer tokens, post-removal indices and OOM unwind" {
    try t.checkAllAllocationFailures(t.allocator, exercise, .{});
}

test "comparison ignores key order, respects sequence order and normalizes decimals exactly" {
    const result = try apply(t.allocator,
        \\{"a":9007199254740993,"b":[-0.0,123e-1,1.2300e+002]}
    ,
        \\[{"op":"test","path":"","value":{"b":[0,12.30,123],"a":9007199254740993.0}}]
    );
    defer result.deinit();
    try t.expectError(error.TestFailed, apply(t.allocator, "9007199254740993",
        \\[{"op":"test","path":"","value":9007199254740992}]
    ));
    try t.expectError(error.TestFailed, apply(t.allocator, "[1,2]",
        \\[{"op":"test","path":"","value":[2,1]}]
    ));
}

test "failure after a successful write keeps caller memory unchanged" {
    var input = "{\"foo\":1}".*;
    try t.expectError(error.TestFailed, apply(t.allocator, &input,
        \\[{"op":"replace","path":"/foo","value":2},{"op":"test","path":"/foo","value":1}]
    ));
    try t.expectEqualStrings("{\"foo\":1}", &input);
    var patch = "[{ \"op\":\"add\",\"path\":\"/bar\",\"value\":\"safe\" }]".*;
    const result = try apply(t.allocator, &input, &patch);
    defer result.deinit();
    @memset(&input, 0);
    @memset(&patch, 0);
    try t.expectEqualStrings("safe", result.value.object.get("bar").?.string);
    try t.expectEqualStrings("1", result.value.object.get("foo").?.number_string);
}

test "root replacement, copying to descendant and same-path moves" {
    const result = try apply(t.allocator, "null",
        \\[
        \\ {"op":"add","path":"","value":{"k":1}},
        \\ {"op":"move","path":"","from":""},
        \\ {"op":"copy","path":"/copy","from":""},
        \\ {"op":"test","path":"/copy","value":{"k":1}},
        \\ {"op":"replace","path":"","value":"done"}
        \\]
    );
    defer result.deinit();
    try t.expectEqualStrings("done", result.value.string);
}

test "invalid patches and copy amplification are rejected" {
    const a = t.allocator;
    try t.expectError(error.ExpectedPatchArray, apply(a, "[]", "{}"));
    try t.expectError(error.DuplicateField, apply(a, "[]",
        \\[{"op":"test","op":"remove","path":""}]
    ));
    try t.expectError(error.InvalidIndex, apply(a, "[1]",
        \\[{"op":"remove","path":"/01"}]
    ));
    try t.expectError(error.IndexOutOfBounds, apply(a, "[1]",
        \\[{"op":"add","path":"/2","value":0}]
    ));
    try t.expectError(error.InvalidPointer, apply(a, "{}",
        \\[{"op":"add","path":"/a~2","value":false}]
    ));
    try t.expectError(error.PathNotFound, apply(a, "{}",
        \\[{"op":"replace","path":"/missing","value":null}]
    ));
    try t.expectError(error.MoveIntoDescendant, apply(a, "{\"k\":{}}",
        \\[{"op":"move","from":"/k","path":"/k/child"}]
    ));
    try t.expectError(error.CopyLimit, applyWithLimits(a, "[1,2]",
        \\[{"op":"copy","from":"","path":"/-"}]
    , .{ .copied_nodes = 2 }));
    try t.expectError(error.CopyLimit, applyWithLimits(a, "[\"abcd\"]",
        \\[{"op":"copy","from":"/0","path":"/-"}]
    , .{ .copied_bytes = 3 }));
    try t.expectError(error.OperationLimit, applyWithLimits(a, "[]", "[{}]", .{ .operations = 0 }));
}

test "malformed operations, pointers and array indices fail without partial output" {
    const cases = [_]struct { body: Str, err: anyerror }{
        .{ .body = "[null]", .err = error.InvalidOperation },
        .{ .body = "[{}]", .err = error.InvalidOperation },
        .{ .body = "[{\"op\":true}]", .err = error.InvalidOperation },
        .{ .body = "[{\"op\":\"merge\",\"path\":\"\"}]", .err = error.UnknownOperation },
        .{ .body = "[{\"op\":\"test\",\"path\":\"\"}]", .err = error.MissingValue },
        .{ .body = "[{\"op\":\"replace\",\"path\":\"\"}]", .err = error.MissingValue },
        .{ .body = "[{\"op\":\"copy\",\"path\":\"\"}]", .err = error.InvalidOperation },
        .{ .body = "[{\"op\":\"remove\",\"path\":\"\"}]", .err = error.RootRemoval },
        .{ .body = "[{\"op\":\"remove\",\"path\":\"0\"}]", .err = error.InvalidPointer },
        .{ .body = "[{\"op\":\"remove\",\"path\":\"/a~\"}]", .err = error.InvalidPointer },
        .{ .body = "[{\"op\":\"remove\",\"path\":\"/-\"}]", .err = error.InvalidIndex },
        .{ .body = "[{\"op\":\"remove\",\"path\":\"/+\"}]", .err = error.InvalidIndex },
        .{ .body = "[{\"op\":\"remove\",\"path\":\"/18446744073709551616\"}]", .err = error.IndexOutOfBounds },
        .{ .body = "[{\"op\":\"remove\",\"path\":\"/0/key\"}]", .err = error.PathNotFound },
        .{ .body = "[{\"op\":\"add\",\"path\":\"/0/key\",\"value\":true}]", .err = error.PathNotFound },
        .{ .body = "[{\"op\":\"test\",\"path\":\"/0/key\",\"value\":true}]", .err = error.PathNotFound },
    };
    for (cases) |case| try t.expectError(case.err, apply(t.allocator, "[null]", case.body));
}

test "numeric object keys, dash key and escaped slashes retain object semantics" {
    const output = try apply(t.allocator,
        \\{"01":"one","-":null,"a/b~c":{"flag":true}}
    ,
        \\[
        \\  {"op":"test","path":"/-","value":null},
        \\  {"op":"move","from":"/01","path":"/-"},
        \\  {"op":"test","path":"/-","value":"one"},
        \\  {"op":"copy","from":"/a~1b~0c/flag","path":"/active"},
        \\  {"op":"remove","path":"/a~1b~0c/flag"},
        \\  {"op":"test","path":"","value":{"active":true,"-":"one","a/b~c":{}}}
        \\]
    );
    defer output.deinit();
    try t.expect(output.value.object.get("01") == null);
    try t.expect(output.value.object.get("active").?.bool);
}

test "test distinguishes different JSON kinds and object membership" {
    const a = t.allocator;
    const compare = "[{\"op\":\"test\",\"path\":\"\",\"value\":{\"key\":1}}]";
    for ([_]Str{ "{}", "{\"other\":1}", "{\"key\":\"1\"}", "{\"key\":null}", "[]" }) |doc| {
        try t.expectError(error.TestFailed, apply(a, doc, compare));
    }
    try t.expectError(error.TestFailed, apply(a, "[1]", "[{\"op\":\"test\",\"path\":\"\",\"value\":[]}]"));
    try t.expectError(error.ExponentRange, apply(a, "1e99999999999999999999999999999999999999999",
        \\[{"op":"test","path":"","value":1}]
    ));
}

test "copy and nesting limits apply at the destination as well as at the source" {
    const a = t.allocator;
    const open: [depth_limit]u8 = @splat('[');
    const close: [depth_limit]u8 = @splat(']');
    const nested = &open ++ "0" ++ &close;
    const exact = try apply(a, nested, "[]");
    defer exact.deinit();
    try t.expectError(error.NestingLimit, apply(a, "[" ++ nested ++ "]", "[]"));
    try t.expectError(error.NestingLimit, apply(a, nested,
        \\[{"op":"copy","from":"","path":"/-"}]
    ));
    const deep_path: [depth_limit + 1]u8 = @splat('/');
    try t.expectError(error.NestingLimit, apply(a, "[]", "[{\"op\":\"remove\",\"path\":\"" ++ &deep_path ++ "\"}]"));
    try t.expectError(error.CopyLimit, applyWithLimits(a, "{\"x\":true}",
        \\[{"op":"copy","from":"/x","path":"/a"},{"op":"remove","path":"/a"},{"op":"copy","from":"/x","path":"/b"}]
    , .{ .copied_nodes = 1 }));
}
