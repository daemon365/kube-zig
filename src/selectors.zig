//! Parsed selectors own their input. Read-only matching allocates no memory.
//! Call deinit once all readers have stopped. Field keys are literal paths.

const std = @import("std");
const A = std.mem.Allocator;
const Str = []const u8;
const t = std.testing;

pub const Pair = struct { key: Str, value: Str };

pub const Operator = enum { exists, absent, equal, unequal, in, not_in, gt, lt };
pub const LabelSelector = Selector(false);
pub const FieldSelector = Selector(true);

pub const Requirement = struct {
    key: Str,
    op: Operator,
    values: []const Str = &.{},

    fn matches(self: Requirement, value: ?Str) bool {
        switch (self.op) {
            .exists => return value != null,
            .absent => return value == null,
            .gt, .lt => {
                const lhs = number(value orelse return false) orelse return false;
                const rhs = number(self.values[0]) orelse return false;
                return if (self.op == .gt) lhs > rhs else lhs < rhs;
            },
            .equal, .unequal, .in, .not_in => {
                const positive = self.op == .equal or self.op == .in;
                if (value) |v| for (self.values) |expected| {
                    if (std.mem.eql(u8, v, expected)) return positive;
                };
                return !positive;
            },
        }
    }
};

fn number(s: Str) ?i64 {
    if (std.mem.findNone(u8, s, "0123456789") != null) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

fn Selector(comptime fields: bool) type {
    return struct {
        const Self = @This();
        arena: std.heap.ArenaAllocator,
        source: Str,
        requirements: []const Requirement,

        /// Parse a conjunction of requirements. The empty selector matches all.
        pub fn parse(a: A, data: Str) !Self {
            var arena = std.heap.ArenaAllocator.init(a);
            errdefer arena.deinit();
            const tmp = arena.allocator();
            const source = try tmp.dupe(u8, data);
            var terms: std.ArrayList(Requirement) = .empty;
            if (fields) {
                var i: usize = 0;
                while (i < source.len) {
                    if (source[i] == ',') {
                        i += 1;
                        continue;
                    }

                    const start = i;
                    while (i < source.len and source[i] != ',') : (i += 1) {
                        if (source[i] == '\\') {
                            i += 1;
                            if (i == source.len) return error.InvalidEscape;
                        }
                    }
                    try terms.append(tmp, try fieldTerm(tmp, source[start..i]));
                }
            } else {
                var rest = trim(source);
                while (rest.len > 0) {
                    var in_set = false;
                    var end: usize = 0;
                    while (end < rest.len) : (end += 1) {
                        switch (rest[end]) {
                            '(' => if (in_set) return error.InvalidSelector else {
                                in_set = true;
                            },
                            ')' => if (!in_set) return error.InvalidSelector else {
                                in_set = false;
                            },
                            ',' => if (!in_set) break,
                            else => {},
                        }
                    }
                    if (in_set or end == 0) return error.InvalidSelector;
                    try terms.append(tmp, try labelTerm(tmp, trim(rest[0..end])));
                    if (end == rest.len) break;
                    rest = trim(rest[end + 1 ..]);
                    if (rest.len == 0) return error.InvalidSelector;
                }
            }
            return .{ .arena = arena, .source = source, .requirements = terms.items };
        }

        /// The first occurrence of a key is used. Missing field keys resolve
        /// to the empty string. Label existence is checked independently.
        pub fn matches(self: Self, items: []const Pair) bool {
            for (self.requirements) |term| {
                const value: ?Str = for (items) |item| {
                    if (std.mem.eql(u8, item.key, term.key)) break item.value;
                } else if (fields) "" else null;
                if (!term.matches(value)) return false;
            }
            return true;
        }

        /// Match any map whose get(key) yields ?[]const u8.
        pub fn matchesMap(self: Self, map: anytype) bool {
            for (self.requirements) |term| {
                const value: ?Str = map.get(term.key);
                if (!term.matches(if (fields) value orelse "" else value)) return false;
            }
            return true;
        }

        pub fn deinit(self: *Self) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

fn trim(s: Str) Str {
    return std.mem.trim(u8, s, " \r\n\t");
}

fn validName(s: Str, prefix: bool) bool {
    if (s.len == 0 or s.len > 63 or !std.ascii.isAlphanumeric(s[0]) or !std.ascii.isAlphanumeric(s[s.len - 1])) return false;
    for (s) |c| {
        if (c == '-' or std.ascii.isDigit(c) or std.ascii.isLower(c)) continue;
        if (!prefix and (std.ascii.isUpper(c) or c == '.' or c == '_')) continue;
        return false;
    }
    return true;
}

/// Validate an optional DNS prefix followed by a Kubernetes label name.
pub fn validLabelKey(key: Str) bool {
    const slash = std.mem.findScalar(u8, key, '/') orelse return validName(key, false);
    if (slash == 0 or slash > 253) return false;
    var parts = std.mem.splitScalar(u8, key[0..slash], '.');
    while (parts.next()) |part| if (!validName(part, true)) return false;
    return validName(key[slash + 1 ..], false);
}

fn labelTerm(a: A, text: Str) !Requirement {
    if (text.len == 0) return error.InvalidSelector;
    if (text[0] == '!') {
        const key = trim(text[1..]);
        if (!validLabelKey(key)) return error.InvalidLabelKey;
        return .{ .key = key, .op = .absent };
    }

    const i = std.mem.findAny(u8, text, "=!<> \r\n\t") orelse text.len;
    const key = text[0..i];
    if (!validLabelKey(key)) return error.InvalidLabelKey;
    const rest = trim(text[i..]);
    if (rest.len == 0) return .{ .key = key, .op = .exists };
    const op: Operator, const offset: usize = if (std.mem.startsWith(u8, rest, "notin"))
        .{ .not_in, 5 }
    else if (std.mem.startsWith(u8, rest, "in"))
        .{ .in, 2 }
    else if (std.mem.startsWith(u8, rest, "!="))
        .{ .unequal, 2 }
    else if (std.mem.startsWith(u8, rest, "=="))
        .{ .equal, 2 }
    else switch (rest[0]) {
        '=' => .{ .equal, 1 },
        '>' => .{ .gt, 1 },
        '<' => .{ .lt, 1 },
        else => return error.InvalidOperator,
    };

    const rhs = trim(rest[offset..]);
    var values: std.ArrayList(Str) = .empty;
    if (op == .in or op == .not_in) {
        if (rhs.len < 2 or rhs[0] != '(' or rhs[rhs.len - 1] != ')') return error.InvalidSelector;
        var parts = std.mem.splitScalar(u8, rhs[1 .. rhs.len - 1], ',');
        while (parts.next()) |part| try values.append(a, trim(part));
    } else {
        if ((op == .gt or op == .lt) and number(rhs) == null) return error.InvalidNumber;
        try values.append(a, rhs);
    }
    for (values.items) |v| if (v.len != 0 and !validName(v, false)) return error.InvalidLabelValue;
    return .{ .key = key, .op = op, .values = values.items };
}

fn fieldTerm(a: A, text: Str) !Requirement {
    const i = std.mem.findScalar(u8, text, '=') orelse return error.InvalidOperator;
    const negative = i > 0 and text[i - 1] == '!';
    const double = !negative and i + 1 < text.len and text[i + 1] == '=';
    const key = text[0 .. i - @as(usize, @intFromBool(negative))];
    if (key.len == 0 or std.mem.findAny(u8, key, "\\!, \t\r\n") != null) return error.InvalidField;
    const rhs = text[i + 1 + @as(usize, @intFromBool(double)) ..];
    const buf = try a.alloc(u8, rhs.len);
    var used: usize = 0;
    var escape = false;
    for (rhs) |c| {
        if (escape) {
            if (c != '\\' and c != '=' and c != ',') return error.InvalidEscape;
            escape = false;
        } else if (c == '\\') {
            escape = true;
            continue;
        } else if (c == '=') return error.InvalidEscape;
        buf[used] = c;
        used += 1;
    }
    if (escape) return error.InvalidEscape;
    const values = try a.alloc(Str, 1);
    values[0] = buf[0..used];
    return .{ .key = key, .op = if (negative) .unequal else .equal, .values = values };
}

fn checkLabels(a: A) !void {
    var sel = try LabelSelector.parse(a, " app.kubernetes.io/name in (db, web),!deleted,env notin (test),tier!=batch,enabled,count>2,count<5,empty== ");
    defer sel.deinit();
    const pairs = [_]Pair{
        .{ .key = "app.kubernetes.io/name", .value = "db" },
        .{ .key = "count", .value = "3" },
        .{ .key = "enabled", .value = "" },
        .{ .key = "empty", .value = "" },
    };
    try t.expect(sel.matches(&pairs));
    try t.expect(!sel.matches(pairs[0..3]));
    var map: std.StringHashMapUnmanaged(Str) = .empty;
    defer map.deinit(a);
    for (pairs) |p| try map.put(a, p.key, p.value);
    try t.expect(sel.matchesMap(map));
    try map.put(a, "deleted", "false");
    try t.expect(!sel.matchesMap(map));
}

test "label sets, absent keys, numeric comparisons, empty values and OOM" {
    try t.checkAllAllocationFailures(t.allocator, checkLabels, .{});
    for ([_]Str{ "Bad.X/a", "/foo", "x//a", "x=abc!", "x=1,", "x in a", "x in (", "x<1.2", "x > 1_2" }) |input| {
        if (LabelSelector.parse(t.allocator, input)) |parsed| {
            var s = parsed;
            s.deinit();
            return error.UnexpectedSelector;
        } else |_| {}
    }
}

fn checkFields(a: A) !void {
    var s = try FieldSelector.parse(a, "metadata.name=a\\,b\\=c\\\\d,status.phase!=Failed,missing=");
    defer s.deinit();
    try t.expect(s.matches(&.{.{ .key = "metadata.name", .value = "a,b=c\\d" }}));
    try t.expect(!s.matches(&.{ .{ .key = "metadata.name", .value = "a,b=c\\d" }, .{ .key = "status.phase", .value = "Failed" } }));
}

test "escaped field values, equality, malformed operators and OOM" {
    try t.checkAllAllocationFailures(t.allocator, checkFields, .{});
    try t.expectError(error.InvalidEscape, FieldSelector.parse(t.allocator, "x=a\\x"));
    try t.expectError(error.InvalidEscape, FieldSelector.parse(t.allocator, "x=a=b"));
    try t.expectError(error.InvalidEscape, FieldSelector.parse(t.allocator, "x=a\\"));
    try t.expectError(error.InvalidOperator, FieldSelector.parse(t.allocator, "key"));
    var empty = try LabelSelector.parse(t.allocator, "");
    defer empty.deinit();
    try t.expect(empty.matches(&.{}));
}

test "operator truth table distinguishes empty values, absent labels and invalid numbers" {
    const Case = struct { selector: Str, value: ?Str, expected: bool };
    const cases = [_]Case{
        .{ .selector = "x", .value = null, .expected = false },
        .{ .selector = "!x", .value = null, .expected = true },
        .{ .selector = "x=", .value = "", .expected = true },
        .{ .selector = "x=", .value = null, .expected = false },
        .{ .selector = "x in (,small)", .value = "", .expected = true },
        .{ .selector = "x in (large,small)", .value = "medium", .expected = false },
        .{ .selector = "x notin (a,b)", .value = "b", .expected = false },
        .{ .selector = "x!=a", .value = "b", .expected = true },
        .{ .selector = "x<3", .value = "3", .expected = false },
        .{ .selector = "x>1", .value = "02", .expected = true },
        .{ .selector = "x>1", .value = "2_0", .expected = false },
        .{ .selector = "x>1", .value = null, .expected = false },
    };
    for (cases) |case| {
        var parsed = try LabelSelector.parse(t.allocator, case.selector);
        defer parsed.deinit();
        const pairs: []const Pair = if (case.value) |v| &.{.{ .key = "x", .value = v }} else &.{};
        try t.expectEqual(case.expected, parsed.matches(pairs));
    }
}

test "label boundaries, malformed sets and field selector map lookups" {
    const key: [254]u8 = @splat('a');
    try t.expect(validLabelKey(key[0..63]));
    try t.expect(!validLabelKey(key[0..64]));
    try t.expect(validLabelKey("infra.example.com/My_Label.2"));
    try t.expect(!validLabelKey("infra..example/zone"));
    try t.expect(!validLabelKey(&key ++ "/zone"));
    for ([_]Str{ ",bad", "x in ((one))", "x in (one))", "a,,b", "x in one" }) |s| {
        try t.expectError(error.InvalidSelector, LabelSelector.parse(t.allocator, s));
    }
    try t.expectError(error.InvalidLabelKey, LabelSelector.parse(t.allocator, "!bad/"));
    try t.expectError(error.InvalidOperator, LabelSelector.parse(t.allocator, "x between (1,2)"));
    try t.expectError(error.InvalidField, FieldSelector.parse(t.allocator, "=value"));
    var s = try FieldSelector.parse(t.allocator, ",metadata.name==job,,spec.nodeName=,");
    defer s.deinit();
    var fields: std.StringHashMapUnmanaged(Str) = .empty;
    defer fields.deinit(t.allocator);
    try fields.put(t.allocator, "metadata.name", "job");
    try t.expect(s.matchesMap(fields));
    try fields.put(t.allocator, "spec.nodeName", "node-1");
    try t.expect(!s.matchesMap(fields));
}
