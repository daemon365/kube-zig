const std = @import("std");
const kube = @import("kube");
const m = kube.machinery;

fn renameCount(a: std.mem.Allocator, obj: *std.json.Value, target: []const u8) !void {
    if (!std.mem.eql(u8, target, "demo.example/v2") or
        !std.mem.eql(u8, m.string(obj.*, "apiVersion") orelse "", "demo.example/v1") or
        !std.mem.eql(u8, m.string(obj.*, "kind") orelse "", "WorkerPool")) return error.UnsupportedConversion;
    const spec = obj.object.getPtr("spec") orelse return error.MissingSpec;
    if (spec.* != .object) return error.InvalidSpec;
    const count = spec.object.get("count") orelse return error.MissingCount;
    if (spec.object.contains("replicas")) return error.AmbiguousSpec;
    try spec.object.put(a, "replicas", count);
    _ = spec.object.orderedRemove("count");
}

pub fn main(init: std.process.Init) !void {
    const request =
        \\{"apiVersion":"apiextensions.k8s.io/v1","kind":"ConversionReview","request":{
        \\"uid":"example-2","desiredAPIVersion":"demo.example/v2","objects":[
        \\{"apiVersion":"demo.example/v1","kind":"WorkerPool","metadata":{"name":"pool"},"spec":{"count":3}}]}}
    ;
    const response = try kube.webhook.convert(init.gpa, request, renameCount);
    defer init.gpa.free(response);
    std.debug.print("{s}\n", .{response});
}
