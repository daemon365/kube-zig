//! Define a custom resource and derive its Kubernetes structural schema.

const std = @import("std");
const api = @import("api.zig");
const yaml = @import("yaml");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Json = std.json.Stringify;

/// Kubernetes CEL validation, evaluated by the API server.
pub const Validation = struct { rule: Str, message: ?Str = null };

/// The path is relative to the root of the custom resource.
pub const PrinterColumn = struct {
    name: Str,
    jsonPath: Str,
    type: enum { string, integer, number, boolean, date },
    priority: ?i32 = null,
    description: ?Str = null,
};

pub const Scale = struct {
    specReplicasPath: Str,
    statusReplicasPath: Str,
    labelSelectorPath: ?Str = null,
};

/// Explicit plural and group prevent route guessing. All strings are comptime data.
pub const Options = struct {
    group: Str,
    version: Str,
    kind: Str,
    plural: Str,
    namespaced: bool = true,
    short_names: []const Str = &.{},
    columns: []const PrinterColumn = &.{},
    validations: []const Validation = &.{},
    scale: ?Scale = null,
};

/// A Role for namespaced types or ClusterRole for cluster types. No binding is created.
pub const Permissions = struct {
    name: Str,
    namespace: ?Str = null,
    verbs: []const Verb = &.{ .get, .list, .watch },
    write_status: bool = false,

    pub const Verb = enum { get, list, watch, create, update, patch, delete, deletecollection };
};

fn property(w: *Json, key: Str, value: anytype) Json.Error!void {
    try w.objectField(key);
    try w.write(value);
}

fn schemaBody(comptime T: type, w: *Json, comptime depth: usize) Json.Error!void {
    if (depth > 32) @compileError("recursive CRD schema or nesting greater than 32");
    switch (@typeInfo(T)) {
        .optional => |opt| try schemaBody(opt.child, w, depth + 1),
        .bool => try property(w, "type", "boolean"),
        .int => |i| {
            if (i.bits > 64 or (i.bits == 64 and i.signedness == .unsigned))
                @compileError("Kubernetes integer schemas support at most a signed 64-bit value");
            try property(w, "type", "integer");
            const narrow = i.bits < 32 or (i.bits == 32 and i.signedness == .signed);
            try property(w, "format", if (narrow) "int32" else "int64");
            if (i.signedness == .unsigned) try property(w, "minimum", 0);
            if (i.bits < 32 or i.signedness == .unsigned) {
                if (i.signedness == .signed) try property(w, "minimum", std.math.minInt(T));
                try property(w, "maximum", std.math.maxInt(T));
            }
        },
        .float => |f| {
            if (f.bits != 32 and f.bits != 64) @compileError("CRD numbers must be f32 or f64");
            try property(w, "type", "number");
            try property(w, "format", if (f.bits == 32) "float" else "double");
        },
        .@"enum" => |e| {
            if (e.mode == .nonexhaustive) @compileError("CRD enum must be exhaustive");
            try property(w, "type", "string");
            try property(w, "enum", e.field_names);
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("CRD fields must use slices instead of pointers");
            if (p.child == u8) {
                try property(w, "type", "string");
            } else {
                try property(w, "type", "array");
                try w.objectField("items");
                try w.beginObject();
                try schemaBody(p.child, w, depth + 1);
                try w.endObject();
            }
        },
        .@"struct" => |info| {
            if (info.is_tuple) @compileError("CRD structs must use named fields");
            try property(w, "type", "object");
            try w.objectField("properties");
            try w.beginObject();
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                if (attrs.@"comptime") @compileError("comptime CRD fields are unsupported");
                try w.objectField(name);
                try w.beginObject();
                try schemaBody(F, w, depth + 1);
                if (attrs.defaultValue(F)) |v| {
                    if (@typeInfo(F) != .optional or v != null) try property(w, "default", v);
                }
                if (@hasDecl(T, "kube_schema") and @hasField(@TypeOf(T.kube_schema), name)) {
                    const rules = @field(T.kube_schema, name);
                    inline for (comptime std.meta.fieldNames(@TypeOf(rules))) |key| {
                        if (comptime !validAnnotation(key)) @compileError("unsupported CRD field constraint " ++ key);
                        try property(w, key, @field(rules, key));
                    }
                }
                try w.endObject();
            }
            try w.endObject();
            var emitted = false;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                if (@typeInfo(F) != .optional and attrs.default_value_ptr == null) {
                    if (!emitted) {
                        try w.objectField("required");
                        try w.beginArray();
                        emitted = true;
                    }
                    try w.write(name);
                }
            }
            if (emitted) try w.endArray();
        },
        else => @compileError("Unsupported CRD field type " ++ @typeName(T)),
    }
}

fn validAnnotation(key: Str) bool {
    for ([_]Str{ "description", "pattern", "minLength", "maxLength", "minItems", "maxItems", "x-kubernetes-validations" }) |known| {
        if (std.mem.eql(u8, key, known)) return true;
    }
    return false;
}

/// Format a generated JSON manifest as block YAML. Free the result with a.
pub fn jsonToYaml(a: Allocator, bytes: Str) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const value = try yaml.parse(arena.allocator(), bytes, .{ .schema = .json });
    var result: std.Io.Writer.Allocating = .init(a);
    defer result.deinit();
    yaml.emit(&result.writer, value, .{}) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return result.toOwnedSlice();
}

/// Builds a typed resource compatible with the same route descriptors as built-ins.
/// Spec and Status are named-field structs. Use ?T for optional fields.
pub fn Resource(comptime opts: Options, comptime Spec: type, comptime Status: type) type {
    if (@typeInfo(Spec) != .@"struct" or @typeInfo(Status) != .@"struct")
        @compileError("custom resource spec and status must be structs");
    if (opts.group.len == 0 or opts.kind.len == 0 or opts.plural.len == 0 or opts.version.len == 0)
        @compileError("custom resource group, kind, plural and version must be nonempty");
    if (opts.scale) |scale| {
        if (!std.mem.startsWith(u8, scale.specReplicasPath, ".spec.") or !std.mem.startsWith(u8, scale.statusReplicasPath, ".status."))
            @compileError("scale replica paths must reference spec and status respectively");
    }
    return struct {
        apiVersion: Str = opts.group ++ "/" ++ opts.version,
        kind: Str = opts.kind,
        metadata: api.meta.v1.ObjectMeta = .{},
        spec: Spec,
        status: ?Status = null,

        pub const resource: api.Resource = .{
            .group = opts.group,
            .version = opts.version,
            .kind = opts.kind,
            .plural = opts.plural,
            .namespaced = opts.namespaced,
            .list_kind = opts.kind ++ "List",
        };

        const Schema = struct {
            pub fn jsonStringify(_: @This(), w: *Json) Json.Error!void {
                try w.beginObject();
                try property(w, "type", "object");
                try property(w, "required", [_]Str{"spec"});
                try w.objectField("properties");
                try w.beginObject();
                try w.objectField("spec");
                try w.beginObject();
                try schemaBody(Spec, w, 0);
                try w.endObject();
                try w.objectField("status");
                try w.beginObject();
                try schemaBody(Status, w, 0);
                try w.endObject();
                try w.endObject();
                if (opts.validations.len != 0) try property(w, "x-kubernetes-validations", opts.validations);
                try w.endObject();
            }
        };

        /// Owns a detached snapshot. Release the result with deinit.
        pub fn deepCopy(self: @This(), allocator: Allocator) !std.json.Parsed(@This()) {
            return api.deepCopy(allocator, self);
        }

        /// Return an apiextensions.k8s.io/v1 CRD. Free bytes with the same allocator.
        pub fn manifestJson(a: Allocator) ![]u8 {
            return Json.valueAlloc(a, .{
                .apiVersion = "apiextensions.k8s.io/v1",
                .kind = "CustomResourceDefinition",
                .metadata = .{ .name = opts.plural ++ "." ++ opts.group },
                .spec = .{
                    .group = opts.group,
                    .names = .{ .plural = opts.plural, .kind = opts.kind, .shortNames = opts.short_names },
                    .scope = if (opts.namespaced) "Namespaced" else "Cluster",
                    .versions = .{.{
                        .name = opts.version,
                        .served = true,
                        .storage = true,
                        .schema = .{ .openAPIV3Schema = Schema{} },
                        .subresources = .{ .status = struct {}{}, .scale = opts.scale },
                        .additionalPrinterColumns = opts.columns,
                    }},
                },
            }, .{ .emit_null_optional_fields = false });
        }

        /// Return block-style YAML. Free bytes with the same allocator.
        pub fn manifestYaml(a: Allocator) ![]u8 {
            const json = try manifestJson(a);
            defer a.free(json);
            return jsonToYaml(a, json);
        }

        /// Return narrowly scoped RBAC YAML. Status writes require explicit opt-in.
        pub fn rbacYaml(a: Allocator, permissions: Permissions) ![]u8 {
            const json = try rbacJson(a, permissions);
            defer a.free(json);
            return jsonToYaml(a, json);
        }

        /// Return the same role as JSON. Free the result with a.
        pub fn rbacJson(a: Allocator, permissions: Permissions) ![]u8 {
            if (opts.namespaced != (permissions.namespace != null)) return error.InvalidScope;
            if (permissions.name.len == 0 or permissions.verbs.len == 0 or
                (permissions.namespace != null and permissions.namespace.?.len == 0)) return error.InvalidRole;
            const Rule = struct { apiGroups: []const Str, resources: []const Str, verbs: []const Permissions.Verb };
            const rules = [_]Rule{
                .{ .apiGroups = &.{opts.group}, .resources = &.{opts.plural}, .verbs = permissions.verbs },
                .{ .apiGroups = &.{opts.group}, .resources = &.{opts.plural ++ "/status"}, .verbs = &.{ .patch, .update } },
            };
            return Json.valueAlloc(a, .{
                .apiVersion = "rbac.authorization.k8s.io/v1",
                .kind = if (opts.namespaced) "Role" else "ClusterRole",
                .metadata = .{ .name = permissions.name, .namespace = permissions.namespace },
                .rules = rules[0..@as(usize, if (permissions.write_status) 2 else 1)],
            }, .{ .emit_null_optional_fields = false });
        }
    };
}

const t = std.testing;
const Widget = Resource(.{
    .group = "example.com",
    .version = "v1",
    .kind = "Widget",
    .plural = "widgets",
    .short_names = &.{"wd"},
    .validations = &.{.{ .rule = "self.spec.replicas >= 0" }},
    .columns = &.{.{ .name = "Ready", .type = .integer, .jsonPath = ".status.ready" }},
    .scale = .{ .specReplicasPath = ".spec.replicas", .statusReplicasPath = ".status.ready" },
}, struct {
    driver: Str,
    mode: enum { automatic, manual } = .automatic,
    replicas: i32 = 1,
    enabled: bool = false,
    ports: ?[]const u16 = null,
    pub const kube_schema = .{ .driver = .{ .minLength = 1, .description = "controller name" } };
}, struct { ready: i32 = 0 });

test "schema reflects required fields, nested enum, defaults, lists, validation and subresources" {
    const bytes = try Widget.manifestYaml(t.allocator);
    defer t.allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const crd = try yaml.parse(arena.allocator(), bytes, .{});
    try t.expectEqualStrings("widgets.example.com", crd.getT(Str, "metadata.name").?);
    const version = crd.get("spec.versions[0]").?;
    try t.expect(version.getT(bool, "storage").?);
    try t.expectEqualStrings(".status.ready", version.getT(Str, "subresources.scale.statusReplicasPath").?);
    try t.expectEqualStrings("Ready", version.getT(Str, "additionalPrinterColumns[0].name").?);
    const root = version.get("schema.openAPIV3Schema").?;
    try t.expectEqualStrings("self.spec.replicas >= 0", root.getT(Str, "x-kubernetes-validations[0].rule").?);
    const spec = root.get("properties.spec").?;
    try t.expectEqualStrings("driver", spec.getT(Str, "required[0]").?);
    try t.expect(spec.get("required[1]") == null);
    try t.expectEqualStrings("controller name", spec.getT(Str, "properties.driver.description").?);
    try t.expectEqualStrings("manual", spec.getT(Str, "properties.mode.enum[1]").?);
    try t.expectEqualStrings("automatic", spec.getT(Str, "properties.mode.default").?);
    try t.expectEqual(1, spec.getT(i32, "properties.replicas.default").?);
    try t.expect(!spec.getT(bool, "properties.enabled.default").?);
    try t.expectEqual(65535, spec.getT(i32, "properties.ports.items.maximum").?);
    try t.expect(spec.get("properties.ports.default") == null);
}

test "status access and cluster-wide read permissions are opt-in" {
    try t.expectError(error.InvalidScope, Widget.rbacYaml(t.allocator, .{ .name = "read" }));
    const role = try Widget.rbacYaml(t.allocator, .{ .name = "read", .namespace = "demo" });
    defer t.allocator.free(role);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const tree = try yaml.parse(arena.allocator(), role, .{});
    try t.expectEqualStrings("Role", tree.getT(Str, "kind").?);
    try t.expectEqualStrings("demo", tree.getT(Str, "metadata.namespace").?);
    try t.expect(tree.get("rules[1]") == null);
    try t.expectEqualStrings("watch", tree.getT(Str, "rules[0].verbs[2]").?);
    const Global = Resource(.{ .group = "example.com", .version = "v1", .kind = "Pool", .plural = "pools", .namespaced = false }, struct {}, struct {});
    const cluster = try Global.rbacYaml(t.allocator, .{ .name = "operator", .write_status = true });
    defer t.allocator.free(cluster);
    const other = try yaml.parse(arena.allocator(), cluster, .{});
    try t.expectEqualStrings("ClusterRole", other.getT(Str, "kind").?);
    try t.expectEqualStrings("pools/status", other.getT(Str, "rules[1].resources[0]").?);
    try t.expect(other.get("metadata.namespace") == null);
}

fn manifestFailure(a: Allocator) !void {
    const doc = try Widget.manifestYaml(a);
    defer a.free(doc);
}

test "manifest allocation failures unwind every temporary allocation" {
    try t.checkAllAllocationFailures(t.allocator, manifestFailure, .{});
}

test "typed custom resource identity and ownership" {
    var driver = "gpu".*;
    const widget: Widget = .{ .spec = .{ .driver = &driver } };
    const owned = try widget.deepCopy(t.allocator);
    defer owned.deinit();
    driver[0] = 'X';
    try t.expectEqualStrings("example.com/v1", owned.value.apiVersion);
    try t.expectEqualStrings("gpu", owned.value.spec.driver);
    try t.expectEqualStrings("widgets", Widget.resource.plural);
}

test "cluster schemas distinguish narrow integer bounds and nested optional fields" {
    const Pool = Resource(.{
        .group = "infra.example.com",
        .version = "v1",
        .kind = "Pool",
        .plural = "pools",
        .namespaced = false,
    }, struct {
        nodes: []const struct {
            priority: i8,
            memory: u32,
            ratio: f32,
            limit: ?f64 = null,
        },
        enabled: ?bool = true,
        pub const kube_schema = .{ .nodes = .{ .minItems = 1, .maxItems = 64 } };
    }, struct {});
    const bytes = try Pool.manifestYaml(t.allocator);
    defer t.allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    const crd = try yaml.parse(arena.allocator(), bytes, .{});
    try t.expectEqualStrings("Cluster", crd.getT(Str, "spec.scope").?);
    const version = crd.get("spec.versions[0]").?;
    try t.expect(version.get("subresources.scale") == null);
    try t.expect(version.get("subresources.status") != null);
    const schema = version.get("schema.openAPIV3Schema").?;
    try t.expect(schema.get("x-kubernetes-validations") == null);
    const fields = schema.get("properties.spec.properties").?;
    try t.expect(fields.getT(bool, "enabled.default").?);
    try t.expectEqual(64, fields.getT(i32, "nodes.maxItems").?);
    const node = fields.get("nodes.items").?;
    try t.expectEqualStrings("ratio", node.getT(Str, "required[2]").?);
    try t.expect(node.get("required[3]") == null);
    try t.expectEqual(-128, node.getT(i32, "properties.priority.minimum").?);
    try t.expectEqual(127, node.getT(i32, "properties.priority.maximum").?);
    try t.expectEqualStrings("int64", node.getT(Str, "properties.memory.format").?);
    try t.expectEqual(4294967295, node.getT(i64, "properties.memory.maximum").?);
    try t.expectEqualStrings("float", node.getT(Str, "properties.ratio.format").?);
    try t.expectEqualStrings("double", node.getT(Str, "properties.limit.format").?);
}

test "RBAC rejects empty role names, empty namespaces and empty verb lists" {
    try t.expectError(error.InvalidRole, Widget.rbacJson(t.allocator, .{ .name = "", .namespace = "demo" }));
    try t.expectError(error.InvalidRole, Widget.rbacJson(t.allocator, .{ .name = "observer", .namespace = "" }));
    try t.expectError(error.InvalidRole, Widget.rbacJson(t.allocator, .{ .name = "observer", .namespace = "demo", .verbs = &.{} }));
}

fn checkRoleAllocation(a: Allocator) !void {
    const bytes = try Widget.rbacYaml(a, .{
        .name = "operator",
        .namespace = "demo",
        .verbs = &.{ .get, .patch },
        .write_status = true,
    });
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    const role = try yaml.parse(arena.allocator(), bytes, .{});
    try t.expectEqualStrings("widgets", role.getT(Str, "rules[0].resources[0]").?);
    try t.expectEqualStrings("patch", role.getT(Str, "rules[0].verbs[1]").?);
    try t.expect(role.get("rules[0].verbs[2]") == null);
    try t.expectEqualStrings("widgets/status", role.getT(Str, "rules[1].resources[0]").?);
    try t.expectEqualStrings("update", role.getT(Str, "rules[1].verbs[1]").?);
}

test "custom verbs and status permissions remain separate under allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, checkRoleAllocation, .{});
}
