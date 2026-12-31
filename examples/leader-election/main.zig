const std = @import("std");
const kube = @import("kube");

const Task = struct {
    count: u32 = 0,

    fn run(ctx: *anyopaque, io: std.Io) !void {
        const task: *Task = @ptrCast(@alignCast(ctx));
        try io.checkCancel();
        task.count += 1;
        std.debug.print("executed one leader-only task\n", .{});
    }
};

pub fn main(init: std.process.Init) !void {
    const collection = "/apis/coordination.k8s.io/v1/namespaces/demo/leases";
    const path = collection ++ "/worker";
    const acquired =
        \\{"metadata":{"resourceVersion":"a-1"},"spec":{"holderIdentity":"replica-one","leaseDurationSeconds":15}}
    ;
    var api_server: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = path, .status = 404, .reply = "{}" },
        .{ .path = collection, .method = .POST, .status = 201, .reply = acquired },
        .{ .path = path, .method = .PATCH, .reply = "{}" },
    } };
    var task: Task = .{};
    var elector = try kube.leaderelection.LeaderElector.init(init.io, api_server.rest(init.gpa), .{
        .name = "worker",
        .namespace = "demo",
        .identity = "replica-one",
        .release_on_cancel = true,
    }, .{ .context = &task, .onStartedLeading = Task.run });
    defer elector.deinit();
    try elector.run();
    try api_server.verify();
    if (task.count != 1 or elector.metrics().release_errors != 0) return error.ElectionFailed;
}
