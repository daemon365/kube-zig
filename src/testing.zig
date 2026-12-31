//! Isolated scripted transport. No networking, kubeconfig or ambient credentials.

const std = @import("std");
const transport = @import("transport.zig");
const client = @import("client.zig");
const Str = []const u8;

/// Each request consumes one matching exchange. A null expectation is a wildcard.
pub const Exchange = struct {
    method: std.http.Method = .GET,
    path: Str,
    content_type: ?Str = null,
    body: ?Str = null,
    status: u16 = 200,
    reply: Str,
};

/// Single-threaded. Borrows the script. Call verify() to enforce completeness.
pub const FakeClient = struct {
    script: []const Exchange,
    offset: usize = 0,

    pub fn rest(self: *FakeClient, a: std.mem.Allocator) client.RESTClient {
        return .init(a, self);
    }

    pub fn request(self: *FakeClient, a: std.mem.Allocator, method: std.http.Method, path: Str, body: ?Str, ct: Str) !transport.Response {
        if (self.offset == self.script.len) return error.UnexpectedRequest;
        const ex = self.script[self.offset];
        if (method != ex.method or !std.mem.eql(u8, path, ex.path)) return error.UnexpectedRequest;
        if (ex.content_type) |expected| if (!std.mem.eql(u8, expected, ct)) return error.UnexpectedContentType;
        if (ex.body) |expected| if (!std.mem.eql(u8, expected, body orelse return error.MissingBody)) return error.UnexpectedBody;
        const data = try a.dupe(u8, ex.reply);
        self.offset += 1;
        return .{ .allocator = a, .body = data, .status = ex.status };
    }

    pub fn verify(self: FakeClient) !void {
        if (self.offset != self.script.len) return error.MissingRequest;
    }
};
