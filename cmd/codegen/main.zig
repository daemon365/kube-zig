//! Offline generator for the Kubernetes Swagger 2.0 snapshot.

const std = @import("std");
const Str = []const u8;
const proto = @import("proto.zig");
const Value = std.json.Value;
const Map = std.json.ArrayHashMap;
const id = std.zig.fmtId;
const quote = std.zig.fmtString;

const Gvk = struct {
    group: Str,
    kind: Str,
    version: Str,

    fn eql(a: Gvk, b: Gvk) bool {
        return eq(a.group, b.group) and eq(a.version, b.version) and eq(a.kind, b.kind);
    }
};

const Definition = struct {
    type: ?Str = null,
    format: ?Str = null,
    properties: Map(Value) = .{},
    required: []const Str = &.{},
    @"x-kubernetes-group-version-kind": []const Gvk = &.{},
};

const Operation = struct {
    @"x-kubernetes-group-version-kind": ?Gvk = null,
};

const Path = struct { get: ?Operation = null, post: ?Operation = null };
const Swagger = struct { swagger: Str, definitions: Map(Definition), paths: Map(Path) };
const Route = struct { gvk: Gvk, plural: Str, namespaced: bool, list_kind: ?Str = null };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

// A namespaced resource can also have an all-namespaces list route.
// Never let that second route downgrade its scope.

fn collection(path: Str, op: Operation) ?Route {
    const key = op.@"x-kubernetes-group-version-kind" orelse return null;
    var it = std.mem.splitScalar(u8, path, '/');
    if (!eq(it.next() orelse return null, "")) return null;
    const prefix = it.next() orelse return null;
    if (eq(prefix, "apis")) {
        if (!eq(it.next() orelse return null, key.group)) return null;
    } else if (!eq(prefix, "api") or key.group.len != 0) return null;
    if (!eq(it.next() orelse return null, key.version)) return null;
    var name = it.next() orelse return null;
    const scoped = if (it.next()) |marker| blk: {
        if (!eq(name, "namespaces") or !eq(marker, "{namespace}")) return null;
        name = it.next() orelse return null;
        if (it.next() != null) return null;
        break :blk true;
    } else false;
    if (name.len == 0 or name[0] == '{') return null;
    return .{ .gvk = key, .plural = name, .namespaced = scoped };
}

fn sortedKeys(arena: std.mem.Allocator, map: anytype) ![]Str {
    const keys = try arena.dupe(Str, map.keys());
    std.mem.sort(Str, keys, {}, struct {
        fn lt(_: void, a: Str, b: Str) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return keys;
}

fn routeFor(routes: []Route, key: Gvk) ?*Route {
    for (routes) |*r| if (r.gvk.eql(key)) return r;
    return null;
}

fn collectRoutes(arena: std.mem.Allocator, spec: Swagger) ![]Route {
    var routes: std.ArrayList(Route) = .empty;
    for (try sortedKeys(arena, spec.paths.map)) |key| {
        const path = spec.paths.map.get(key).?;
        for ([_]?Operation{ path.get, path.post }) |maybe| {
            const route = collection(key, maybe orelse continue) orelse continue;
            if (routeFor(routes.items, route.gvk)) |old| {
                if (!eq(route.plural, old.plural)) return error.AmbiguousResource;
                old.namespaced = old.namespaced or route.namespaced;
            } else try routes.append(arena, route);
        }
    }
    for (spec.definitions.map.values()) |def| {
        for (def.@"x-kubernetes-group-version-kind") |list| {
            if (!std.mem.endsWith(u8, list.kind, "List")) continue;
            var key = list;
            key.kind = list.kind[0 .. list.kind.len - 4];
            if (routeFor(routes.items, key)) |r| r.list_kind = list.kind;
        }
    }
    return routes.items;
}

const Name = struct {
    group: Str,
    version: Str,
    kind: Str,

    fn split(key: Str) !Name {
        var it = std.mem.splitBackwardsScalar(u8, key, '.');
        const kind = it.next() orelse return error.InvalidDefinition;
        const version = it.next() orelse return error.InvalidDefinition;
        const group = it.next() orelse return error.InvalidDefinition;
        // Quantity, IntOrString, RawExtension and Info have no version suffix.
        if (version.len < 2 or version[0] != 'v' or !std.ascii.isDigit(version[1]))
            return .{ .group = "machinery", .version = "common", .kind = kind };
        return .{ .group = group, .version = version, .kind = kind };
    }
};

const Emitter = struct {
    arena: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    spec: Swagger,
    messages: proto.Messages,

    fn write(self: *Emitter, bytes: Str) !void {
        try self.out.appendSlice(self.arena, bytes);
    }

    fn print(self: *Emitter, comptime fmt: Str, args: anytype) !void {
        try self.out.print(self.arena, fmt, args);
    }

    fn scalar(self: *Emitter, t: ?Str, format: ?Str) !void {
        const name = t orelse return self.write("std.json.Value");
        const fmt = format orelse "";
        if (eq(name, "string")) return self.write(if (eq(fmt, "int-or-string")) "std.json.Value" else "[]const u8");
        if (eq(name, "integer")) return self.write(if (eq(fmt, "int32")) "i32" else "i64");
        if (eq(name, "boolean")) return self.write("bool");
        if (eq(name, "number")) return self.write("f64");
        if (eq(name, "object")) return self.write("std.json.Value");
        return error.InvalidType;
    }

    fn string(v: ?Value) !?Str {
        const val = v orelse return null;
        return if (val == .string) val.string else error.InvalidProperty;
    }

    fn fieldType(self: *Emitter, owner: Str, schema: Value, depth: usize) !void {
        if (schema != .object or depth > 64) return error.InvalidProperty;
        const props = schema.object;
        if (try string(props.get("$ref"))) |ref| {
            const prefix = "#/definitions/";
            if (!std.mem.startsWith(u8, ref, prefix)) return error.UnsupportedReference;
            const target = ref[prefix.len..];
            if (!self.spec.definitions.map.contains(target)) return error.UnknownDefinition;
            if (depth == 0 and eq(target, owner)) try self.write("*const ");
            return self.print("models.{f}", .{id(target)});
        }

        const t = try string(props.get("type"));
        if (eq(t orelse "", "array")) {
            try self.write("[]const ");
            return self.fieldType(owner, props.get("items") orelse return error.InvalidProperty, depth + 1);
        }
        if (props.get("additionalProperties")) |inner| {
            try self.write("std.json.ArrayHashMap(");
            try self.fieldType(owner, inner, depth + 1);
            return self.write(")");
        }
        return self.scalar(t, try string(props.get("format")));
    }

    fn emitProtos(self: *Emitter) !void {
        try self.write("/// Protobuf message fields indexed by the equivalent Swagger definition name.\npub const protobuf = struct {\n");
        for (try sortedKeys(self.arena, self.messages)) |key| {
            const fields = self.messages.get(key).?.items;
            try self.print("    pub const {f} = [_]ProtoField{{", .{id(key)});
            if (fields.len != 0) try self.write("\n");
            for (fields) |field| {
                try self.print("        .{{ .name = \"{f}\", .number = {d}, .declaration = \"{f}\" }},\n", .{ quote(field.name), field.number, quote(field.declaration) });
            }
            if (fields.len != 0) try self.write("    ");
            try self.write("};\n");
        }
        try self.write("};\n");
    }

    fn emitModel(self: *Emitter, key: Str, routes: []Route) !void {
        const def = self.spec.definitions.map.get(key).?;
        try self.print("    pub const {f} = ", .{id(key)});
        if (def.properties.map.count() == 0) {
            try self.scalar(def.type, def.format);
            return self.write(";\n");
        }
        try self.write("struct {\n");
        for (try sortedKeys(self.arena, def.properties.map)) |name| {
            try self.print("        {f}: ?", .{std.zig.fmtIdP(name)});
            try self.fieldType(key, def.properties.map.get(name).?, 0);
            try self.write(" = null,\n");
        }
        try self.write("\n        pub const required_fields: []const []const u8 = &.{");
        if (def.required.len > 1) try self.write(" ");
        for (def.required, 0..) |required, i| {
            if (i != 0) try self.write(", ");
            try self.print("\"{f}\"", .{quote(required)});
        }
        if (def.required.len > 1) try self.write(" ");
        try self.write("};\n");
        if (self.messages.contains(key)) try self.print("        pub const protobuf_fields = &protobuf.{f};\n", .{id(key)});
        for (def.@"x-kubernetes-group-version-kind") |gvk| {
            const r = routeFor(routes, gvk) orelse continue;
            try self.print("        pub const resource: Resource = .{{ .group = \"{f}\", .version = \"{f}\", .kind = \"{f}\", .plural = \"{f}\", .namespaced = {}, .list_kind = ", .{ quote(gvk.group), quote(gvk.version), quote(gvk.kind), quote(r.plural), r.namespaced });
            if (r.list_kind) |list| try self.print("\"{f}\"", .{quote(list)}) else try self.write("null");
            try self.write(" };\n");
            break;
        }
        try self.write("    };\n");
    }

    fn emitAliases(self: *Emitter, keys: []Str, routes: []Route) !void {
        var groups: std.array_hash_map.String(std.array_hash_map.String(void)) = .empty;
        var shortcuts: std.array_hash_map.String(Str) = .empty;
        try self.write("\npub const resources = [_]Resource{\n");
        for (keys) |key| {
            const n = try Name.split(key);
            const entry = try groups.getOrPut(self.arena, n.group);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.put(self.arena, n.version, {});
            const def = self.spec.definitions.map.get(key).?;
            for (def.@"x-kubernetes-group-version-kind") |gvk| {
                if (routeFor(routes, gvk) == null) continue;
                try self.print("    models.{f}.resource,\n", .{id(key)});
                if (eq(n.version, "v1") and !shortcuts.contains(n.kind)) try shortcuts.put(self.arena, n.kind, key);
                break;
            }
        }
        try self.write("};\n");
        for (groups.keys(), groups.values()) |group, versions| {
            try self.print("\npub const {f} = struct {{\n", .{id(group)});
            for (versions.keys()) |version| {
                try self.print("    pub const {f} = struct {{\n", .{id(version)});
                for (keys) |key| {
                    const n = try Name.split(key);
                    if (eq(n.group, group) and eq(n.version, version))
                        try self.print("        pub const {f} = models.{f};\n", .{ id(n.kind), id(key) });
                }
                try self.write("    };\n");
            }
            try self.write("};\n");
        }
        try self.write("\n");
        for (shortcuts.keys(), shortcuts.values()) |name, key| {
            const n = try Name.split(key);
            try self.print("pub const {f} = {f}.{f}.{f};\n", .{ id(name), id(n.group), id(n.version), id(n.kind) });
        }
    }
};

fn generate(arena: std.mem.Allocator, data: Str) !Str {
    return generateWithProto(arena, data, .empty);
}

fn generateWithProto(arena: std.mem.Allocator, data: Str, messages: proto.Messages) !Str {
    const spec = try std.json.parseFromSliceLeaky(Swagger, arena, data, .{ .ignore_unknown_fields = true });
    if (!eq(spec.swagger, "2.0")) return error.UnsupportedOpenApi;
    const routes = try collectRoutes(arena, spec);
    var e: Emitter = .{ .arena = arena, .spec = spec, .messages = messages };
    try e.write(@embedFile("header.txt"));
    try e.emitProtos();
    try e.write("\n/// Every Swagger definition, indexed by its unmodified name.\npub const models = struct {\n");
    const keys = try sortedKeys(arena, spec.definitions.map);
    for (keys) |key| try e.emitModel(key, routes);
    try e.write("};\n");
    try e.emitAliases(keys, routes);
    return e.out.items;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 and args.len != 4) return error.ExpectedInputAndOutputPaths;
    const dir = std.Io.Dir.cwd();
    const data = try dir.readFileAlloc(init.io, args[1], arena, .limited(64 * 1024 * 1024));
    const messages: proto.Messages = if (args.len == 4) try proto.load(arena, init.io, args[3]) else .empty;
    const output = try generateWithProto(arena, data, messages);
    try dir.writeFile(init.io, .{ .sub_path = args[2], .data = output });
}

test "collection parser distinguishes a namespace, an all-namespaces list and a subresource" {
    const expect = std.testing.expect;
    const pod: Operation = .{ .@"x-kubernetes-group-version-kind" = .{ .group = "", .version = "v1", .kind = "Pod" } };
    try expect(collection("/api/v1/namespaces/{namespace}/pods", pod).?.namespaced);
    try expect(!collection("/api/v1/namespaces", pod).?.namespaced);
    try expect(!collection("/api/v1/pods", pod).?.namespaced);
    try expect(collection("/api/v1/namespaces/{namespace}/pods/{name}/status", pod) == null);
    try expect(collection("/api/v1/watch/pods", pod) == null);
    try expect(collection("/apis/apps/v1/pods", pod) == null);
}

const minimal =
    \\{"swagger":"2.0","definitions":{"io.k8s.api.core.v1.Widget":{"type":"object","properties":{"while":{"type":"boolean"},"x-kubernetes-test":{"$ref":"#/definitions/io.k8s.api.core.v1.Widget"}}}},"paths":{}}
;

fn generateSmall(allocator: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const generated = try generate(arena.allocator(), minimal);
    try std.testing.expect(std.mem.indexOf(u8, generated, "@\"while\": ?bool") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "@\"x-kubernetes-test\": ?*const models.") != null);
}

test "schema identifiers, recursive field and allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, generateSmall, .{});
}

test "reject unsupported versions and unresolved references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnsupportedOpenApi, generate(a,
        \\{"swagger":"3.0","definitions":{},"paths":{}}
    ));
    try std.testing.expectError(error.UnknownDefinition, generate(a,
        \\{"swagger":"2.0","definitions":{"io.k8s.api.core.v1.Pod":{"properties":{"unknown":{"$ref":"#/definitions/missing"}}}},"paths":{}}
    ));
}
