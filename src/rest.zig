//! Checked Kubernetes URL construction. Returned paths belong to the allocator.

const std = @import("std");
const api = @import("api.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const Buffer = std.ArrayList(u8);

pub const Options = struct {
    labelSelector: ?Str = null,
    fieldSelector: ?Str = null,
    resourceVersion: ?Str = null,
    resourceVersionMatch: ?enum { Exact, NotOlderThan } = null,
    limit: ?u64 = null,
    @"continue": ?Str = null,
    timeoutSeconds: ?u32 = null,
    watch: ?bool = null,
    allowWatchBookmarks: ?bool = null,
    sendInitialEvents: ?bool = null,
    dryRun: ?enum { All } = null,
    fieldManager: ?Str = null,
    fieldValidation: ?enum { Ignore, Warn, Strict } = null,
    force: ?bool = null,
    container: ?Str = null,
    follow: ?bool = null,
    previous: ?bool = null,
    tailLines: ?u64 = null,
    timestamps: ?bool = null,
    sinceSeconds: ?u64 = null,
    limitBytes: ?u64 = null,
};

pub const Patch = enum {
    json,
    merge,
    strategic,
    apply,

    pub fn contentType(self: Patch) Str {
        return switch (self) {
            .json => "application/json-patch+json",
            .merge => "application/merge-patch+json",
            .strategic => "application/strategic-merge-patch+json",
            .apply => "application/apply-patch+yaml",
        };
    }
};

fn encode(a: A, buf: *Buffer, value: Str) !void {
    const hex = "0123456789ABCDEF";
    for (value) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try buf.append(a, c),
        else => try buf.appendSlice(a, &.{ '%', hex[c >> 4], hex[c & 15] }),
    };
}

pub fn segment(a: A, buf: *Buffer, value: Str) !void {
    if (value.len == 0 or std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..") or std.mem.findAny(u8, value, "/%\\\x00\r\n") != null) return error.InvalidSegment;
    try buf.append(a, '/');
    try encode(a, buf, value);
}

pub fn query(a: A, buf: *Buffer, opts: Options) !void {
    var delimiter: u8 = '?';
    inline for (comptime std.meta.fieldNames(Options)) |name| {
        if (@field(opts, name)) |val| {
            try buf.append(a, delimiter);
            delimiter = '&';
            try buf.appendSlice(a, name ++ "=");
            switch (@typeInfo(@TypeOf(val))) {
                .pointer => try encode(a, buf, val),
                .bool => try buf.appendSlice(a, if (val) "true" else "false"),
                .int => try buf.print(a, "{d}", .{val}),
                .@"enum" => try buf.appendSlice(a, @tagName(val)),
                else => unreachable,
            }
        }
    }
}

pub const Route = struct {
    resource: api.Resource,
    namespace: ?Str = null,

    /// Null namespace on namespaced resources is only valid for collection reads.
    pub fn path(self: Route, a: A, method: std.http.Method, name: ?Str, sub: ?Str, opts: Options) ![]u8 {
        var buf: Buffer = .empty;
        errdefer buf.deinit(a);
        const r = self.resource;
        if (!r.namespaced and self.namespace != null) return error.ClusterScoped;
        if (r.namespaced and self.namespace == null and (name != null or method != .GET)) return error.NamespaceRequired;
        if (sub != null and name == null) return error.NameRequired;
        if (r.group.len == 0) try buf.appendSlice(a, "/api") else {
            try buf.appendSlice(a, "/apis");
            try segment(a, &buf, r.group);
        }
        try segment(a, &buf, r.version);
        if (self.namespace) |ns| {
            try buf.appendSlice(a, "/namespaces");
            try segment(a, &buf, ns);
        }
        try segment(a, &buf, r.plural);
        if (name) |n| try segment(a, &buf, n);
        if (sub) |s| try segment(a, &buf, s);
        try query(a, &buf, opts);
        return buf.toOwnedSlice(a);
    }
};

const t = std.testing;

fn checkPath(a: A) !void {
    const r: Route = .{ .resource = api.Deployment.resource, .namespace = "ns" };
    const p = try r.path(a, .PATCH, "test", "status", .{ .fieldManager = "a+b/b", .force = false, .dryRun = .All });
    defer a.free(p);
    try t.expectEqualStrings("/apis/apps/v1/namespaces/ns/deployments/test/status?dryRun=All&fieldManager=a%2Bb%2Fb&force=false", p);
}

test "apply URL escaping and allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, checkPath, .{});
}

test "scope, traversal, subresource and arbitrary opaque versions" {
    const a = t.allocator;
    var r: Route = .{ .resource = api.Pod.resource };
    try t.expectError(error.NamespaceRequired, r.path(a, .GET, "x", null, .{}));
    try t.expectError(error.NamespaceRequired, r.path(a, .DELETE, null, null, .{}));
    const p = try r.path(a, .GET, null, null, .{ .labelSelector = "k in (x,y)", .resourceVersion = "a/b?=+&", .limit = 2 });
    defer a.free(p);
    try t.expectEqualStrings("/api/v1/pods?labelSelector=k%20in%20%28x%2Cy%29&resourceVersion=a%2Fb%3F%3D%2B%26&limit=2", p);
    r.namespace = "safe";
    for ([_]Str{ "..", ".", "%2f", "a/b", "", "a\\b" }) |s| try t.expectError(error.InvalidSegment, r.path(a, .GET, s, null, .{}));
    r.resource = api.Node.resource;
    try t.expectError(error.ClusterScoped, r.path(a, .GET, "node", null, .{}));
}
