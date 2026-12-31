//! Trusted kubeconfig and projected service account credentials.
//! Never load untrusted kubeconfigs. A server can receive credentials selected
//! from another file by name. Exec/auth-provider plugins are always rejected.

const std = @import("std");
const yaml = @import("yaml");
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Io = std.Io;
const testing = std.testing;
const Bytes = []const u8;
const max_config_bytes = 4 << 20;

/// Immutable view. Slices must outlive all clients made with this configuration.
pub const Config = struct {
    server: Bytes,
    token: ?Bytes = null,
    token_file: ?Bytes = null,
    ca_pem: ?Bytes = null,
    namespace: Bytes = "default",
    max_response_bytes: usize = 32 << 20,
    /// Zero QPS disables throttling. Burst must be positive when enabled.
    qps: u32 = 0,
    burst: u32 = 10,
    /// End-to-end timeout including dialing, body and headers. Null disables the timer.
    timeout_ms: ?u32 = 30_000,
    accept: Bytes = "application/json",
    user_agent: Bytes = "kube-zig",
    impersonate_user: ?Bytes = null,
    impersonate_groups: []const Bytes = &.{},
};

/// An owning result. Free once, after deinitializing all clients using value.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    value: Config,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Options = struct {
    /// A single explicit path replaces KUBECONFIG and the default file.
    path: ?Bytes = null,
    context: ?Bytes = null,
    namespace: ?Bytes = null,
    /// Allows selected entries to read paths outside the kubeconfig.
    allow_file_references: bool = false,
};

const Entry = struct {
    origin: Bytes,
    value: yaml.Value,
};

const Map = std.StringHashMapUnmanaged(Entry);

fn string(v: yaml.Value, key: Bytes) !?Bytes {
    const item = v.get(key) orelse return null;
    if (item == .null) return null;
    if (item != .string) return error.InvalidKubeconfig;
    if (item.string.len == 0) return null;
    return item.string;
}

fn required(v: yaml.Value, key: Bytes) !Bytes {
    return try string(v, key) orelse error.InvalidKubeconfig;
}

fn uniqueMap(v: yaml.Value) !void {
    if (v != .map or v.map.len > 128) return error.InvalidKubeconfig;
    for (v.map, 0..) |entry, i| {
        if (entry.key != .string) return error.InvalidKubeconfig;
        for (v.map[0..i]) |other| {
            if (std.mem.eql(u8, entry.key.string, other.key.string)) return error.DuplicateField;
        }
    }
}

const Merge = struct {
    current: ?Bytes = null,
    clusters: Map = .empty,
    users: Map = .empty,
    contexts: Map = .empty,

    fn add(self: *Merge, a: Allocator, path: Bytes, data: Bytes) !void {
        if (data.len > max_config_bytes) return error.StreamTooLong;
        const doc = try yaml.parse(a, data, .{ .max_depth = 32, .max_alias_nodes = 0, .merge_keys = false });
        try uniqueMap(doc);
        if (try string(doc, "kind")) |kind| if (!std.mem.eql(u8, kind, "Config")) return error.InvalidKubeconfig;
        if (try string(doc, "apiVersion")) |api| if (!std.mem.eql(u8, api, "v1")) return error.InvalidKubeconfig;
        if (self.current == null) self.current = try string(doc, "current-context");
        inline for (.{ "clusters", "contexts", "users" }, .{ "cluster", "context", "user" }) |plural, singular| {
            if (doc.get(plural)) |items| {
                if (items != .null) {
                    if (items != .seq) return error.InvalidKubeconfig;
                    for (items.seq) |item| {
                        try uniqueMap(item);
                        const name = try required(item, "name");
                        const obj = item.get(singular) orelse return error.InvalidKubeconfig;
                        try uniqueMap(obj);
                        const entry = try @field(self, plural).getOrPut(a, name);
                        if (!entry.found_existing) entry.value_ptr.* = .{ .origin = path, .value = obj };
                    }
                }
            }
        }
    }

    fn file(self: *Merge, a: Allocator, io: Io, path: Bytes) !void {
        const data = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_config_bytes));
        return self.add(a, try a.dupe(u8, path), data);
    }

    fn select(self: Merge, a: Allocator, io: Io, opts: Options) !Config {
        const context = opts.context orelse self.current orelse return error.NoCurrentContext;
        const ctx = (self.contexts.get(context) orelse return error.UnknownContext).value;
        const cluster = self.clusters.get(try required(ctx, "cluster")) orelse return error.UnknownCluster;
        const c = cluster.value;
        if (c.get("insecure-skip-tls-verify")) |skip| {
            if (skip != .bool or skip.bool) return error.InsecureTls;
        }
        if (c.get("proxy-url") != null or c.get("tls-server-name") != null) return error.UnsupportedTransport;
        var result: Config = .{
            .server = try required(c, "server"),
            .namespace = if (opts.namespace) |ns| try a.dupe(u8, ns) else try string(ctx, "namespace") orelse "default",
        };
        if (try string(c, "certificate-authority-data")) |ca| {
            const decoder = std.base64.standard.decoderWithIgnore(" \n\r\t");
            const buf = try a.alloc(u8, ca.len);
            result.ca_pem = buf[0..try decoder.decode(buf, ca)];
        } else if (try string(c, "certificate-authority")) |ca| {
            const path = try reference(a, cluster.origin, ca, opts);
            result.ca_pem = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_config_bytes));
        }
        if (try string(ctx, "user")) |name| {
            const user = self.users.get(name) orelse return error.UnknownUser;
            const u = user.value;
            if (u.get("exec") != null) return error.ExecDisabled;
            for ([_]Bytes{ "auth-provider", "client-key", "client-key-data", "client-certificate", "client-certificate-data", "username", "password", "as-uid", "as-user-extra" }) |key| {
                if (u.get(key) != null) return error.UnsupportedAuthentication;
            }
            result.token = try string(u, "token");
            if (try string(u, "tokenFile")) |path| {
                result.token_file = try reference(a, user.origin, path, opts);
            }
            result.impersonate_user = try string(u, "as");
            if (u.get("as-groups")) |groups| {
                if (groups != .seq) return error.InvalidKubeconfig;
                const names = try a.alloc(Bytes, groups.seq.len);
                for (groups.seq, names) |group, *slot| {
                    if (group != .string) return error.InvalidKubeconfig;
                    slot.* = group.string;
                }
                result.impersonate_groups = names;
            }
        }
        return result;
    }
};

fn reference(a: Allocator, origin: Bytes, path: Bytes, opts: Options) !Bytes {
    if (!opts.allow_file_references) return error.FileReferenceDisabled;
    if (std.fs.path.isAbsolute(path)) return path;
    const base = std.fs.path.dirname(origin) orelse return path;
    return std.fs.path.join(a, &.{ base, path });
}

/// Load an explicit path, the platform-delimited KUBECONFIG list or ~/.kube/config.
/// Earlier files win by name. An explicit missing file is an error.
pub fn load(allocator: Allocator, io: Io, env: *const Env, opts: Options) !Loaded {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var merge: Merge = .{};
    const configured_paths: Bytes = env.get("KUBECONFIG") orelse "";
    if (opts.path) |path| {
        try merge.file(a, io, path);
    } else if (configured_paths.len > 0) {
        var paths = std.mem.tokenizeScalar(u8, configured_paths, std.fs.path.delimiter);
        while (paths.next()) |path| merge.file(a, io, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    } else {
        const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return error.MissingHome;
        if (home.len == 0) return error.MissingHome;
        const path = try std.fs.path.join(a, &.{ home, ".kube", "config" });
        try merge.file(a, io, path);
    }

    const config = try merge.select(a, io, opts);
    return .{ .arena = arena, .value = config };
}

/// Parse a single YAML or JSON document. The result owns all backing storage.
/// Relative file references, if enabled, resolve against opts.path's directory.
pub fn parse(allocator: Allocator, io: Io, source: Bytes, opts: Options) !Loaded {
    if (source.len > max_config_bytes) return error.StreamTooLong;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var merge: Merge = .{};
    try merge.add(a, opts.path orelse "", try a.dupe(u8, source));
    const config = try merge.select(a, io, opts);
    return .{ .arena = arena, .value = config };
}

/// Read the pod's service account mount. Its token file is re-read per request.
pub fn inCluster(allocator: Allocator, io: Io, env: *const Env) !Loaded {
    return inClusterAt(allocator, io, env, "/var/run/secrets/kubernetes.io/serviceaccount");
}

/// Like inCluster, with an explicit projected service account directory.
pub fn inClusterAt(allocator: Allocator, io: Io, env: *const Env, mount: Bytes) !Loaded {
    const host = env.get("KUBERNETES_SERVICE_HOST") orelse return error.NotInCluster;
    const port = std.fmt.parseInt(u16, env.get("KUBERNETES_SERVICE_PORT") orelse return error.NotInCluster, 10) catch return error.InvalidPort;
    if (port == 0) return error.InvalidPort;
    try Io.net.HostName.validate(host);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var dir = try Io.Dir.cwd().openDir(io, mount, .{});
    defer dir.close(io);
    const ca = try dir.readFileAlloc(io, "ca.crt", a, .limited(max_config_bytes));
    const ns = std.mem.trim(u8, try dir.readFileAlloc(io, "namespace", a, .limited(256)), " \r\n\t");
    if (ns.len == 0) return error.InvalidNamespace;
    const config: Config = .{
        .server = try std.fmt.allocPrint(a, "https://{s}:{d}", .{ host, port }),
        .namespace = ns,
        .token_file = try std.fs.path.join(a, &.{ mount, "token" }),
        .ca_pem = ca,
    };
    return .{ .arena = arena, .value = config };
}

const sample =
    \\apiVersion: v1
    \\kind: Config
    \\current-context: primary
    \\contexts:
    \\- name: primary
    \\  context: {cluster: local, user: me, namespace: demo}
    \\- name: alternate
    \\  context: {cluster: local, user: plugin}
    \\clusters:
    \\- name: local
    \\  cluster: {server: "https://test.example", certificate-authority-data: "Y2E="}
    \\users:
    \\- name: me
    \\  user: {token: sample, as: worker, as-groups: [first, second]}
    \\- name: plugin
    \\  user: {exec: {command: forbidden}}
;

fn parseAndCheck(a: Allocator) !void {
    var config = try parse(a, testing.io, sample, .{});
    defer config.deinit();
    try testing.expectEqualStrings("https://test.example", config.value.server);
    try testing.expectEqualStrings("demo", config.value.namespace);
    try testing.expectEqualStrings("sample", config.value.token.?);
    try testing.expectEqualStrings("ca", config.value.ca_pem.?);
    try testing.expectEqualStrings("second", config.value.impersonate_groups[1]);
}

test "kubeconfig value ownership, selected context and allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, parseAndCheck, .{});
    try testing.expectError(error.ExecDisabled, parse(testing.allocator, testing.io, sample, .{ .context = "alternate" }));
    try testing.expectError(error.UnknownContext, parse(testing.allocator, testing.io, sample, .{ .context = "missing" }));
    try testing.expectError(error.DuplicateField, parse(testing.allocator, testing.io, "kind: Config\nkind: Config", .{}));
}

test "kubeconfig JSON, file opt-in and origin-relative resolution" {
    const source =
        \\{"contexts":[{"name":"prod","context":{"cluster":"c","user":"u"}}],
        \\"clusters":[{"name":"c","cluster":{"server":"https://example.org"}}],
        \\"users":[{"name":"u","user":{"tokenFile":"auth"}}]}
    ;
    try testing.expectError(error.FileReferenceDisabled, parse(testing.allocator, testing.io, source, .{ .context = "prod" }));
    var config = try parse(testing.allocator, testing.io, source, .{ .context = "prod", .allow_file_references = true, .path = "here/config" });
    defer config.deinit();
    try testing.expectEqualStrings("here" ++ std.fs.path.sep_str ++ "auth", config.value.token_file.?);
}

test "KUBECONFIG merges first-wins across files and inCluster uses the projected volume" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "first", .data = "users: [{name: me, user: {token: earlier}}]" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second", .data = sample });
    try tmp.dir.writeFile(io, .{ .sub_path = "ca.crt", .data = "certificate" });
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace", .data = "example\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const paths = try std.fmt.allocPrint(a, "{s}{c}first{c}{s}{c}second", .{ root, std.fs.path.sep, std.fs.path.delimiter, root, std.fs.path.sep });
    defer a.free(paths);
    var env = Env.init(a);
    defer env.deinit();
    try env.put("KUBECONFIG", paths);
    var merged = try load(a, io, &env, .{ .namespace = "override" });
    defer merged.deinit();
    try testing.expectEqualStrings("earlier", merged.value.token.?);
    try testing.expectEqualStrings("override", merged.value.namespace);
    try testing.expectError(error.NotInCluster, inCluster(a, io, &env));
    try env.put("KUBERNETES_SERVICE_HOST", "10.0.0.1");
    try env.put("KUBERNETES_SERVICE_PORT", "443");
    var incluster = try inClusterAt(a, io, &env, root);
    defer incluster.deinit();
    try testing.expectEqualStrings("https://10.0.0.1:443", incluster.value.server);
    try testing.expectEqualStrings("example", incluster.value.namespace);
    try testing.expectEqualStrings("certificate", incluster.value.ca_pem.?);
    try testing.expect(std.mem.endsWith(u8, incluster.value.token_file.?, "token"));
}

test "default kubeconfig home, explicit file precedence and relative trust roots" {
    const a = testing.allocator;
    const io = testing.io;
    var env = Env.init(a);
    defer env.deinit();
    try testing.expectError(error.MissingHome, load(a, io, &env, .{}));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = try tmp.dir.createDirPathOpen(io, ".kube", .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "root.pem", .data = "example CA" });
    try dir.writeFile(io, .{ .sub_path = "config", .data =
        \\current-context: demo
        \\contexts: [{name: demo, context: {cluster: local}}]
        \\clusters: [{name: local, cluster: {server: "https://cluster.example", certificate-authority: "root.pem", insecure-skip-tls-verify: false}}]
    });
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);
    try env.put("USERPROFILE", home);
    try testing.expectError(error.FileReferenceDisabled, load(a, io, &env, .{}));
    var from_home = try load(a, io, &env, .{ .allow_file_references = true });
    defer from_home.deinit();
    try testing.expectEqualStrings("example CA", from_home.value.ca_pem.?);
    try testing.expectEqualStrings("default", from_home.value.namespace);
    const path = try dir.realPathFileAlloc(io, "config", a);
    defer a.free(path);
    const missing = try std.fs.path.join(a, &.{ home, "missing" });
    defer a.free(missing);
    try env.put("KUBECONFIG", missing);
    try testing.expectError(error.NoCurrentContext, load(a, io, &env, .{}));
    try testing.expectError(error.FileNotFound, load(a, io, &env, .{ .path = missing }));
    var explicit = try load(a, io, &env, .{ .path = path, .allow_file_references = true });
    defer explicit.deinit();
    try testing.expectEqualStrings("https://cluster.example", explicit.value.server);
}

test "configuration fails closed for unsupported authentication and transport options" {
    const a = testing.allocator;
    const io = testing.io;
    const base = "current-context: d\ncontexts: [{name: d, context: {cluster: c, user: u}}]\n";
    const cluster = "clusters: [{name: c, cluster: {server: 'https://cluster.example'}}]\n";
    try testing.expectError(error.UnknownCluster, parse(a, io, base, .{}));
    try testing.expectError(error.UnknownUser, parse(a, io, base ++ cluster, .{}));
    inline for (.{ "auth-provider: {}", "client-key: ignored", "password: ignored", "as-uid: ignored" }) |field| {
        try testing.expectError(error.UnsupportedAuthentication, parse(a, io, base ++ cluster ++ "users: [{name: u, user: {" ++ field ++ "}}]", .{}));
    }
    try testing.expectError(error.InsecureTls, parse(a, io, base ++ "clusters: [{name: c, cluster: {insecure-skip-tls-verify: true}}]", .{}));
    try testing.expectError(error.UnsupportedTransport, parse(a, io, base ++ "clusters: [{name: c, cluster: {proxy-url: 'https://proxy.example'}}]", .{}));
    for ([_]Bytes{ "kind: Pod", "apiVersion: v2", "contexts: {}", "users: [{name: u}]", "current-context: 1", "clusters: [{name: c, cluster: []}]", base ++ cluster ++ "users: [{name: u, user: {as-groups: [123]}}]" }) |doc| {
        try testing.expectError(error.InvalidKubeconfig, parse(a, io, doc, .{}));
    }
    var env = Env.init(a);
    defer env.deinit();
    try env.put("KUBERNETES_SERVICE_HOST", "10.0.0.1");
    for ([_]Bytes{ "0", "65536", "none" }) |port| {
        try env.put("KUBERNETES_SERVICE_PORT", port);
        try testing.expectError(error.InvalidPort, inCluster(a, io, &env));
    }
}
