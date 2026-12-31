//! Generate a Zig wire type from a single apiextensions.k8s.io/v1 CRD.
//! Schema text is data. It is never evaluated, compiled or used as a path.

const std = @import("std");
const yaml = @import("yaml");
const Value = yaml.Value;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const quote = std.zig.fmtString;
const t = std.testing;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn identity(v: Value, path: Str) !Str {
    const s = v.getT(Str, path) orelse return error.MissingIdentity;
    if (s.len == 0 or s.len > 253 or s[0] == '.' or s[s.len - 1] == '.') return error.InvalidIdentity;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return error.InvalidIdentity;
    return s;
}

fn select(versions: Value, requested: ?Str) !Value {
    if (versions != .seq) return error.BadVersions;
    var selected: ?Value = null;
    for (versions.seq) |v| {
        const name = try identity(v, "name");
        const matches = if (requested) |version| eq(version, name) else v.getT(bool, "storage") orelse false;
        if (!matches) continue;
        if (selected != null) return error.AmbiguousVersion;
        selected = v;
    }
    return selected orelse error.VersionNotFound;
}

const Generator = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,
    remaining: usize = 16384,

    fn put(self: *Generator, s: Str) !void {
        try self.text.appendSlice(self.a, s);
    }

    fn typeExpr(self: *Generator, schema: Value, depth: usize) anyerror!void {
        if (depth > 32 or self.remaining == 0) return error.SchemaLimit;
        self.remaining -= 1;
        if (schema != .map) return error.InvalidSchema;
        if (schema.get("$ref") != null) return error.UnsupportedRef;
        if ((schema.getT(bool, "x-kubernetes-preserve-unknown-fields") orelse false) or
            (schema.getT(bool, "x-kubernetes-int-or-string") orelse false) or
            schema.get("oneOf") != null or schema.get("anyOf") != null or schema.get("allOf") != null)
            return self.put("std.json.Value");
        const typ = schema.getT(Str, "type") orelse return self.put("std.json.Value");
        if (eq(typ, "boolean")) return self.put("bool");
        if (eq(typ, "integer")) return self.put(if (eq(schema.getT(Str, "format") orelse "", "int32")) "i32" else "i64");
        if (eq(typ, "number")) return self.put("f64");
        if (eq(typ, "string")) {
            if (schema.get("enum")) |choices| {
                if (choices != .seq or choices.seq.len == 0) return error.InvalidEnum;
                var tags: std.StringHashMapUnmanaged(void) = .empty;
                try self.put("enum {");
                for (choices.seq) |choice| {
                    if (choice != .string or choice.string.len == 0 or std.mem.indexOfScalar(u8, choice.string, 0) != null) return error.InvalidEnum;
                    if ((try tags.getOrPut(self.a, choice.string)).found_existing) return error.InvalidEnum;
                    try self.text.print(self.a, "{f},", .{std.zig.fmtIdP(choice.string)});
                }
                return self.put("}");
            }
            return self.put("[]const u8");
        }
        if (eq(typ, "array")) {
            const items = schema.get("items") orelse return error.InvalidSchema;
            try self.put("[]const ");
            if (items.getT(bool, "nullable") orelse false) try self.put("?");
            return self.typeExpr(items, depth + 1);
        }
        if (!eq(typ, "object")) return error.InvalidSchema;
        if (schema.get("additionalProperties")) |inner| {
            if (inner == .map and schema.get("properties") == null) {
                try self.put("std.json.ArrayHashMap(");
                if (inner.getT(bool, "nullable") orelse false) try self.put("?");
                try self.typeExpr(inner, depth + 1);
                return self.put(")");
            }
            if (inner != .bool or inner.bool) return self.put("std.json.Value");
        }
        if (schema.get("properties") == null) return self.put("std.json.Value");
        try self.put("struct {");
        try self.fields(schema, depth);
        try self.put("}");
    }

    fn fields(self: *Generator, schema: Value, depth: usize) !void {
        var required: std.StringHashMapUnmanaged(void) = .empty;
        if (schema.get("required")) |names| {
            if (names != .seq) return error.InvalidSchema;
            for (names.seq) |name| {
                if (name != .string) return error.InvalidSchema;
                try required.put(self.a, name.string, {});
            }
        }

        const props = schema.get("properties") orelse return error.MissingProperties;
        if (props != .map) return error.InvalidSchema;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (props.map) |prop| {
            if (prop.key != .string or prop.key.string.len == 0 or std.mem.indexOfScalar(u8, prop.key.string, 0) != null) return error.InvalidProperty;
            const name = prop.key.string;
            if ((try seen.getOrPut(self.a, name)).found_existing) return error.DuplicateField;
            if (depth == 0) {
                if (eq(name, "apiVersion") or eq(name, "kind") or eq(name, "metadata")) continue;
                if (eq(name, "resource")) return error.ReservedField;
            }

            const must = required.contains(name);
            const nullable = prop.value.getT(bool, "nullable") orelse false;
            try self.text.print(self.a, "{f}: ", .{std.zig.fmtIdP(name)});
            if (!must or nullable) try self.put("?");
            try self.typeExpr(prop.value, depth + 1);
            try self.put(if (must) "," else " = null,");
        }
    }
};

/// Convert the storage version, or select a named version explicitly.
/// The result is a standalone Zig source buffer owned by the caller.
pub fn fromYaml(a: Allocator, source: Str, version: ?Str) ![]u8 {
    if (source.len > 8 * 1024 * 1024) return error.SchemaLimit;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const doc = try yaml.parse(temp, source, .{ .max_depth = 96, .max_alias_nodes = 0, .merge_keys = false });
    if (!eq(doc.getT(Str, "apiVersion") orelse "", "apiextensions.k8s.io/v1") or
        !eq(doc.getT(Str, "kind") orelse "", "CustomResourceDefinition")) return error.ExpectedCrd;
    const group = try identity(doc, "spec.group");
    const kind = try identity(doc, "spec.names.kind");
    const plural = try identity(doc, "spec.names.plural");
    const scope = try identity(doc, "spec.scope");
    if (!eq(scope, "Namespaced") and !eq(scope, "Cluster")) return error.InvalidScope;
    const list = if (doc.get("spec.names.listKind") != null) try identity(doc, "spec.names.listKind") else try std.fmt.allocPrint(temp, "{s}List", .{kind});
    const selected = try select(doc.get("spec.versions") orelse return error.BadVersions, version);
    const ver = try identity(selected, "name");
    const root = selected.get("schema.openAPIV3Schema") orelse return error.MissingSchema;
    if (!eq(root.getT(Str, "type") orelse "", "object")) return error.InvalidSchema;
    var g: Generator = .{ .a = temp };
    try g.text.print(temp,
        \\//! Generated CRD wire model. See docs/crd.md for projection limits.
        \\const std = @import("std");
        \\const kube = @import("kube");
        \\pub const Resource = struct {{
        \\apiVersion: []const u8 = "{f}/{f}",
        \\kind: []const u8 = "{f}",
        \\metadata: kube.api.meta.v1.ObjectMeta = .{{}},
        \\
    , .{ quote(group), quote(ver), quote(kind) });
    try g.fields(root, 0);
    try g.text.print(temp,
        \\pub const resource: kube.api.Resource = .{{
        \\.group = "{f}", .version = "{f}", .kind = "{f}",
        \\.plural = "{f}", .namespaced = {}, .list_kind = "{f}",
        \\}};
        \\}};
        \\
    , .{ quote(group), quote(ver), quote(kind), quote(plural), eq(scope, "Namespaced"), quote(list) });
    var tree = try std.zig.Ast.parse(temp, try g.text.toOwnedSliceSentinel(temp, 0), .{ .recover = false });
    defer tree.deinit(temp);
    if (tree.errors.len != 0) return error.InvalidGeneratedSource;
    return tree.renderAlloc(a);
}

const sample =
    \\apiVersion: apiextensions.k8s.io/v1
    \\kind: CustomResourceDefinition
    \\spec:
    \\  group: example.com
    \\  scope: Cluster
    \\  names: {kind: Widget, plural: widgets}
    \\  versions:
    \\    - name: v1
    \\      storage: true
    \\      served: true
    \\      schema:
    \\        openAPIV3Schema:
    \\          type: object
    \\          required: [spec]
    \\          properties:
    \\            spec:
    \\              type: object
    \\              properties:
    \\                while: {type: boolean}
    \\                ports: {type: array, items: {type: integer, format: int32}}
    \\                modes: {type: string, enum: [shared, exclusive]}
    \\                labels: {type: object, additionalProperties: {type: string}}
    \\                'x"; @compileError("injected"); //': {type: string}
;

test "quoted names remain one identifier and collection shapes survive generation" {
    const code = try fromYaml(t.allocator, sample, null);
    defer t.allocator.free(code);
    for ([_]Str{ ".namespaced = false", "spec: struct", "@\"while\": ?bool", "ports: ?[]const i32", "modes: ?enum", "std.json.ArrayHashMap([]const u8)", "@\"x\\\"; @compileError(\\\"injected\\\"); //\"" }) |needle| {
        try t.expect(std.mem.indexOf(u8, code, needle) != null);
    }

    const explicit = try fromYaml(t.allocator, sample, "v1");
    defer t.allocator.free(explicit);
    try t.expectEqualStrings(code, explicit);
}

test "version selection and invalid resource identities fail closed" {
    try t.expectError(error.VersionNotFound, fromYaml(t.allocator, sample, "v2"));
    try t.expectError(error.ExpectedCrd, fromYaml(t.allocator, "kind: Pod", null));
    try t.expectError(error.InvalidIdentity, fromYaml(t.allocator,
        \\apiVersion: apiextensions.k8s.io/v1
        \\kind: CustomResourceDefinition
        \\spec: {group: "../../escape"}
    , null));
}

const resource_prefix =
    \\apiVersion: apiextensions.k8s.io/v1
    \\kind: CustomResourceDefinition
    \\spec:
    \\  group: example.com
    \\  scope: Namespaced
    \\  names: {kind: Policy, plural: policies, listKind: PolicyCollection}
    \\  versions:
    \\
;

const version_prefix = resource_prefix ++
    \\    - name: v1
    \\      storage: true
    \\      schema:
    \\        openAPIV3Schema:
    \\          type: object
    \\
;

test "explicit version selects the requested schema independently of the storage version" {
    const input = version_prefix ++
        \\          properties: {legacy: {type: boolean}}
        \\    - name: v2
        \\      storage: false
        \\      schema:
        \\        openAPIV3Schema:
        \\          type: object
        \\          required: [budget]
        \\          properties:
        \\            metadata: {type: object}
        \\            budget: {type: integer, nullable: true}
        \\            weights: {type: array, items: {type: number, nullable: true}}
        \\            counts: {type: object, additionalProperties: {type: integer, nullable: true}}
        \\            freeform: {type: object, additionalProperties: true}
        \\            unionField: {oneOf: [{type: string}, {type: integer}]}
        \\            opaqueField: {x-kubernetes-preserve-unknown-fields: true}
        \\            scalar: {x-kubernetes-int-or-string: true}
    ;
    const storage = try fromYaml(t.allocator, input, null);
    defer t.allocator.free(storage);
    try t.expect(std.mem.indexOf(u8, storage, "legacy: ?bool") != null);
    try t.expect(std.mem.indexOf(u8, storage, "budget:") == null);

    const selected = try fromYaml(t.allocator, input, "v2");
    defer t.allocator.free(selected);
    for ([_]Str{
        ".namespaced = true",
        ".list_kind = \"PolicyCollection\"",
        "example.com/v2",
        "budget: ?i64,",
        "weights: ?[]const ?f64",
        "counts: ?std.json.ArrayHashMap(?i64)",
        "freeform: ?std.json.Value",
        "unionField: ?std.json.Value",
        "opaqueField: ?std.json.Value",
        "scalar: ?std.json.Value",
    }) |needle| {
        try t.expect(std.mem.indexOf(u8, selected, needle) != null);
    }
    try t.expectEqual(1, std.mem.count(u8, selected, "metadata:"));
}

test "invalid version selection and schema roots produce distinct errors" {
    const a = t.allocator;
    try t.expectError(error.BadVersions, fromYaml(a, resource_prefix ++ "    {}", null));
    try t.expectError(error.MissingIdentity, fromYaml(a, resource_prefix ++ "    - storage: true", null));
    try t.expectError(error.MissingSchema, fromYaml(a, resource_prefix ++ "    - {name: v1, storage: true}", null));
    try t.expectError(error.AmbiguousVersion, fromYaml(a, resource_prefix ++ "    - {name: v1, storage: true}\n    - {name: v2, storage: true}", null));
    try t.expectError(error.MissingProperties, fromYaml(a, version_prefix, null));
    try t.expectError(error.InvalidSchema, fromYaml(a, version_prefix ++ "          required: name", null));
    try t.expectError(error.InvalidSchema, fromYaml(a, version_prefix ++ "          properties: []", null));
}

test "reject malformed properties, ambiguous enums and external references" {
    const prefix = version_prefix ++ "          properties: ";
    const a = t.allocator;
    try t.expectError(error.InvalidProperty, fromYaml(a, prefix ++ "{'': {type: boolean}}", null));
    try t.expectError(error.ReservedField, fromYaml(a, prefix ++ "{resource: {type: string}}", null));
    try t.expectError(error.UnsupportedRef, fromYaml(a, prefix ++ "{spec: {$ref: 'file:///schema'}}", null));
    try t.expectError(error.InvalidSchema, fromYaml(a, prefix ++ "{spec: {type: array}}", null));
    try t.expectError(error.InvalidSchema, fromYaml(a, prefix ++ "{spec: {type: invalid}}", null));
    try t.expectError(error.InvalidEnum, fromYaml(a, prefix ++ "{spec: {type: string, enum: []}}", null));
    try t.expectError(error.InvalidEnum, fromYaml(a, prefix ++ "{spec: {type: string, enum: [a, a]}}", null));
    try t.expectError(error.InvalidEnum, fromYaml(a, prefix ++ "{spec: {type: string, enum: [a, 1]}}", null));
}

fn checkImportAllocations(a: Allocator) !void {
    const code = try fromYaml(a, sample, null);
    defer a.free(code);
    try t.expect(std.mem.indexOf(u8, code, "WidgetList") != null);
}

test "schema conversion releases parser and rendered source allocations on errors" {
    try t.checkAllAllocationFailures(t.allocator, checkImportAllocations, .{});
}
