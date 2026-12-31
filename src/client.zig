//! Clients borrow their transport, allocator and route strings. Deinit each
//! returned response or parsed document. Never share a transport past deinit.

const std = @import("std");
const rest = @import("rest.zig");
const transport = @import("transport.zig");
const api = @import("api.zig");
const m = @import("machinery.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const Method = std.http.Method;
const Response = transport.Response;
const Options = rest.Options;
const json = "application/json";

/// Type-erased synchronous adapter for HTTP, in-process tests or another transport.
pub const RESTClient = struct {
    allocator: A,
    context: *anyopaque,
    send: *const fn (*anyopaque, A, Method, Str, ?Str, Str) anyerror!Response,

    pub fn init(a: A, backend: anytype) RESTClient {
        const Adapter = struct {
            fn call(ctx: *anyopaque, alloc: A, method: Method, path: Str, body: ?Str, ct: Str) anyerror!Response {
                const ptr: @TypeOf(backend) = @ptrCast(@alignCast(ctx));
                return ptr.request(alloc, method, path, body, ct);
            }
        };
        return .{ .allocator = a, .context = backend, .send = Adapter.call };
    }

    pub fn rawRequest(self: RESTClient, method: Method, path: Str, body: ?Str, ct: Str) !Response {
        return self.send(self.context, self.allocator, method, path, body, ct);
    }

    pub fn dynamic(self: RESTClient, r: api.Resource, namespace: ?Str) DynamicClient {
        return .{ .client = self, .route = .{ .resource = r, .namespace = namespace } };
    }

    pub fn typed(self: RESTClient, comptime T: type, namespace: ?Str) TypedClient(T) {
        return .{ .raw = self.dynamic(T.resource, namespace) };
    }
};

/// Preserve Kubernetes Status details even when the reason is new to this SDK.
pub fn status(a: A, response: Response) !std.json.Parsed(m.Status) {
    return std.json.parseFromSlice(m.Status, a, response.body, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

pub fn check(code: u16) !void {
    return switch (code) {
        200...299 => {},
        400 => error.BadRequest,
        401 => error.Unauthorized,
        403 => error.Forbidden,
        404 => error.NotFound,
        409 => error.Conflict,
        410 => error.Expired,
        422 => error.Invalid,
        429 => error.TooManyRequests,
        500...599 => error.ServerError,
        else => error.UnexpectedStatus,
    };
}

/// A scoped raw JSON client. Non-2xx responses retain body and headers.
pub const DynamicClient = struct {
    client: RESTClient,
    route: rest.Route,

    pub fn request(self: DynamicClient, method: Method, name: ?Str, sub: ?Str, opts: Options, body: ?Str, ct: Str) !Response {
        const a = self.client.allocator;
        const path = try self.route.path(a, method, name, sub, opts);
        defer a.free(path);
        return self.client.rawRequest(method, path, body, ct);
    }

    pub fn get(self: DynamicClient, name: Str, opts: Options) !Response {
        return self.request(.GET, name, null, opts, null, json);
    }

    pub fn list(self: DynamicClient, opts: Options) !Response {
        return self.request(.GET, null, null, opts, null, json);
    }

    pub fn create(self: DynamicClient, body: Str, opts: Options) !Response {
        return self.request(.POST, null, null, opts, body, json);
    }

    pub fn update(self: DynamicClient, name: Str, body: Str, opts: Options) !Response {
        return self.request(.PUT, name, null, opts, body, json);
    }

    pub fn updateStatus(self: DynamicClient, name: Str, body: Str, opts: Options) !Response {
        return self.request(.PUT, name, "status", opts, body, json);
    }

    pub fn delete(self: DynamicClient, name: Str, options: api.meta.v1.DeleteOptions) !Response {
        return self.remove(name, .{}, options);
    }

    pub fn deleteCollection(self: DynamicClient, filters: Options, options: api.meta.v1.DeleteOptions) !Response {
        return self.remove(null, filters, options);
    }

    fn remove(self: DynamicClient, name: ?Str, opts: Options, options: api.meta.v1.DeleteOptions) !Response {
        const a = self.client.allocator;
        const data = try encode(a, options);
        defer a.free(data);
        return self.request(.DELETE, name, null, opts, data, json);
    }

    pub fn patch(self: DynamicClient, name: Str, sub: ?Str, kind: rest.Patch, body: Str, opts: Options) !Response {
        if (kind == .apply and (opts.fieldManager == null or opts.fieldManager.?.len == 0)) return error.FieldManagerRequired;
        if (kind != .apply and opts.force != null) return error.InvalidForce;
        return self.request(.PATCH, name, sub, opts, body, kind.contentType());
    }

    pub fn logs(self: DynamicClient, name: Str, opts: Options) !Response {
        return self.request(.GET, name, "log", opts, null, "text/plain");
    }
};

pub fn encode(a: A, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

pub fn List(comptime T: type) type {
    return struct { apiVersion: ?Str = null, kind: ?Str = null, metadata: m.ListMeta = .{}, items: []const T };
}

/// Decode independently of the response buffer. Unknown fields are ignored in
/// this projection. Use dynamic for lossless read/modify/write.
pub fn decode(comptime T: type, a: A, res: Response) !std.json.Parsed(T) {
    try check(res.status);
    return std.json.parseFromSlice(T, a, res.body, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

pub fn TypedClient(comptime T: type) type {
    return struct {
        const Self = @This();
        const Object = std.json.Parsed(T);
        raw: DynamicClient,

        pub fn get(self: Self, name: Str, opts: Options) !Object {
            var r = try self.raw.get(name, opts);
            defer r.deinit();
            return decode(T, self.raw.client.allocator, r);
        }

        pub fn list(self: Self, opts: Options) !std.json.Parsed(List(T)) {
            var r = try self.raw.list(opts);
            defer r.deinit();
            return decode(List(T), self.raw.client.allocator, r);
        }

        /// Visitor borrows one page at a time. Returning an error stops pagination.
        pub fn pages(self: Self, opts: Options, visitor: anytype) !void {
            var query = opts;
            const a = self.raw.client.allocator;
            var token: ?[]u8 = null;
            defer if (token) |s| a.free(s);
            while (true) {
                const page = try self.list(query);
                defer page.deinit();
                try visitor.visit(page.value);
                const next = page.value.metadata.@"continue" orelse return;
                if (next.len == 0) return;
                if (std.mem.eql(u8, next, query.@"continue" orelse "")) return error.RepeatedContinue;
                const copy = try a.dupe(u8, next);
                if (token) |s| a.free(s);
                token = copy;
                query.@"continue" = copy;
            }
        }

        fn write(self: Self, method: Method, name: ?Str, sub: ?Str, value: T, opts: Options) !Object {
            const a = self.raw.client.allocator;
            const data = try encode(a, value);
            defer a.free(data);
            var r = if (method == .PATCH) try self.raw.patch(name.?, sub, .apply, data, opts) else try self.raw.request(method, name, sub, opts, data, json);
            defer r.deinit();
            return decode(T, a, r);
        }

        pub fn create(self: Self, value: T, opts: Options) !Object {
            return self.write(.POST, null, null, value, opts);
        }

        pub fn update(self: Self, name: Str, value: T, opts: Options) !Object {
            return self.write(.PUT, name, null, value, opts);
        }

        pub fn updateStatus(self: Self, name: Str, value: T, opts: Options) !Object {
            return self.write(.PUT, name, "status", value, opts);
        }

        pub fn patch(self: Self, name: Str, kind: rest.Patch, data: Str, opts: Options) !Object {
            var r = try self.raw.patch(name, null, kind, data, opts);
            defer r.deinit();
            return decode(T, self.raw.client.allocator, r);
        }

        pub fn apply(self: Self, name: Str, value: T, opts: Options) !Object {
            return self.write(.PATCH, name, null, value, opts);
        }

        pub fn applyStatus(self: Self, name: Str, value: T, opts: Options) !Object {
            return self.write(.PATCH, name, "status", value, opts);
        }

        pub fn delete(self: Self, name: Str, opts: api.meta.v1.DeleteOptions) !void {
            var r = try self.raw.delete(name, opts);
            defer r.deinit();
            try check(r.status);
        }

        pub fn deleteCollection(self: Self, filters: Options, opts: api.meta.v1.DeleteOptions) !void {
            var r = try self.raw.deleteCollection(filters, opts);
            defer r.deinit();
            try check(r.status);
        }
    };
}

test "HTTP status mapping keeps auth, conflict, expiry and backpressure distinct" {
    const expectError = std.testing.expectError;
    try check(200);
    try check(299);
    try expectError(error.UnexpectedStatus, check(302));
    try expectError(error.BadRequest, check(400));
    try expectError(error.Unauthorized, check(401));
    try expectError(error.Forbidden, check(403));
    try expectError(error.NotFound, check(404));
    try expectError(error.Conflict, check(409));
    try expectError(error.Expired, check(410));
    try expectError(error.Invalid, check(422));
    try expectError(error.TooManyRequests, check(429));
    try expectError(error.ServerError, check(503));
}

test "dynamic writes use the correct route and patch media type" {
    const path = "/apis/apps/v1/namespaces/demo/deployments";
    var fake: @import("testing.zig").FakeClient = .{ .script = &.{
        .{ .path = path, .method = .POST, .body = "{}", .reply = "{}" },
        .{ .path = path ++ "/web", .method = .PUT, .body = "{}", .reply = "{}" },
        .{ .path = path ++ "/web/status", .method = .PUT, .body = "{}", .reply = "{}" },
        .{ .path = path ++ "/web/scale", .method = .PATCH, .content_type = "application/json-patch+json", .body = "[]", .reply = "{}" },
        .{ .path = path ++ "/web", .method = .PATCH, .content_type = "application/strategic-merge-patch+json", .reply = "{}" },
        .{ .path = "/api/v1/namespaces/demo/pods/db/log?previous=true", .reply = "log" },
    } };
    const rest_client = fake.rest(std.testing.allocator);
    const deployments = rest_client.dynamic(api.Deployment.resource, "demo");

    var create = try deployments.create("{}", .{});
    defer create.deinit();
    var update = try deployments.update("web", "{}", .{});
    defer update.deinit();
    var updated = try deployments.updateStatus("web", "{}", .{});
    defer updated.deinit();

    try std.testing.expectError(error.InvalidForce, deployments.patch("web", null, .merge, "{}", .{ .force = true }));
    var scaled = try deployments.patch("web", "scale", .json, "[]", .{});
    defer scaled.deinit();
    var merged = try deployments.patch("web", null, .strategic, "{}", .{});
    defer merged.deinit();

    var result = try rest_client.dynamic(api.Pod.resource, "demo").logs("db", .{ .previous = true });
    defer result.deinit();
    try std.testing.expectEqualStrings("log", result.body);
    try fake.verify();
}

test "pagination rejects a server repeating its continuation token" {
    var fake: @import("testing.zig").FakeClient = .{ .script = &.{.{
        .path = "/api/v1/nodes?continue=again",
        .reply =
        \\{"metadata":{"continue":"again"},"items":[]}
        ,
    }} };
    const nodes = fake.rest(std.testing.allocator).typed(api.Node, null);
    var visitor = struct {
        count: usize = 0,

        pub fn visit(self: *@This(), page: List(api.Node)) !void {
            try std.testing.expectEqual(0, page.items.len);
            self.count += 1;
        }
    }{};

    try std.testing.expectError(error.RepeatedContinue, nodes.pages(.{ .@"continue" = "again" }, &visitor));
    try std.testing.expectEqual(1, visitor.count);
    try fake.verify();
}
