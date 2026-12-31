//! Reads the flat, line-oriented proto2 dialect emitted by go-to-protobuf.
//! Identifiers and declarations are preserved verbatim, including map types.

const std = @import("std");
const Str = []const u8;
const Field = struct { name: Str, number: u29, declaration: Str };
const Fields = std.ArrayList(Field);
pub const Messages = std.array_hash_map.String(Fields);

fn parse(arena: std.mem.Allocator, result: *Messages, bytes: Str) !void {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var package: ?Str = null;
    var fields: ?*Fields = null;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
        if (fields) |current| {
            if (std.mem.eql(u8, line, "}")) {
                fields = null;
                continue;
            }

            const split = std.mem.indexOf(u8, line, " = ") orelse return error.BadProtoField;
            const left = line[0..split];
            const sep = std.mem.lastIndexOfScalar(u8, left, ' ') orelse return error.BadProtoField;
            if (line[line.len - 1] != ';') return error.BadProtoField;
            const number = try std.fmt.parseInt(u29, line[split + 3 .. line.len - 1], 10);
            if (number == 0 or (number >= 19000 and number <= 19999)) return error.BadProtoField;
            const name = left[sep + 1 ..];
            for (current.items) |field| {
                if (field.number == number or std.mem.eql(u8, field.name, name)) return error.DuplicateProtoField;
            }
            try current.append(arena, .{ .name = name, .number = number, .declaration = left[0..sep] });
        } else if (std.mem.startsWith(u8, line, "package k8s.io.") and line[line.len - 1] == ';') {
            const normalized = try arena.dupe(u8, line["package k8s.io.".len .. line.len - 1]);
            std.mem.replaceScalar(u8, normalized, '_', '-');
            package = normalized;
        } else if (std.mem.startsWith(u8, line, "message ") and std.mem.endsWith(u8, line, " {")) {
            const key = try std.fmt.allocPrint(arena, "io.k8s.{s}.{s}", .{ package orelse return error.BadProtoPackage, line["message ".len .. line.len - 2] });
            const e = try result.getOrPut(arena, key);
            if (e.found_existing) return error.DuplicateProtoMessage;
            e.value_ptr.* = .empty;
            fields = e.value_ptr;
        }
    }
    if (fields != null or package == null) return error.IncompleteProto;
}

pub fn load(arena: std.mem.Allocator, io: std.Io, path: Str) !Messages {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walk = try dir.walk(arena);
    defer walk.deinit();
    var result: Messages = .empty;
    while (try walk.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "generated.proto")) continue;
        const bytes = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(16 * 1024 * 1024));
        try parse(arena, &result, bytes);
    }
    if (result.count() == 0) return error.NoProtoFiles;
    return result;
}

test "proto2 parser preserves map declarations and rejects duplicate field numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var messages: Messages = .empty;
    try parse(arena.allocator(), &messages,
        \\package k8s.io.kube_aggregator.test;
        \\message Example {
        \\  map<string, string> labels = 4;
        \\}
    );
    const f = messages.get("io.k8s.kube-aggregator.test.Example").?.items[0];
    try std.testing.expectEqualStrings("map<string, string>", f.declaration);
    try std.testing.expectEqual(4, f.number);
    try std.testing.expectError(error.DuplicateProtoField, parse(arena.allocator(), &messages,
        \\package k8s.io.api.core.v1;
        \\message Broken {
        \\  optional int64 generation = 1;
        \\  optional string value = 1;
        \\}
    ));
}
