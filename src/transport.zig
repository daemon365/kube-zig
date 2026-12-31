//! Origin-bound HTTP/1.1 transport, TLS verification and bearer authentication.
//! A client owns its connection pool. Its address must be stable after first use.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;

pub const Config = @import("config.zig").Config;

/// Owns the received data. Even 4xx and 5xx responses are returned to the caller.
/// Do not log response bodies or headers without application-level redaction.
pub const Response = struct {
    allocator: Allocator,
    status: u16,
    body: Bytes = &.{},
    content_type: ?Bytes = null,
    retry_after: ?Bytes = null,
    retry_after_seconds: ?u32 = null,
    warnings: []const Bytes = &.{},

    pub fn deinit(self: *Response) void {
        const a = self.allocator;
        a.free(self.body);
        if (self.content_type) |s| a.free(s);
        if (self.retry_after) |s| a.free(s);
        for (self.warnings) |s| a.free(s);
        a.free(self.warnings);
        self.* = undefined;
    }

    fn fromHead(a: Allocator, head: http.Client.Response.Head) !Response {
        var r: Response = .{ .allocator = a, .status = @backingInt(head.status) };
        errdefer r.deinit();
        if (head.content_type) |ct| r.content_type = try a.dupe(u8, ct);
        var warnings: std.ArrayList(Bytes) = .empty;
        errdefer {
            for (warnings.items) |value| a.free(value);
            warnings.deinit(a);
        }
        var it = head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "warning")) {
                try warnings.ensureUnusedCapacity(a, 1);
                warnings.appendAssumeCapacity(try a.dupe(u8, header.value));
            } else if (std.ascii.eqlIgnoreCase(header.name, "retry-after") and r.retry_after == null) {
                r.retry_after = try a.dupe(u8, header.value);
                if (std.mem.findNone(u8, header.value, "0123456789") == null)
                    r.retry_after_seconds = std.fmt.parseInt(u32, header.value, 10) catch null;
            }
        }
        r.warnings = try warnings.toOwnedSlice(a);
        return r;
    }
};

/// Borrowed until stream returns. Runs on the request task, outside client locks.
/// Returning early closes a partially consumed connection. Bound records in consume.
pub const StreamSink = struct {
    context: *anyopaque,
    consume: *const fn (*anyopaque, *Io.Reader) anyerror!void,
};

fn validHeader(s: Bytes) bool {
    if (s.len == 0) return false;
    for (s) |b| if (b < 32 or b == 127) return false;
    return true;
}

fn validTarget(s: Bytes) bool {
    if (!validHeader(s)) return false;
    return std.mem.findAny(u8, s, " #\\") == null;
}

fn validate(config: Config) !void {
    if (!validTarget(config.server)) return error.InvalidServer;
    const uri = std.Uri.parse(config.server) catch return error.InvalidServer;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or uri.port == 0) return error.InvalidServer;
    var buf: [Io.net.HostName.max_len]u8 = undefined;
    const host = Io.net.HostName.fromUri(uri, &buf) catch return error.InvalidServer;
    if (std.mem.eql(u8, uri.scheme, "http")) {
        if (!std.mem.eql(u8, host.bytes, "127.0.0.1") or config.ca_pem != null) return error.InsecureTransport;
    } else if (!std.mem.eql(u8, uri.scheme, "https")) return error.UnsupportedScheme;
    if (!validHeader(config.accept) or !validHeader(config.user_agent)) return error.InvalidHeader;
    if (config.impersonate_user) |user| {
        if (!validHeader(user)) return error.InvalidHeader;
    } else if (config.impersonate_groups.len != 0) return error.MissingImpersonationUser;
    for (config.impersonate_groups) |group| if (!validHeader(group)) return error.InvalidHeader;
    if (config.token) |token| try validateToken(token);
    if (config.qps != 0 and config.burst == 0) return error.InvalidBurst;
}

fn validateToken(token: Bytes) !void {
    if (token.len == 0) return error.InvalidToken;
    for (token) |b| if (b <= 32 or b >= 127) return error.InvalidToken;
}

fn loadCA(client: *http.Client, pem: Bytes) !void {
    const before = "-----BEGIN CERTIFICATE-----";
    const after = "-----END CERTIFICATE-----";
    if (pem.len > 4 << 20) return error.InvalidCA;
    const now = Io.Clock.real.now(client.io);
    const decoder = std.base64.standard.decoderWithIgnore(" \r\n\t");
    const bundle = &client.ca_bundle;
    var pos: usize = 0;
    while (std.mem.findPos(u8, pem, pos, before)) |i| {
        const start = i + before.len;
        const end = std.mem.findPos(u8, pem, start, after) orelse return error.InvalidCA;
        const offset: u32 = @intCast(bundle.bytes.items.len);
        try bundle.bytes.ensureUnusedCapacity(client.allocator, end - start);
        const size = decoder.decode(bundle.bytes.unusedCapacitySlice(), pem[start..end]) catch return error.InvalidCA;
        if (size == 0) return error.InvalidCA;
        bundle.bytes.items.len += size;
        try bundle.parseCert(client.allocator, offset, now.toSeconds());
        pos = end + after.len;
    }
    if (bundle.map.count() == 0) return error.InvalidCA;
    client.now = now;
}

/// Thread-safe fixed-point token bucket. One token is 10^9 units.
pub const Bucket = struct {
    qps: u32,
    capacity: u64,
    credit: u64,
    last_ns: i96,
    mutex: Io.Mutex = .init,

    pub fn init(qps: u32, burst: u32, now_ns: i96) !Bucket {
        if (qps != 0 and burst == 0) return error.InvalidBurst;
        const capacity = @as(u64, burst) * std.time.ns_per_s;
        return .{ .qps = qps, .capacity = capacity, .credit = capacity, .last_ns = now_ns };
    }

    /// Caller must serialize this operation. Returns zero on acquisition or the
    /// number of nanoseconds to wait before retrying. Does not reserve future tokens.
    pub fn tryTake(self: *Bucket, now_ns: i96) u64 {
        if (self.qps == 0) return 0;
        const elapsed: u64 = @intCast(std.math.clamp(now_ns -| self.last_ns, 0, std.math.maxInt(u64)));
        self.last_ns = @max(now_ns, self.last_ns);
        self.credit = @min(self.capacity, self.credit +| (elapsed *| self.qps));
        if (self.credit < std.time.ns_per_s) {
            return std.math.divCeil(u64, std.time.ns_per_s - self.credit, self.qps) catch unreachable;
        }
        self.credit -= std.time.ns_per_s;
        return 0;
    }

    /// Concurrent and cancelable. Contending tasks recheck capacity after sleep.
    pub fn acquire(self: *Bucket, io: Io) !void {
        if (self.qps == 0) return;
        while (true) {
            try self.mutex.lock(io);
            const wait = self.tryTake(Io.Clock.awake.now(io).toNanoseconds());
            self.mutex.unlock(io);
            if (wait == 0) return;
            try io.sleep(.fromNanoseconds(wait), .awake);
        }
    }
};

const Call = struct {
    allocator: Allocator,
    method: http.Method,
    path: Bytes,
    body: ?Bytes = null,
    content_type: Bytes = "",
    sink: ?StreamSink = null,
};

pub const Client = struct {
    config: Config,
    pool: http.Client,
    bucket: Bucket,
    handshake: Io.Mutex = .init,

    /// Borrow config until deinit. Allocator must support concurrent allocations.
    pub fn init(allocator: Allocator, io: Io, config: Config) !Client {
        try validate(config);
        var client: Client = .{
            .pool = .{ .allocator = allocator, .io = io },
            .config = config,
            .bucket = try Bucket.init(config.qps, config.burst, Io.Clock.awake.now(io).toNanoseconds()),
        };
        errdefer client.deinit();
        if (config.ca_pem) |ca| try loadCA(&client.pool, ca);
        return client;
    }

    /// All calls must have completed before deinit.
    pub fn deinit(self: *Client) void {
        self.pool.deinit();
        self.* = undefined;
    }

    /// Thread-safe. path must start with '/' and include any encoded query.
    /// All inputs are borrowed until return. Caller owns the returned Response.
    pub fn request(self: *Client, allocator: Allocator, method: http.Method, path: Bytes, body: ?Bytes, content_type: Bytes) !Response {
        return self.dispatch(.{ .allocator = allocator, .method = method, .path = path, .body = body, .content_type = content_type });
    }

    /// Consume a successful GET via a live body reader. Errors retain a bounded
    /// response body. The configured timeout covers the entire stream.
    pub fn stream(self: *Client, allocator: Allocator, path: Bytes, sink: StreamSink) !Response {
        return self.dispatch(.{ .allocator = allocator, .method = .GET, .path = path, .sink = sink });
    }

    fn dispatch(self: *Client, call: Call) !Response {
        if (!validTarget(call.path) or call.path[0] != '/' or std.mem.startsWith(u8, call.path, "//")) return error.InvalidPath;
        if (call.content_type.len != 0 and !validHeader(call.content_type)) return error.InvalidHeader;
        if (call.method == .CONNECT or call.method == .TRACE) return error.UnsupportedMethod;
        const ms = self.config.timeout_ms orelse return self.execute(call);
        if (ms == 0) return error.Timeout;
        const Result = union(enum) { response: anyerror!Response, timer: Io.Cancelable!void };
        const io = self.pool.io;
        var buffer: [2]Result = undefined;
        var race = Io.Select(Result).init(io, &buffer);
        defer {
            while (race.cancel()) |extra| {
                if (extra == .response) {
                    var r = extra.response catch continue;
                    r.deinit();
                }
            }
        }
        try race.concurrent(.timer, Io.sleep, .{ io, .fromMilliseconds(ms), .awake });
        try race.concurrent(.response, execute, .{ self, call });
        switch (try race.await()) {
            .response => |response| return response,
            .timer => |result| {
                try result;
                return error.Timeout;
            },
        }
    }

    fn open(self: *Client, method: http.Method, uri: std.Uri, opts: http.Client.RequestOptions) !http.Client.Request {
        if (!std.mem.eql(u8, uri.scheme, "https")) return self.pool.request(method, uri, opts);
        // std.http.Client caches its certificate validation time. Refresh it
        // before each handshake without racing a concurrent connection attempt.
        try self.handshake.lock(self.pool.io);
        defer self.handshake.unlock(self.pool.io);
        if (self.pool.now != null) self.pool.now = Io.Clock.real.now(self.pool.io);
        return self.pool.request(method, uri, opts);
    }

    fn authorization(self: *Client, a: Allocator) !?[]u8 {
        if (self.config.token_file) |path| {
            const raw = try Io.Dir.cwd().readFileAlloc(self.pool.io, path, a, .limited(1 << 20));
            defer {
                std.crypto.secureZero(u8, raw);
                a.free(raw);
            }

            const token = std.mem.trim(u8, raw, " \r\n\t");
            try validateToken(token);
            return try std.fmt.allocPrint(a, "Bearer {s}", .{token});
        }

        const token = self.config.token orelse return null;
        return try std.fmt.allocPrint(a, "Bearer {s}", .{token});
    }

    fn execute(self: *Client, call: Call) anyerror!Response {
        const config = self.config;
        const a = call.allocator;
        try self.bucket.acquire(self.pool.io);
        const url = try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, config.server, "/"), call.path });
        defer a.free(url);
        const uri = try std.Uri.parse(url);
        const auth = try self.authorization(a);
        defer if (auth) |s| {
            std.crypto.secureZero(u8, s);
            a.free(s);
        };
        var headers: std.ArrayList(http.Header) = .empty;
        defer headers.deinit(a);
        try headers.ensureTotalCapacity(a, 2 + config.impersonate_groups.len);
        headers.appendAssumeCapacity(.{ .name = "Accept", .value = config.accept });
        if (config.impersonate_user) |user| headers.appendAssumeCapacity(.{ .name = "Impersonate-User", .value = user });
        for (config.impersonate_groups) |group| headers.appendAssumeCapacity(.{ .name = "Impersonate-Group", .value = group });
        var req = try self.open(call.method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .accept_encoding = .{ .override = "identity" },
                .authorization = if (auth) |s| .{ .override = s } else .omit,
                .user_agent = .{ .override = config.user_agent },
                .content_type = if (call.content_type.len == 0) .omit else .{ .override = call.content_type },
            },
            // std 0.17.1 only emits extra_headers in sendHead. Never follow redirects.
            .extra_headers = headers.items,
        });
        defer req.deinit();
        errdefer if (req.connection) |conn| {
            conn.closing = true;
        };
        if (call.body) |payload| {
            req.transfer_encoding = .{ .content_length = payload.len };
            var out = try req.sendBodyUnflushed(&.{});
            try out.writer.writeAll(payload);
            try out.end();
            try req.connection.?.flush();
        } else try req.sendBodiless();
        var received = try req.receiveHead(&.{});
        if (received.head.content_encoding != .identity) return error.UnsupportedEncoding;
        var result = try Response.fromHead(a, received.head);
        errdefer result.deinit();
        var buffer: [8192]u8 = undefined;
        const reader = received.reader(&buffer);
        if (call.sink) |sink| {
            if (result.status >= 200 and result.status < 300) {
                try sink.consume(sink.context, reader);
                return result;
            }
        }
        if (call.method != .HEAD and (received.head.content_length orelse 0) > config.max_response_bytes) return error.StreamTooLong;
        result.body = try reader.allocRemaining(a, .limited(config.max_response_bytes));
        return result;
    }
};

test "reject ambiguous authority, remote cleartext, invalid trust roots and injected headers" {
    const init = Client.init;
    try testing.expectError(error.InvalidServer, init(testing.allocator, testing.io, .{ .server = "https://user@example.com" }));
    try testing.expectError(error.InsecureTransport, init(testing.allocator, testing.io, .{ .server = "http://example.com" }));
    try testing.expectError(error.InvalidCA, init(testing.allocator, testing.io, .{ .server = "https://example.com", .ca_pem = "x" }));
    try testing.expectError(error.InvalidToken, init(testing.allocator, testing.io, .{ .server = "https://example.com", .token = "x\r\ny" }));
    var c = try init(testing.allocator, testing.io, .{ .server = "https://example.com" });
    defer c.deinit();
    try testing.expectError(error.InvalidPath, c.request(testing.allocator, .GET, "//external", null, ""));
    try testing.expectError(error.InvalidPath, c.request(testing.allocator, .GET, "/foo\r\n", null, ""));
    try testing.expectError(error.InvalidHeader, c.request(testing.allocator, .PATCH, "/v1", "{}", "json\r\n"));
}

test "bounded token bucket, refill and monotonic time" {
    var bucket = try Bucket.init(5, 2, 0);
    try testing.expectEqual(0, bucket.tryTake(0));
    try testing.expectEqual(0, bucket.tryTake(0));
    try testing.expectEqual(200_000_000, bucket.tryTake(0));
    try testing.expectEqual(100_000_000, bucket.tryTake(100_000_000));
    try testing.expectEqual(100_000_000, bucket.tryTake(0));
    try testing.expectEqual(0, bucket.tryTake(200_000_000));
    try testing.expectEqual(0, bucket.tryTake(std.math.maxInt(i96)));
    try testing.expectEqual(0, bucket.tryTake(std.math.maxInt(i96)));
    try testing.expectEqual(200_000_000, bucket.tryTake(std.math.maxInt(i96)));
}

fn mockServer(server: *Io.net.Server) !void {
    const io = testing.io;
    const socket = try server.accept(io);
    defer socket.close(io);
    var in_bytes: [4096]u8 = undefined;
    var out_bytes: [4096]u8 = undefined;
    var in = socket.reader(io, &in_bytes);
    var out = socket.writer(io, &out_bytes);
    var s = http.Server.init(&in.interface, &out.interface);
    for (0..4) |i| {
        var req = try s.receiveHead();
        var headers = req.iterateHeaders();
        var auth = false;
        var group_count: usize = 0;
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                auth = std.mem.eql(u8, h.value, if (i == 0) "Bearer first" else "Bearer next");
            }
            if (std.ascii.eqlIgnoreCase(h.name, "Impersonate-Group")) group_count += 1;
        }
        try testing.expect(auth);
        try testing.expectEqual(2, group_count);
        switch (i) {
            0 => {
                try testing.expectEqual(.PATCH, req.head.method);
                try testing.expectEqualStrings("/prefix/api/v1?labelSelector=a%3Db", req.head.target);
                try testing.expectEqualStrings("application/merge-patch+json", req.head.content_type.?);
                const reader = req.readerExpectNone(&.{});
                const bytes = try reader.allocRemaining(testing.allocator, .limited(128));
                defer testing.allocator.free(bytes);
                try testing.expectEqualStrings("{}", bytes);
                try req.respond("throttled", .{
                    .status = .too_many_requests,
                    .extra_headers = &.{
                        .{ .name = "Warning", .value = "a" },
                        .{ .name = "Warning", .value = "b" },
                        .{ .name = "Retry-After", .value = "5" },
                        .{ .name = "Content-Type", .value = "text/plain" },
                    },
                });
            },
            1 => try req.respond("redirect", .{
                .status = .found,
                .extra_headers = &.{.{ .name = "Location", .value = "http://127.0.0.1:1" }},
            }),
            2 => try req.respond("first line\nsecond line\n", .{}),
            else => try req.respond("a body too large to be buffered", .{ .keep_alive = false }),
        }
    }
}

fn consumeLines(ptr: *anyopaque, reader: *Io.Reader) !void {
    const count: *usize = @ptrCast(@alignCast(ptr));
    while (try reader.takeDelimiter('\n')) |line| {
        try testing.expectEqualStrings(if (count.* == 0) "first line" else "second line", line);
        count.* += 1;
    }
}

test "loopback pooling, PATCH, token rotation, Retry-After, warnings, streams, redirects and size limits" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "first\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "token", a);
    defer a.free(path);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var run = try io.concurrent(mockServer, .{&server});
    defer _ = run.cancel(io) catch {};
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/prefix/", .{server.socket.address.getPort()});
    defer a.free(url);
    var c = try Client.init(a, io, .{
        .server = url,
        .token_file = path,
        .impersonate_user = "operator",
        .impersonate_groups = &.{ "dev", "test" },
        .timeout_ms = 5000,
        .max_response_bytes = 10,
    });
    defer c.deinit();
    var first = try c.request(a, .PATCH, "/api/v1?labelSelector=a%3Db", "{}", "application/merge-patch+json");
    defer first.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "next" });
    var redirect = try c.request(a, .GET, "/redirect", null, "");
    defer redirect.deinit();
    try testing.expectEqual(302, redirect.status);
    try testing.expectEqual(429, first.status);
    try testing.expectEqualStrings("throttled", first.body);
    try testing.expectEqualStrings("text/plain", first.content_type.?);
    try testing.expectEqual(5, first.retry_after_seconds.?);
    try testing.expectEqual(2, first.warnings.len);
    try testing.expectEqualStrings("b", first.warnings[1]);
    var lines: usize = 0;
    var streamed = try c.stream(a, "/logs", .{ .context = &lines, .consume = consumeLines });
    defer streamed.deinit();
    try testing.expectEqual(200, streamed.status);
    try testing.expectEqual(2, lines);
    try testing.expectError(error.StreamTooLong, c.request(a, .GET, "/big", null, ""));
    try run.await(io);
}

test "request deadline interrupts a blocked loopback read" {
    const io = testing.io;
    const a = testing.allocator;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer a.free(url);
    var client = try Client.init(a, io, .{ .server = url, .timeout_ms = 100 });
    defer client.deinit();
    try testing.expectError(error.Timeout, client.request(a, .GET, "/blocked", null, ""));
}

fn checkResponseHeaders(a: Allocator) !void {
    const head = try http.Client.Response.Head.parse("HTTP/1.1 200 OK\r\nRetry-After: Mon, 14 Dec 2026 11:00:00 GMT\r\nWarning: a\r\nWarning: b\r\nContent-Type: application/json\r\n\r\n");
    var response = try Response.fromHead(a, head);
    defer response.deinit();
    try testing.expect(response.retry_after_seconds == null);
    try testing.expectEqualStrings("Mon, 14 Dec 2026 11:00:00 GMT", response.retry_after.?);
}

test "response header allocation failures roll back atomically" {
    try testing.checkAllAllocationFailures(testing.allocator, checkResponseHeaders, .{});
}

test "origin, impersonation and authority validation fail before requests" {
    for ([_]Bytes{ "https://host:0", "https://host/path?secret", "https://host/#fragment", "https://", "https://not a host", "https://host\nnot-header" }) |server| {
        try testing.expectError(error.InvalidServer, validate(.{ .server = server }));
    }
    const server = "https://cluster.example";
    try testing.expectError(error.UnsupportedScheme, validate(.{ .server = "ftp://host" }));
    try testing.expectError(error.InvalidHeader, validate(.{ .server = server, .accept = "" }));
    try testing.expectError(error.InvalidHeader, validate(.{ .server = server, .impersonate_user = "x\ny" }));
    try testing.expectError(error.MissingImpersonationUser, validate(.{ .server = server, .impersonate_groups = &.{"dev"} }));
    try testing.expectError(error.InvalidHeader, validate(.{ .server = server, .impersonate_user = "dev", .impersonate_groups = &.{"\t"} }));
    try testing.expectError(error.InvalidBurst, validate(.{ .server = server, .qps = 1, .burst = 0 }));
    try testing.expectError(error.InvalidBurst, Bucket.init(10, 0, 0));
    try testing.expectError(error.InvalidToken, validate(.{ .server = server, .token = "" }));
    for ([_]Bytes{ "-----BEGIN CERTIFICATE-----", "-----BEGIN CERTIFICATE-----!-----END CERTIFICATE-----", "-----BEGIN CERTIFICATE----------END CERTIFICATE-----" }) |pem| {
        try testing.expectError(error.InvalidCA, Client.init(testing.allocator, testing.io, .{ .server = server, .ca_pem = pem }));
    }
}

test "private token handling, immediate deadlines, unsupported methods and disabled bucket" {
    const a = testing.allocator;
    const io = testing.io;
    var c = try Client.init(a, io, .{ .server = "https://example.invalid", .token = "synthetic", .timeout_ms = 0 });
    defer c.deinit();
    const auth = (try c.authorization(a)).?;
    defer a.free(auth);
    try testing.expectEqualStrings("Bearer synthetic", auth);
    try testing.expectError(error.Timeout, c.request(a, .GET, "/api", null, ""));
    try testing.expectError(error.UnsupportedMethod, c.request(a, .CONNECT, "/api", null, ""));
    try testing.expectError(error.UnsupportedMethod, c.request(a, .TRACE, "/api", null, ""));
    try testing.expectEqual(0, c.bucket.tryTake(0));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "bad\nheader" });
    const file = try tmp.dir.realPathFileAlloc(io, "token", a);
    defer a.free(file);
    var rotating = try Client.init(a, io, .{ .server = "https://example.invalid", .token = "fallback", .token_file = file, .timeout_ms = null });
    defer rotating.deinit();
    try testing.expectError(error.InvalidToken, rotating.request(a, .GET, "/api", null, ""));
    try tmp.dir.deleteFile(io, "token");
    try testing.expectError(error.FileNotFound, rotating.request(a, .GET, "/api", null, ""));
}

test "token bucket acquires after refill and never exceeds burst" {
    const io = testing.io;
    var bucket = try Bucket.init(1000, 1, Io.Clock.awake.now(io).toNanoseconds());
    try bucket.acquire(io);
    try bucket.acquire(io);
    try testing.expectEqual(0, bucket.credit);
}
