//! A bounded newline-delimited JSON decoder, one document per callback.

const std = @import("std");
const m = @import("machinery.zig");
const A = std.mem.Allocator;

pub const Kind = enum { ADDED, MODIFIED, DELETED, BOOKMARK, ERROR };

pub const Event = struct {
    type: Kind,
    object: std.json.Value,

    pub fn resourceVersion(self: Event) ![]const u8 {
        const meta = m.field(self.object, "metadata") orelse return error.MissingMetadata;
        const rv = m.string(meta, "resourceVersion") orelse return error.MissingResourceVersion;
        if (rv.len == 0) return error.MissingResourceVersion;
        return rv;
    }

    pub fn expired(self: Event) bool {
        if (self.type != .ERROR) return false;
        if (m.field(self.object, "code")) |v| switch (v) {
            .integer => |i| if (i == 410) return true,
            .number_string => |s| if (std.mem.eql(u8, s, "410")) return true,
            else => {},
        };

        const reason = m.string(self.object, "reason") orelse "";
        if (std.mem.eql(u8, reason, "Gone") or std.mem.eql(u8, reason, "Expired")) return true;
        const details = m.field(self.object, "details") orelse return false;
        const causes = m.field(details, "causes") orelse return false;
        if (causes == .array) for (causes.array.items) |cause| {
            if (std.mem.eql(u8, m.string(cause, "reason") orelse "", "ResourceVersionTooLarge")) return true;
        };
        return false;
    }
};

/// Deserializes an event stream without retaining frames. The handler's
/// onEvent method may stop the stream by returning an error.
pub fn consume(a: A, r: *std.Io.Reader, max_frame: usize, handler: anytype) !void {
    while (true) {
        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        _ = r.streamDelimiterLimit(&out.writer, '\n', .limited(max_frame +| 1)) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };

        const eof = r.bufferedLen() == 0;
        if (!eof) r.toss(1);
        const line = std.mem.trim(u8, out.written(), " \r\t");
        if (line.len > 0) {
            const parsed = try std.json.parseFromSlice(Event, a, line, .{ .ignore_unknown_fields = true, .parse_numbers = false });
            defer parsed.deinit();
            try handler.onEvent(parsed.value);
        }
        if (eof) return;
    }
}

test "consume handles CRLF, EOF, bookmarks, expiration and bounded frames" {
    var handler = struct {
        count: usize = 0,

        pub fn onEvent(self: *@This(), e: Event) !void {
            if (self.count == 0) try std.testing.expectEqualStrings("x/2", try e.resourceVersion()) else try std.testing.expect(e.expired());
            self.count += 1;
        }
    }{};
    const frame =
        \\{"type":"BOOKMARK","object":{"metadata":{"resourceVersion":"x/2"}}}
    ;
    var reader = std.Io.Reader.fixed(frame ++ "\r\n\n" ++
        \\{"type":"ERROR","object":{"code":410}}
    );
    try consume(std.testing.allocator, &reader, frame.len + 1, &handler);
    try std.testing.expectEqual(2, handler.count);
    var more = std.Io.Reader.fixed(frame);
    try std.testing.expectError(error.StreamTooLong, consume(std.testing.allocator, &more, 3, &handler));
}
