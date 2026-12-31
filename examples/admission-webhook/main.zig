const std = @import("std");
const kube = @import("kube");
const hook = kube.webhook;

fn defaultReplicas(_: std.mem.Allocator, request: hook.AdmissionRequest) !hook.Decision {
    if (request.operation != .CREATE or !std.mem.eql(u8, request.kind.group, "apps") or
        !std.mem.eql(u8, request.kind.kind, "Deployment") or request.subResource.len != 0) return .{ .action = .allow };
    const spec = kube.machinery.field(request.object, "spec") orelse return .{
        .action = .{ .deny = .{ .code = 422, .message = "spec is required" } },
    };
    if (kube.machinery.field(spec, "replicas") != null) return .{ .action = .allow };
    return .{ .action = .{ .patch = &.{.{
        .op = .add,
        .path = "/spec/replicas",
        .value = .{ .integer = 2 },
    }} } };
}

pub fn main(init: std.process.Init) !void {
    const request =
        \\{"apiVersion":"admission.k8s.io/v1","kind":"AdmissionReview","request":{
        \\"operation":"CREATE","uid":"example-1","userInfo":{},"resource":{"group":"apps","version":"v1","resource":"deployments"},
        \\"kind":{"group":"apps","version":"v1","kind":"Deployment"},"object":{"spec":{}}}}
    ;
    const route: hook.Route = .{ .path = "/mutate", .handler = .{ .mutating = defaultReplicas } };
    const response = try route.handle(init.gpa, .POST, "/mutate", "application/json", request);
    defer init.gpa.free(response);
    std.debug.print("{s}\n", .{response});
}
