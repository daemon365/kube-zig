const std = @import("std");
const kube = @import("kube");
const events = kube.events;

pub fn main(init: std.process.Init) !void {
    const collection = "/apis/events.k8s.io/v1/namespaces/demo/events";
    var backend: kube.testing.FakeClient = .{ .script = &.{
        .{ .method = .POST, .path = collection, .reply =
        \\{"metadata":{"name":"demo-event","resourceVersion":"a"}}
        },
        .{ .method = .PATCH, .path = collection ++ "/demo-event", .reply =
        \\{"metadata":{"name":"demo-event","resourceVersion":"b"}}
        },
    } };
    var recorder = try events.EventRecorder.init(init.io, backend.rest(init.gpa), .{
        .reporting_controller = "example.org/demo",
        .reporting_instance = "worker-a",
    });
    defer recorder.deinit();
    const event: events.Event = .{
        .regarding = .{ .apiVersion = "v1", .kind = "Pod", .name = "demo", .namespace = "demo", .uid = "pod-1" },
        .kind = .Warning,
        .reason = "DependencyUnavailable",
        .action = "Reconcile",
        .note = "Waiting for a dependency",
    };
    if (try recorder.record(event) != .created) return error.ExpectedEvent;
    if (try recorder.record(event) != .aggregated) return error.ExpectedSeries;
    try backend.verify();
    std.debug.print("recorded two warnings in one series\n", .{});
}
