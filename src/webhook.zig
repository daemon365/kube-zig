//! Admission and CRD conversion wire handlers for an embedding HTTP server.
//! Inputs are borrowed during the call. Free the returned JSON with the allocator.
//! No network listener is started. The caller must enforce TLS and request limits.

const std = @import("std");
const m = @import("machinery.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;
const t = std.testing;
const admission_version = "admission.k8s.io/v1";
const conversion_version = "apiextensions.k8s.io/v1";

pub const AdmissionRequest = struct {
    uid: Str,
    kind: m.GroupVersionKind,
    resource: m.GroupVersionResource,
    operation: enum { CREATE, UPDATE, DELETE, CONNECT },
    name: Str = "",
    namespace: Str = "",
    subResource: Str = "",
    requestKind: ?m.GroupVersionKind = null,
    requestResource: ?m.GroupVersionResource = null,
    requestSubResource: Str = "",
    userInfo: Value,
    dryRun: bool = false,
    object: Value = .null,
    oldObject: Value = .null,
    options: Value = .null,
};

pub const AdmissionResponse = struct {
    uid: Str,
    allowed: bool,
    status: ?m.Status = null,
    patchType: ?Str = null,
    patch: ?Str = null,
    warnings: ?[]const Str = null,
};

pub const AdmissionReview = struct {
    apiVersion: Str,
    kind: Str,
    request: ?AdmissionRequest = null,
    response: ?AdmissionResponse = null,
};

/// RFC 6902 operation. Use .value = .null for a present JSON null.
pub const Patch = struct {
    op: enum { add, remove, replace, move, copy, @"test" },
    path: Str,
    from: ?Str = null,
    value: ?Value = null,

    fn validate(self: Patch) !void {
        if (!pointer(self.path)) return error.InvalidPointer;
        if (self.from) |from| if (!pointer(from)) return error.InvalidPointer;
        switch (self.op) {
            .add, .replace, .@"test" => if (self.value == null) return error.MissingPatchValue,
            .copy, .move => if (self.from == null) return error.MissingPatchSource,
            .remove => {},
        }
    }

    fn pointer(s: Str) bool {
        if (s.len > 0 and s[0] != '/') return false;
        for (s, 0..) |b, i| {
            if (b == '~' and (i + 1 == s.len or (s[i + 1] != '0' and s[i + 1] != '1'))) return false;
        }
        return true;
    }
};

pub const Decision = struct {
    action: union(enum) {
        allow,
        deny: struct { code: u16 = 403, message: Str },
        patch: []const Patch,
    },
    warnings: ?[]const Str = null,
};

/// Allocator is a request-scoped arena. Do not keep any references after return.
pub const AdmissionHandler = *const fn (A, AdmissionRequest) anyerror!Decision;
pub const Converter = *const fn (A, *Value, Str) anyerror!void;

fn encode(a: A, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

fn decode(comptime T: type, arena: A, data: Str) !T {
    return std.json.parseFromSliceLeaky(T, arena, data, .{ .ignore_unknown_fields = true, .parse_numbers = false });
}

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn admit(a: A, data: Str, handler: AdmissionHandler, mutating: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const review = try decode(AdmissionReview, tmp, data);
    if (!eq(review.kind, "AdmissionReview") or !eq(review.apiVersion, admission_version) or review.response != null) return error.InvalidReview;
    const req = review.request orelse return error.MissingRequest;
    if (req.uid.len == 0 or req.kind.kind.len == 0 or req.kind.version.len == 0 or
        req.resource.resource.len == 0 or req.resource.version.len == 0 or req.userInfo != .object) return error.InvalidRequest;
    switch (req.operation) {
        .CREATE, .UPDATE => if (req.object != .object) return error.MissingObject,
        .DELETE => if (req.oldObject != .object) return error.MissingOldObject,
        .CONNECT => {},
    }

    const decision = try handler(tmp, req);
    var response: AdmissionResponse = .{
        .uid = req.uid,
        .allowed = decision.action != .deny,
        .warnings = decision.warnings,
    };
    switch (decision.action) {
        .allow => {},
        .deny => |status| {
            if (status.code < 400 or status.code >= 600) return error.InvalidStatus;
            response.status = .{ .status = "Failure", .code = status.code, .message = status.message };
        },
        .patch => |ops| {
            if (!mutating) return error.MutationForbidden;
            if (ops.len != 0) {
                for (ops) |op| try op.validate();
                const raw = try encode(tmp, ops);
                const base64 = std.base64.standard.Encoder;
                const buf = try tmp.alloc(u8, base64.calcSize(raw.len));
                response.patch = base64.encode(buf, raw);
                response.patchType = "JSONPatch";
            }
        },
    }
    return encode(a, AdmissionReview{ .kind = "AdmissionReview", .apiVersion = admission_version, .response = response });
}

/// Validating admission rejects attempts by the policy to return a patch.
pub fn validate(a: A, data: Str, handler: AdmissionHandler) ![]u8 {
    return admit(a, data, handler, false);
}

/// Mutating admission allows defaulting and injection via JSON Patch.
pub fn mutate(a: A, data: Str, handler: AdmissionHandler) ![]u8 {
    return admit(a, data, handler, true);
}

pub const ConversionRequest = struct {
    uid: Str,
    desiredAPIVersion: Str,
    objects: []Value,
};

pub const ConversionReview = struct {
    apiVersion: Str,
    kind: Str,
    request: ?ConversionRequest = null,
    response: ?struct {
        uid: Str,
        result: m.Status,
        convertedObjects: ?[]const Value = null,
    } = null,
};

const Identity = struct {
    kind: Str,
    uid: Str,
    name: Str,
    namespace: Str,

    fn read(obj: Value) !Identity {
        const meta = m.field(obj, "metadata") orelse return error.MissingMetadata;
        return .{
            .kind = m.string(obj, "kind") orelse return error.MissingKind,
            .uid = m.string(meta, "uid") orelse "",
            .name = m.string(meta, "name") orelse return error.MissingName,
            .namespace = m.string(meta, "namespace") orelse "",
        };
    }
};

fn convertObject(tmp: A, obj: *Value, desired: Str, converter: Converter) !void {
    const original = try Identity.read(obj.*);
    const version = m.string(obj.*, "apiVersion") orelse return error.MissingVersion;
    const gv = try m.GroupVersion.parse(version);
    const target = try m.GroupVersion.parse(desired);
    if (!eq(gv.group, target.group)) return error.GroupChanged;
    if (!eq(version, desired)) try converter(tmp, obj, desired);
    const updated = try Identity.read(obj.*);
    inline for (comptime std.meta.fieldNames(Identity)) |name| {
        if (!eq(@field(original, name), @field(updated, name))) return error.IdentityChanged;
    }
    try obj.object.put(tmp, "apiVersion", .{ .string = desired });
}

/// Convert each object in order. The callback changes fields in-place and the
/// framework sets apiVersion. A failed conversion returns a single failure
/// review with no partial data. OOM and cancellation propagate to the server.
pub fn convert(a: A, data: Str, converter: Converter) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const review = try decode(ConversionReview, tmp, data);
    if (!eq(review.kind, "ConversionReview") or !eq(review.apiVersion, conversion_version) or review.response != null) return error.InvalidReview;
    const req = review.request orelse return error.MissingRequest;
    const target = try m.GroupVersion.parse(req.desiredAPIVersion);
    if (req.uid.len == 0 or target.group.len == 0 or req.objects.len == 0) return error.InvalidRequest;
    for (req.objects) |*obj| {
        convertObject(tmp, obj, req.desiredAPIVersion, converter) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => return encode(a, ConversionReview{
                .apiVersion = conversion_version,
                .kind = "ConversionReview",
                .response = .{ .uid = req.uid, .result = .{ .status = "Failure", .message = "Resource conversion failed" } },
            }),
        };
    }
    return encode(a, ConversionReview{
        .apiVersion = conversion_version,
        .kind = "ConversionReview",
        .response = .{ .uid = req.uid, .result = .{ .status = "Success" }, .convertedObjects = req.objects },
    });
}

/// A route can be bound to a trusted HTTP server. Validate the body limit while
/// reading the HTTP body as well. Paths and callback code must outlive the route.
pub const Route = struct {
    path: Str,
    handler: union(enum) {
        validating: AdmissionHandler,
        mutating: AdmissionHandler,
        conversion: Converter,
    },
    max_body_bytes: usize = 4 << 20,

    pub fn handle(self: Route, a: A, method: std.http.Method, path: Str, content_type: Str, body: Str) ![]u8 {
        if (!eq(path, self.path)) return error.UnknownRoute;
        if (method != .POST) return error.InvalidMethod;
        const media = std.mem.sliceTo(content_type, ';');
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, media, " \t"), "application/json")) return error.InvalidMediaType;
        if (body.len > self.max_body_bytes) return error.StreamTooLong;
        return switch (self.handler) {
            .validating => |f| validate(a, body, f),
            .mutating => |f| mutate(a, body, f),
            .conversion => |f| convert(a, body, f),
        };
    }
};

const admission =
    \\{"kind":"AdmissionReview","apiVersion":"admission.k8s.io/v1","request":{"uid":"abc","operation":"CREATE","resource":{"resource":"pods","version":"v1"},"kind":{"kind":"Pod","version":"v1"},"userInfo":{},"dryRun":true,"object":{"metadata":{}}}}
;
const conversion =
    \\{"kind":"ConversionReview","apiVersion":"apiextensions.k8s.io/v1","request":{"uid":"xyz","desiredAPIVersion":"demo.io/v2","objects":[
    \\{"kind":"Gadget","apiVersion":"demo.io/v1","metadata":{"name":"a"},"count":123456789012345678901},
    \\{"kind":"Gadget","apiVersion":"demo.io/v1","metadata":{"name":"b"}}]}}
;

fn policy(_: A, req: AdmissionRequest) !Decision {
    if (!req.dryRun) return error.ExpectedDryRun;
    return .{ .action = .{ .deny = .{ .message = "Forbidden" } } };
}

fn patch(_: A, _: AdmissionRequest) !Decision {
    return .{ .action = .{ .patch = &.{.{ .op = .add, .path = "/metadata/labels", .value = .null }} } };
}

fn upgrade(tmp: A, obj: *Value, _: Str) !void {
    try obj.object.put(tmp, "enabled", .{ .bool = true });
}

fn badUpgrade(tmp: A, obj: *Value, _: Str) !void {
    try obj.object.put(tmp, "kind", .{ .string = "Different" });
}

fn testAdmission(a: A) !void {
    const data = try mutate(a, admission, patch);
    defer a.free(data);
    const doc = try m.decode(a, data);
    defer doc.deinit();
    const r = m.field(doc.value, "response").?;
    try t.expectEqualStrings("abc", m.string(r, "uid").?);
    try t.expect(m.field(r, "allowed").?.bool);
    try t.expectEqualStrings("JSONPatch", m.string(r, "patchType").?);
    const encoded = m.string(r, "patch").?;
    var raw: [256]u8 = undefined;
    const len = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
    try std.base64.standard.Decoder.decode(raw[0..len], encoded);
    try t.expectEqualStrings(
        \\[{"op":"add","path":"/metadata/labels","value":null}]
    , raw[0..len]);
}

test "mutation preserves explicit null, echoes uid and releases failures" {
    try t.checkAllAllocationFailures(t.allocator, testAdmission, .{});
    try t.expectError(error.MutationForbidden, validate(t.allocator, admission, patch));
    try t.expectError(error.InvalidPointer, (Patch{ .op = .remove, .path = "/~2" }).validate());
}

test "route validation, denial, malformed requests and size limits" {
    var r: Route = .{ .path = "/validate", .handler = .{ .validating = policy } };
    const data = try r.handle(t.allocator, .POST, "/validate", "application/json; charset=utf-8", admission);
    defer t.allocator.free(data);
    const doc = try m.decode(t.allocator, data);
    defer doc.deinit();
    const response = m.field(doc.value, "response").?;
    try t.expect(!m.field(response, "allowed").?.bool);
    try t.expectEqualStrings("Forbidden", m.string(m.field(response, "status").?, "message").?);
    try t.expectError(error.InvalidMethod, r.handle(t.allocator, .GET, "/validate", "application/json", admission));
    try t.expectError(error.InvalidMediaType, r.handle(t.allocator, .POST, "/validate", "text/plain", admission));
    try t.expectError(error.MissingRequest, validate(t.allocator,
        \\{"kind":"AdmissionReview","apiVersion":"admission.k8s.io/v1"}
    , policy));
    r.max_body_bytes = 10;
    try t.expectError(error.StreamTooLong, r.handle(t.allocator, .POST, "/validate", "application/json", admission));
}

fn testConversion(a: A) !void {
    const data = try convert(a, conversion, upgrade);
    defer a.free(data);
    const doc = try m.decode(a, data);
    defer doc.deinit();
    const response = m.field(doc.value, "response").?;
    try t.expectEqualStrings("xyz", m.string(response, "uid").?);
    const items = m.field(response, "convertedObjects").?.array.items;
    try t.expectEqual(2, items.len);
    try t.expectEqualStrings("123456789012345678901", m.field(items[0], "count").?.number_string);
    for (items, [_]Str{ "a", "b" }) |item, name| {
        try t.expectEqualStrings("demo.io/v2", m.string(item, "apiVersion").?);
        try t.expectEqualStrings(name, m.string(m.field(item, "metadata").?, "name").?);
        try t.expect(m.field(item, "enabled").?.bool);
    }
}

test "ordered conversion, precision, identity failure and OOM" {
    try t.checkAllAllocationFailures(t.allocator, testConversion, .{});
    const result = try convert(t.allocator, conversion, badUpgrade);
    defer t.allocator.free(result);
    const doc = try m.decode(t.allocator, result);
    defer doc.deinit();
    const response = m.field(doc.value, "response").?;
    try t.expectEqualStrings("Failure", m.string(m.field(response, "result").?, "status").?);
    try t.expect(m.field(response, "convertedObjects") == null);
}
