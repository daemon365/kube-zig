//! Kubernetes API discovery. A Catalog owns its data and is read-only once
//! published. CachedDiscoveryClient is single-owner and must not be shared
//! across identities or used concurrently with refresh or invalidation.

const std = @import("std");
const client = @import("client.zig");
const api = @import("api.zig");
const m = @import("machinery.zig");
const rest = @import("rest.zig");
const testing = std.testing;
const Fake = @import("testing.zig").FakeClient;
const A = std.mem.Allocator;
const Str = []const u8;
const Parsed = std.json.Parsed;
const v1 = api.meta.v1;

/// Set Config.accept on a dedicated discovery transport to request aggregated
/// discovery with a fallback for clusters serving only the legacy documents.
pub const aggregated_accept = "application/json;g=apidiscovery.k8s.io;v=v2;as=APIGroupDiscoveryList,application/json";

pub const ServerVersion = struct {
    major: Str,
    minor: Str,
    gitVersion: Str,
    gitCommit: ?Str = null,
    platform: ?Str = null,
};

pub const Failure = struct {
    gv: m.GroupVersion,
    reason: anyerror,
};

pub const Entry = struct {
    resource: api.Resource,
    preferred: bool,
    short_names: []const Str,
    categories: []const Str,
    verbs: []const Str,

    pub fn hasCategory(self: Entry, category: Str) bool {
        return contains(self.categories, category);
    }

    pub fn supports(self: Entry, verb: Str) bool {
        return contains(self.verbs, verb);
    }
};

fn contains(items: []const Str, name: Str) bool {
    for (items) |item| if (eq(item, name)) return true;
    return false;
}

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn same(a: m.GroupVersion, b: m.GroupVersion) bool {
    return eq(a.group, b.group) and eq(a.version, b.version);
}

fn validPart(name: Str) bool {
    if (name.len == 0 or name[0] == '.' or name[name.len - 1] == '.') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
    return true;
}

fn pathFor(a: A, gv: m.GroupVersion) ![]u8 {
    if (!validPart(gv.version) or (gv.group.len != 0 and !validPart(gv.group))) return error.InvalidGroupVersion;
    var path: std.ArrayList(u8) = .empty;
    errdefer path.deinit(a);
    try path.appendSlice(a, if (gv.group.len == 0) "/api" else "/apis");
    if (gv.group.len != 0) try rest.segment(a, &path, gv.group);
    try rest.segment(a, &path, gv.version);
    return path.toOwnedSlice(a);
}

/// A snapshot of all successful top-level resource lists and individual failures.
/// All mappings borrow this catalog until deinit.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,
    failures: []const Failure,

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Parse a standalone APIResourceList. All strings are copied into the result.
    pub fn parse(a: A, data: Str) !Catalog {
        var builder = Builder.init(a);
        errdefer builder.arena.deinit();
        const list = try parseJson(v1.APIResourceList, builder.arena.allocator(), data);
        const gv = try m.GroupVersion.parse(list.groupVersion orelse return error.InvalidDiscovery);
        try builder.addList(gv, list, true);
        return builder.finish();
    }

    pub fn byKind(self: Catalog, key: m.GroupVersionKind) !api.Resource {
        var found: ?api.Resource = null;
        for (self.entries) |entry| {
            const r = entry.resource;
            if (eq(key.group, r.group) and eq(key.version, r.version) and eq(key.kind, r.kind)) {
                if (found != null) return error.AmbiguousKind;
                found = r;
            }
        }
        return found orelse error.NoMatch;
    }

    /// Resolve plural or short name. Pass an empty version for the preferred version.
    pub fn byResource(self: Catalog, key: m.GroupVersionResource) !api.Resource {
        var found: ?api.Resource = null;
        for (self.entries) |entry| {
            const r = entry.resource;
            if (!eq(r.group, key.group)) continue;
            if (if (key.version.len == 0) !entry.preferred else !eq(r.version, key.version)) continue;
            if (eq(r.plural, key.resource)) return r;
            if (contains(entry.short_names, key.resource)) {
                if (found != null) return error.AmbiguousShortName;
                found = r;
            }
        }
        return found orelse error.NoMatch;
    }
};

const Root = struct {
    kind: ?Str = null,
    versions: ?[]const Str = null,
    groups: ?[]const v1.APIGroup = null,
    items: ?[]const struct {
        metadata: struct { name: Str = "" },
        versions: []const struct {
            version: Str,
            freshness: Str = "Current",
            resources: ?[]const struct {
                resource: Str,
                responseKind: ?struct { kind: Str } = null,
                scope: Str,
                shortNames: ?[]const Str = null,
                categories: ?[]const Str = null,
                verbs: ?[]const Str = null,
            } = null,
        },
    } = null,
};

fn parseJson(comptime T: type, a: A, data: Str) !T {
    return std.json.parseFromSliceLeaky(T, a, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

const Builder = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    failures: std.ArrayList(Failure) = .empty,

    fn init(a: A) Builder {
        return .{ .arena = std.heap.ArenaAllocator.init(a) };
    }

    fn finish(self: *Builder) Catalog {
        return .{ .arena = self.arena, .entries = self.entries.items, .failures = self.failures.items };
    }

    fn add(self: *Builder, gv: m.GroupVersion, item: v1.APIResource, preferred: bool) !void {
        const plural = item.name orelse return error.InvalidDiscovery;
        // Subresources such as deployments/scale are not independent collections.
        if (std.mem.findScalar(u8, plural, '/') != null) return;
        const kind = item.kind orelse return error.InvalidDiscovery;
        if (!validPart(plural) or !validPart(kind)) return error.InvalidDiscovery;
        try self.entries.append(self.arena.allocator(), .{
            .resource = .{
                .group = gv.group,
                .version = gv.version,
                .kind = kind,
                .plural = plural,
                .namespaced = item.namespaced orelse return error.InvalidDiscovery,
                .list_kind = null,
            },
            .preferred = preferred,
            .short_names = item.shortNames orelse &.{},
            .categories = item.categories orelse &.{},
            .verbs = item.verbs orelse &.{},
        });
    }

    fn addList(self: *Builder, gv: m.GroupVersion, list: v1.APIResourceList, preferred: bool) !void {
        if (!same(gv, try m.GroupVersion.parse(list.groupVersion orelse return error.InvalidDiscovery))) return error.MismatchedGroupVersion;
        if (!validPart(gv.version) or (gv.group.len > 0 and !validPart(gv.group))) return error.InvalidGroupVersion;
        const start = self.entries.items.len;
        errdefer self.entries.shrinkRetainingCapacity(start);
        for (list.resources orelse return error.InvalidDiscovery) |item| try self.add(gv, item, preferred);
    }

    fn fail(self: *Builder, gv: m.GroupVersion, reason: anyerror) !void {
        switch (reason) {
            error.OutOfMemory, error.Canceled => return reason,
            else => try self.failures.append(self.arena.allocator(), .{ .gv = gv, .reason = reason }),
        }
    }

    fn fetchList(self: *Builder, d: DiscoveryClient, gv: m.GroupVersion, preferred: bool) !void {
        const a = self.arena.allocator();
        const path = try pathFor(a, gv);
        const list = try d.read(v1.APIResourceList, a, path);
        try self.addList(gv, list, preferred);
    }

    fn collect(self: *Builder, d: DiscoveryClient, core: bool, preferred_only: bool) !void {
        const root = try d.read(Root, self.arena.allocator(), if (core) "/api" else "/apis");
        if (eq(root.kind orelse "", "APIGroupDiscoveryList")) {
            for (root.items orelse return error.InvalidDiscovery) |group| {
                if ((group.metadata.name.len == 0) != core) return error.InvalidDiscovery;
                var preferred = true;
                for (group.versions) |version| {
                    const gv: m.GroupVersion = .{ .group = group.metadata.name, .version = version.version };
                    if (!validPart(gv.version) or (!core and !validPart(gv.group))) return error.InvalidDiscovery;
                    if (!eq(version.freshness, "Current")) {
                        try self.fail(gv, error.StaleDiscovery);
                        continue;
                    }
                    for (version.resources orelse &.{}) |resource| {
                        const kind = resource.responseKind orelse continue;
                        if (kind.kind.len == 0) continue;
                        if (!eq(resource.scope, "Cluster") and !eq(resource.scope, "Namespaced")) return error.InvalidDiscovery;
                        try self.add(gv, .{
                            .name = resource.resource,
                            .kind = kind.kind,
                            .namespaced = eq(resource.scope, "Namespaced"),
                            .shortNames = resource.shortNames,
                            .verbs = resource.verbs,
                            .categories = resource.categories,
                        }, preferred);
                    }
                    if (preferred_only) break;
                    preferred = false;
                }
            }
        } else if (core) {
            for (root.versions orelse return error.InvalidDiscovery, 0..) |version, i| {
                const gv: m.GroupVersion = .{ .version = version };
                self.fetchList(d, gv, i == 0) catch |err| try self.fail(gv, err);
                if (preferred_only) break;
            }
        } else {
            for (root.groups orelse return error.InvalidDiscovery) |group| {
                const name = group.name orelse return error.InvalidDiscovery;
                if (name.len == 0) return error.InvalidDiscovery;
                for (group.versions orelse return error.InvalidDiscovery, 0..) |v, i| {
                    const gv: m.GroupVersion = .{ .group = name, .version = v.version orelse return error.InvalidDiscovery };
                    const preferred = if (group.preferredVersion) |p| eq(gv.version, p.version orelse return error.InvalidDiscovery) else i == 0;
                    if (preferred_only and !preferred) continue;
                    self.fetchList(d, gv, preferred) catch |err| try self.fail(gv, err);
                }
            }
        }
    }
};

/// Borrows a REST client. Each parsed response and snapshot owns its data.
pub const DiscoveryClient = struct {
    rest_client: client.RESTClient,

    pub fn init(c: client.RESTClient) DiscoveryClient {
        return .{ .rest_client = c };
    }

    fn read(self: DiscoveryClient, comptime T: type, arena: A, path: Str) !T {
        var res = try self.rest_client.rawRequest(.GET, path, null, "");
        defer res.deinit();
        try client.check(res.status);
        return parseJson(T, arena, res.body);
    }

    fn get(self: DiscoveryClient, comptime T: type, path: Str) !Parsed(T) {
        var res = try self.rest_client.rawRequest(.GET, path, null, "");
        defer res.deinit();
        return client.decode(T, self.rest_client.allocator, res);
    }

    pub fn serverVersion(self: DiscoveryClient) !Parsed(ServerVersion) {
        return self.get(ServerVersion, "/version");
    }

    /// Legacy APIGroupList for named groups. Use discover for aggregated discovery.
    pub fn serverGroups(self: DiscoveryClient) !Parsed(v1.APIGroupList) {
        const groups = try self.get(v1.APIGroupList, "/apis");
        errdefer groups.deinit();
        if (groups.value.groups == null) return error.InvalidDiscovery;
        return groups;
    }

    pub fn serverResources(self: DiscoveryClient, gv: m.GroupVersion) !Parsed(v1.APIResourceList) {
        const a = self.rest_client.allocator;
        const path = try pathFor(a, gv);
        defer a.free(path);
        const doc = try self.get(v1.APIResourceList, path);
        errdefer doc.deinit();
        const actual = try m.GroupVersion.parse(doc.value.groupVersion orelse return error.InvalidDiscovery);
        if (!same(gv, actual)) return error.MismatchedGroupVersion;
        return doc;
    }

    pub fn openApiV2(self: DiscoveryClient) !m.Unstructured {
        return self.get(std.json.Value, "/openapi/v2");
    }

    pub fn openApiV3(self: DiscoveryClient) !m.Unstructured {
        return self.get(std.json.Value, "/openapi/v3");
    }

    /// Fetch a path from the v3 index. Only same-origin /openapi/v3 paths are accepted.
    pub fn openApiV3Schema(self: DiscoveryClient, path: Str) !m.Unstructured {
        if (!std.mem.startsWith(u8, path, "/openapi/v3/") or std.mem.find(u8, path, "..") != null or std.mem.findAny(u8, path, "%\\#") != null) return error.InvalidPath;
        return self.get(std.json.Value, path);
    }

    /// Fetch both API roots and all announced versions. Per-version failures
    /// appear in catalog.failures. Root failures, OOM and cancellation propagate.
    pub fn discover(self: DiscoveryClient) !Catalog {
        return self.collect(false);
    }

    pub fn serverPreferredResources(self: DiscoveryClient) !Catalog {
        return self.collect(true);
    }

    fn collect(self: DiscoveryClient, preferred_only: bool) !Catalog {
        var builder = Builder.init(self.rest_client.allocator);
        errdefer builder.arena.deinit();
        try builder.collect(self, true, preferred_only);
        try builder.collect(self, false, preferred_only);
        return builder.finish();
    }
};

/// Single-owner deferred REST mapper. Returned slices expire on refresh,
/// invalidate or deinit. Failed refreshes leave the previous snapshot intact.
pub const CachedDiscoveryClient = struct {
    discovery: DiscoveryClient,
    snapshot: ?Catalog = null,

    pub fn init(d: DiscoveryClient) CachedDiscoveryClient {
        return .{ .discovery = d };
    }

    pub fn invalidate(self: *CachedDiscoveryClient) void {
        if (self.snapshot) |*current| current.deinit();
        self.snapshot = null;
    }

    pub fn deinit(self: *CachedDiscoveryClient) void {
        self.invalidate();
        self.* = undefined;
    }

    pub fn refresh(self: *CachedDiscoveryClient) !void {
        const next = try self.discovery.discover();
        self.invalidate();
        self.snapshot = next;
    }

    pub fn get(self: *CachedDiscoveryClient) !*const Catalog {
        if (self.snapshot == null) try self.refresh();
        return &self.snapshot.?;
    }

    pub fn byKind(self: *CachedDiscoveryClient, key: m.GroupVersionKind) !api.Resource {
        return (try self.get()).byKind(key);
    }

    pub fn byResource(self: *CachedDiscoveryClient, key: m.GroupVersionResource) !api.Resource {
        return (try self.get()).byResource(key);
    }
};

const sample_list =
    \\{"kind":"APIResourceList","groupVersion":"v1","resources":[
    \\{"name":"pods","kind":"Pod","namespaced":true,"verbs":["get","list"],"shortNames":["po"],"categories":["all"]},
    \\{"name":"pods/status","kind":"Pod","namespaced":true}]}
;

fn parseCheck(a: A) !void {
    var cat = try Catalog.parse(a, sample_list);
    defer cat.deinit();
    try testing.expectEqual(1, cat.entries.len);
    try testing.expect(cat.entries[0].supports("get"));
    try testing.expect(cat.entries[0].hasCategory("all"));
    const pod = try cat.byResource(.{ .resource = "po", .version = "" });
    try testing.expectEqualStrings("Pod", pod.kind);
    try testing.expect(pod.namespaced);
    try testing.expectEqualStrings("pods", (try cat.byKind(.{ .kind = "Pod", .version = "v1" })).plural);
}

test "APIResourceList ownership, scope, short names, categories, subresource filtering and OOM" {
    try testing.checkAllAllocationFailures(testing.allocator, parseCheck, .{});
}

test "partial discovery, deferred mapping, invalidation and CRD removal" {
    var fake: Fake = .{ .script = &.{
        .{ .path = "/api", .reply = "{\"versions\":[\"v1\"]}" },
        .{ .path = "/api/v1", .reply = sample_list },
        .{ .path = "/apis", .reply =
        \\{"groups":[{"name":"gpu.example","versions":[{"version":"v1"},{"version":"v2"}],"preferredVersion":{"version":"v2"}}]}
        },
        .{ .path = "/apis/gpu.example/v1", .reply = "{}", .status = 503 },
        .{ .path = "/apis/gpu.example/v2", .reply =
        \\{"groupVersion":"gpu.example/v2","resources":[{"name":"devices","kind":"Device","namespaced":false}]}
        },
        .{ .path = "/api", .status = 403, .reply = "{}" },
        .{ .path = "/api", .reply = "{\"versions\":[\"v1\"]}" },
        .{ .path = "/api/v1", .reply = sample_list },
        .{ .path = "/apis", .reply = "{\"groups\":[]}" },
    } };
    var cache = CachedDiscoveryClient.init(.init(fake.rest(testing.allocator)));
    defer cache.deinit();
    const key: m.GroupVersionKind = .{ .kind = "Device", .group = "gpu.example", .version = "v2" };
    try testing.expect(!(try cache.byKind(key)).namespaced);
    try testing.expectEqual(1, (try cache.get()).failures.len);
    try testing.expectEqual(error.ServerError, (try cache.get()).failures[0].reason);
    try testing.expectError(error.Forbidden, cache.refresh());
    try testing.expectEqualStrings("devices", (try cache.byKind(key)).plural);
    cache.invalidate();
    try testing.expectError(error.NoMatch, cache.byKind(key));
    try testing.expectEqualStrings("Pod", (try cache.byResource(.{ .resource = "po", .version = "v1" })).kind);
    try fake.verify();
}

test "aggregated discovery skips stale group versions and chooses first current one" {
    var fake: Fake = .{ .script = &.{
        .{ .path = "/api", .reply =
        \\{"kind":"APIGroupDiscoveryList","items":[{"metadata":{},"versions":[{"version":"v1","resources":[{"resource":"nodes","scope":"Cluster","responseKind":{"kind":"Node"}}]}]}]}
        },
        .{ .path = "/apis", .reply =
        \\{"kind":"APIGroupDiscoveryList","items":[{"metadata":{"name":"apps"},"versions":[{"version":"v2","freshness":"Stale"},{"version":"v1","resources":[{"resource":"deployments","scope":"Namespaced","responseKind":{"kind":"Deployment"}}]}]}]}
        },
    } };
    const d = DiscoveryClient.init(fake.rest(testing.allocator));
    var cat = try d.serverPreferredResources();
    defer cat.deinit();
    try testing.expectEqual(2, cat.entries.len);
    try testing.expectEqual(1, cat.failures.len);
    try testing.expectEqual(error.StaleDiscovery, cat.failures[0].reason);
    try testing.expectEqualStrings("v1", (try cat.byResource(.{ .group = "apps", .version = "", .resource = "deployments" })).version);
    try fake.verify();
}

test "version, legacy discovery and OpenAPI documents" {
    var fake: Fake = .{ .script = &.{
        .{ .path = "/version", .reply =
        \\{"major":"1","minor":"38","gitVersion":"v1.38.0"}
        },
        .{ .path = "/apis", .reply = "{\"groups\":[]}" },
        .{ .path = "/api/v1", .reply = sample_list },
        .{ .path = "/openapi/v2", .reply = "{\"swagger\":\"2.0\"}" },
        .{ .path = "/openapi/v3", .reply = "{\"paths\":{}}" },
        .{ .path = "/openapi/v3/api/v1?hash=a", .reply = "{\"openapi\":\"3.0.0\"}" },
    } };
    const d = DiscoveryClient.init(fake.rest(testing.allocator));
    const version = try d.serverVersion();
    defer version.deinit();
    try testing.expectEqualStrings("v1.38.0", version.value.gitVersion);
    const groups = try d.serverGroups();
    defer groups.deinit();
    try testing.expectEqual(0, groups.value.groups.?.len);
    const resources = try d.serverResources(.{ .version = "v1" });
    defer resources.deinit();
    try testing.expectEqual(2, resources.value.resources.?.len);
    const v2 = try d.openApiV2();
    defer v2.deinit();
    try testing.expectEqualStrings("2.0", m.string(v2.value, "swagger").?);
    const v3 = try d.openApiV3();
    defer v3.deinit();
    try testing.expect(m.field(v3.value, "paths") != null);
    const schema = try d.openApiV3Schema("/openapi/v3/api/v1?hash=a");
    defer schema.deinit();
    try testing.expectEqualStrings("3.0.0", m.string(schema.value, "openapi").?);
    try testing.expectError(error.InvalidPath, d.openApiV3Schema("https://external.invalid"));
    try testing.expectError(error.InvalidGroupVersion, d.serverResources(.{ .version = ".." }));
    try fake.verify();
}

test "ambiguous mappings are rejected and exact resource names retain scope" {
    var snapshot = try Catalog.parse(testing.allocator,
        \\{"groupVersion":"example.io/v1","resources":[
        \\{"name":"widgets","kind":"Widget","namespaced":true,"shortNames":["w"]},
        \\{"name":"morewidgets","kind":"Widget","namespaced":false,"shortNames":["w"]}]}
    );
    defer snapshot.deinit();
    const gv = try m.GroupVersion.parse("example.io/v1");
    try testing.expectError(error.AmbiguousKind, snapshot.byKind(gv.withKind("Widget")));
    try testing.expectError(error.AmbiguousShortName, snapshot.byResource(gv.withResource("w")));
    try testing.expectError(error.NoMatch, snapshot.byResource(gv.withResource("unknown")));
    try testing.expect(!(try snapshot.byResource(gv.withResource("morewidgets"))).namespaced);
    try testing.expect(!snapshot.entries[0].supports("delete"));
    try testing.expect(!snapshot.entries[0].hasCategory("all"));
}

test "legacy preferred resources exclude nonpreferred versions and discard malformed partial lists" {
    var fake: Fake = .{ .script = &.{
        .{ .path = "/api", .reply =
        \\{"versions":["v1","v2"]}
        },
        .{ .path = "/api/v1", .reply = sample_list },
        .{ .path = "/apis", .reply =
        \\{"groups":[{"name":"x.io","versions":[{"version":"v1"},{"version":"v2"}],"preferredVersion":{"version":"v2"}}]}
        },
        .{ .path = "/apis/x.io/v2", .reply =
        \\{"groupVersion":"x.io/v2","resources":[{"name":"valid","kind":"Valid","namespaced":true},{"name":"incomplete","kind":"Incomplete"}]}
        },
    } };
    const d = DiscoveryClient.init(fake.rest(testing.allocator));
    var snapshot = try d.serverPreferredResources();
    defer snapshot.deinit();
    try testing.expectEqual(1, snapshot.entries.len);
    try testing.expectEqualStrings("pods", snapshot.entries[0].resource.plural);
    try testing.expectEqual(1, snapshot.failures.len);
    try testing.expectEqualStrings("v2", snapshot.failures[0].gv.version);
    try testing.expectEqual(error.InvalidDiscovery, snapshot.failures[0].reason);
    try fake.verify();
}

test "invalid roots and mismatched group versions reject discovery without bad paths" {
    var fake: Fake = .{ .script = &.{
        .{ .path = "/apis", .reply = "{}" },
        .{ .path = "/apis/apps/v1", .reply = sample_list },
        .{ .path = "/api", .reply =
        \\{"kind":"APIGroupDiscoveryList","items":[{"metadata":{"name":"wrong.io"},"versions":[]}]}
        },
        .{ .path = "/api", .reply =
        \\{"kind":"APIGroupDiscoveryList","items":[{"metadata":{},"versions":[{"version":"v1","resources":[{"resource":"nodes","scope":"invalid","responseKind":{"kind":"Node"}}]}]}]}
        },
    } };
    const d = DiscoveryClient.init(fake.rest(testing.allocator));
    try testing.expectError(error.InvalidDiscovery, d.serverGroups());
    try testing.expectError(error.MismatchedGroupVersion, d.serverResources(.{ .version = "v1", .group = "apps" }));
    try testing.expectError(error.InvalidDiscovery, d.discover());
    try testing.expectError(error.InvalidDiscovery, d.discover());
    try testing.expectError(error.InvalidGroupVersion, d.serverResources(.{ .version = "v1", .group = "a/b" }));
    try testing.expectError(error.InvalidPath, d.openApiV3Schema("/openapi/v3/../api"));
    try testing.expectError(error.InvalidPath, d.openApiV3Schema("/openapi/v3/%2f"));
    try fake.verify();
}
