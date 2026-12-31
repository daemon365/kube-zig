const std = @import("std");
const kube = @import("kube");
const t = std.testing;
const cm = "/api/v1/namespaces/dev/configmaps";
const body =
    \\{"metadata":{"name":"x"}}
;

test "typed CRUD status apply and dynamic status retain server errors" {
    var fake: kube.testing.FakeClient = .{ .script = &.{
        .{ .method = .POST, .path = cm, .body = body, .status = 201, .reply = body },
        .{ .path = cm ++ "/x", .reply = body },
        .{ .method = .PUT, .path = cm ++ "/x", .body = body, .reply = body },
        .{ .method = .PUT, .path = cm ++ "/x/status", .reply = body },
        .{ .method = .PATCH, .path = cm ++ "/x?fieldManager=zig", .content_type = "application/apply-patch+yaml", .reply = body },
        .{ .method = .PATCH, .path = cm ++ "/x/status?fieldManager=zig&force=true", .reply = body },
        .{ .method = .PATCH, .path = cm ++ "/x", .content_type = "application/merge-patch+json", .reply = body },
        .{ .method = .DELETE, .path = cm ++ "/x", .reply = "{}" },
        .{ .method = .DELETE, .path = cm ++ "?labelSelector=app%3Dx", .reply = "{}" },
        .{ .path = cm ++ "/x", .status = 404, .reply =
        \\{"reason":"NotFound","code":404}
        },
    } };
    const c = fake.rest(t.allocator).typed(kube.api.ConfigMap, "dev");
    const obj: kube.api.ConfigMap = .{ .metadata = .{ .name = "x" } };
    (try c.create(obj, .{})).deinit();
    const got = try c.get("x", .{});
    defer got.deinit();
    try t.expectEqualStrings("x", got.value.metadata.?.name.?);
    (try c.update("x", obj, .{})).deinit();
    (try c.updateStatus("x", obj, .{})).deinit();
    try t.expectError(error.FieldManagerRequired, c.apply("x", obj, .{}));
    (try c.apply("x", obj, .{ .fieldManager = "zig" })).deinit();
    (try c.applyStatus("x", obj, .{ .fieldManager = "zig", .force = true })).deinit();
    (try c.patch("x", .merge, body, .{})).deinit();
    try c.delete("x", .{ .gracePeriodSeconds = 0 });
    try c.deleteCollection(.{ .labelSelector = "app=x" }, .{});
    var res = try c.raw.get("x", .{});
    defer res.deinit();
    try t.expectError(error.NotFound, kube.client.check(res.status));
    const status = try kube.client.status(t.allocator, res);
    defer status.deinit();
    try t.expectEqualStrings("NotFound", status.value.reason.?);
    try fake.verify();
}

fn pagination(a: std.mem.Allocator) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = cm ++ "?limit=1", .reply =
        \\{"metadata":{"continue":"tok+/="},"items":[{"metadata":{"name":"one"}}]}
        },
        .{ .path = cm ++ "?limit=1&continue=tok%2B%2F%3D", .reply =
        \\{"metadata":{},"items":[{"metadata":{"name":"two"}}]}
        },
    } };
    const c = fake.rest(a).typed(kube.api.ConfigMap, "dev");
    var observer = struct {
        count: usize = 0,

        pub fn visit(self: *@This(), page: kube.client.List(kube.api.ConfigMap)) !void {
            try t.expectEqualStrings(if (self.count == 0) "one" else "two", page.items[0].metadata.?.name.?);
            self.count += 1;
        }
    }{};
    try c.pages(.{ .limit = 1 }, &observer);
    try t.expectEqual(2, observer.count);
    try fake.verify();
}

test "pagination does not borrow freed tokens, including allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, pagination, .{});
}

const snapshot =
    \\{"metadata":{"resourceVersion":"rv-a","continue":"k"},"items":[{"metadata":{"name":"x","namespace":"dev","uid":"uid1","resourceVersion":"a"}}]}
;
const Observer = struct {
    added: u32 = 0,
    deleted: u32 = 0,

    fn change(ctx: *anyopaque, e: kube.cache.Change) void {
        const self: *Observer = @ptrCast(@alignCast(ctx));
        switch (e.kind) {
            .added => self.added += 1,
            .deleted => self.deleted += 1,
            else => {},
        }
    }
};

fn relist(a: std.mem.Allocator) !void {
    var f: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = cm, .reply = snapshot },
        .{ .path = cm ++ "?continue=k", .reply =
        \\{"metadata":{"resourceVersion":"rv-a"},"items":[]}
        },
        .{ .path = cm, .reply = snapshot },
        .{ .path = cm ++ "?continue=k", .status = 410, .reply = "{}" },
        .{ .path = cm, .reply =
        \\{"metadata":{"resourceVersion":"rv-b"},"items":[]}
        },
    } };
    const c = f.rest(a).dynamic(kube.api.ConfigMap.resource, "dev");
    var o: Observer = .{};
    var cache = kube.cache.SharedInformer.init(a, t.io, &.{.{ .context = &o, .notify = Observer.change }});
    defer cache.deinit();
    try cache.relist(c, .{});
    try t.expect(cache.hasSynced());
    try t.expectEqual(1, cache.count());
    const copy = (try cache.getCopy(a, "dev/x")).?;
    defer a.free(copy);
    copy[0] = '!';
    var r = std.Io.Reader.fixed(
        \\{"type":"MODIFIED","object":{"metadata":{"name":"x","namespace":"dev","uid":"uid2","resourceVersion":"a2"}}}
        \\{"type":"MODIFIED","object":{"metadata":{"name":"x","namespace":"dev","uid":"uid2","resourceVersion":"a2"}}}
        \\{"type":"DELETED","object":{"metadata":{"name":"x","namespace":"dev","uid":"uid1","resourceVersion":"a3"}}}
        \\{"type":"BOOKMARK","object":{"metadata":{"resourceVersion":"tick"}}}
        \\{"type":"ERROR","object":{"code":410}}
    );
    kube.watch.consume(a, &r, 1024, &cache) catch |e| switch (e) {
        error.Expired => {},
        else => return e,
    };
    try t.expectEqual(2, o.added);
    try t.expectEqual(1, o.deleted);
    try t.expectEqual(1, cache.count());
    if (cache.relist(c, .{})) return error.ExpectedExpired else |err| if (err != error.Expired) return err;
    const latest = (try cache.lastSyncResourceVersion(a)).?;
    defer a.free(latest);
    try t.expectEqualStrings("tick", latest);
    try t.expectEqual(1, cache.count());
    try cache.relist(c, .{});
    try t.expectEqual(0, cache.count());
    try t.expectEqual(2, o.deleted);
    try f.verify();
}

test "relist is atomic, handles missed deletes, UID reuse, duplicates, expiration and OOM" {
    try t.checkAllAllocationFailures(t.allocator, relist, .{});
}

test "informer refuses invalid scope before IO" {
    var http = try kube.transport.Client.init(t.allocator, t.io, .{ .server = "http://127.0.0.1" });
    defer http.deinit();
    var cache = kube.cache.SharedInformer.init(t.allocator, t.io, &.{});
    defer cache.deinit();
    try t.expectError(error.ClusterScoped, cache.run(&http, .{ .resource = kube.api.Node.resource, .namespace = "bad" }, .{}));
}

test "manager propagates fatal reflector startup failures and joins its worker" {
    var http = try kube.transport.Client.init(t.allocator, t.io, .{ .server = "http://127.0.0.1" });
    defer http.deinit();

    var informer = kube.cache.SharedInformer.init(t.allocator, t.io, &.{});
    defer informer.deinit();
    var service: kube.cache.Service = .{
        .http = &http,
        .informer = &informer,
        .route = .{ .resource = kube.api.Node.resource, .namespace = "bad" },
    };

    var manager = kube.Manager.init(t.allocator, t.io, .{ .sync_timeout_ns = 5 * std.time.ns_per_s });
    defer manager.deinit();
    try manager.addCache(&service);
    try t.expectError(error.ClusterScoped, manager.start());
    try t.expect(!manager.ready());
    try t.expect(service.task == null);
}
