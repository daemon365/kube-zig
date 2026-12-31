//! Reconcile a GPU workload against an isolated scripted Kubernetes transport.

const std = @import("std");
const kube = @import("kube");
const api = kube.api;
const ctrl = kube.controller;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;

const GPUCluster = kube.crd.Resource(.{
    .group = "infra.example.com",
    .version = "v1alpha1",
    .kind = "GPUCluster",
    .plural = "gpuclusters",
    .validations = &.{
        .{ .rule = "self.spec.replicas >= 0" },
        .{ .rule = "self.spec.deviceClassName == oldSelf.spec.deviceClassName" },
    },
}, struct {
    deviceClassName: Str,
    image: Str,
    replicas: i32 = 1,
}, struct { observedGeneration: ?i64 = null });

const Target = struct {
    resource: api.Resource,
    body: Str,

    fn encode(a: Allocator, value: anytype) !Target {
        return .{ .resource = @TypeOf(value).resource, .body = try kube.client.encode(a, value) };
    }
};

// All desired payloads live in a single reconciliation arena.
fn plan(a: Allocator, parent: GPUCluster) ![4]Target {
    const m = parent.metadata;
    const name = m.name orelse return error.MissingName;
    if (name.len > 63 or parent.spec.replicas < 0) return error.InvalidWorkload;
    var child: api.meta.v1.ObjectMeta = .{ .name = name, .namespace = m.namespace };
    _ = try ctrl.setControllerReference(a, GPUCluster, m, &child);

    var labels: std.json.ArrayHashMap(Str) = .{};
    try labels.map.put(a, "infra.example.com/cluster-uid", m.uid orelse return error.MissingUID);
    var config: api.ConfigMap = .{ .apiVersion = "v1", .kind = "ConfigMap", .metadata = child, .data = .{} };
    try config.data.?.map.put(a, "GPU_DEVICE_CLASS", parent.spec.deviceClassName);

    const template: api.ResourceClaimTemplate = .{
        .apiVersion = "resource.k8s.io/v1",
        .kind = "ResourceClaimTemplate",
        .metadata = child,
        .spec = .{ .spec = .{ .devices = .{ .requests = &.{.{
            .name = "accelerator",
            .exactly = .{ .deviceClassName = parent.spec.deviceClassName, .count = 1 },
        }} } } },
    };

    const deployment: api.Deployment = .{
        .apiVersion = "apps/v1",
        .kind = "Deployment",
        .metadata = child,
        .spec = .{
            .replicas = parent.spec.replicas,
            .selector = .{ .matchLabels = labels },
            .template = .{
                .metadata = .{ .labels = labels },
                .spec = .{
                    .resourceClaims = &.{.{ .name = "gpu", .resourceClaimTemplateName = name }},
                    .containers = &.{.{
                        .name = "worker",
                        .image = parent.spec.image,
                        .envFrom = &.{.{ .configMapRef = .{ .name = name } }},
                        .resources = .{ .claims = &.{.{ .name = "gpu" }} },
                        .ports = &.{.{ .name = "http", .containerPort = 8080 }},
                    }},
                },
            },
        },
    };

    const service: api.Service = .{
        .apiVersion = "v1",
        .kind = "Service",
        .metadata = child,
        .spec = .{
            .selector = labels,
            .ports = &.{.{ .name = "http", .port = 8080 }},
        },
    };

    return .{
        try Target.encode(a, config),
        try Target.encode(a, template),
        try Target.encode(a, deployment),
        try Target.encode(a, service),
    };
}

// Compare only fields owned by this operator. Each desired list in this
// example has a single member. Tolerate injected sidecars and server defaults.
fn matches(actual: Value, desired: Value, depth: usize) bool {
    if (depth > 64 or std.meta.activeTag(actual) != std.meta.activeTag(desired)) return false;
    switch (desired) {
        .object => |obj| {
            for (obj.keys(), obj.values()) |key, child| {
                if (!matches(actual.object.get(key) orelse return false, child, depth + 1)) return false;
            }
            return true;
        },
        .array => |items| {
            for (items.items) |expected| {
                for (actual.array.items) |found| {
                    if (matches(found, expected, depth + 1)) break;
                } else return false;
            }
            return true;
        },
        .string => |s| return std.mem.eql(u8, actual.string, s),
        .number_string => |n| return std.mem.eql(u8, actual.number_string, n),
        .bool => |b| return actual.bool == b,
        .null => return true,
        .integer, .float => unreachable,
    }
}

fn ensure(a: Allocator, client: kube.RESTClient, req: ctrl.Request, child: Target) !bool {
    const objects = client.dynamic(child.resource, req.namespace);
    var response = try objects.get(req.name, .{});
    defer response.deinit();
    if (response.status == 404) {
        var created = try objects.create(child.body, .{});
        defer created.deinit();
        try kube.client.check(created.status);
        return true;
    }

    try kube.client.check(response.status);
    const existing = try kube.machinery.decode(a, response.body);
    defer existing.deinit();
    var desired = try kube.machinery.decode(a, child.body);
    defer desired.deinit();
    if (matches(existing.value, desired.value, 0)) return false;

    const meta = kube.machinery.field(existing.value, "metadata") orelse return error.MissingMetadata;
    const goal = desired.value.object.getPtr("metadata").?;
    const owners = kube.machinery.field(meta, "ownerReferences") orelse return error.ForeignResource;
    if (!matches(owners, goal.object.get("ownerReferences").?, 0)) return error.ForeignResource;
    if (std.mem.eql(u8, child.resource.kind, "ResourceClaimTemplate")) return error.ImmutableClaimTemplate;
    const rv = kube.machinery.string(meta, "resourceVersion") orelse return error.MissingVersion;
    try goal.object.put(desired.arena.allocator(), "resourceVersion", .{ .string = rv });
    const body = try kube.client.encode(a, desired.value);
    var applied = try objects.patch(req.name, null, .apply, body, .{ .fieldManager = "gpu-operator" });
    defer applied.deinit();
    try kube.client.check(applied.status);
    return true;
}

const Reconciler = struct {
    client: kube.RESTClient,
    events: *kube.events.EventRecorder,
    synced: std.Io.Event = .unset,

    pub fn reconcile(self: *@This(), ctx: ctrl.Context, req: ctrl.Request) !ctrl.Result {
        const clusters = self.client.typed(GPUCluster, req.namespace);
        const parent = clusters.get(req.name, .{}) catch |err| switch (err) {
            error.NotFound => return .done,
            else => return err,
        };
        defer parent.deinit();
        const m = parent.value.metadata;
        if (m.deletionTimestamp != null) return .done;
        const generation = m.generation orelse return error.MissingGeneration;
        var changed = false;
        for (try plan(ctx.scratch, parent.value)) |child| {
            if (try ensure(ctx.scratch, self.client, req, child)) changed = true;
        }

        const observed = if (parent.value.status) |status| status.observedGeneration else null;
        if (observed != generation) {
            const body = try kube.client.encode(ctx.scratch, .{
                .metadata = .{ .resourceVersion = m.resourceVersion orelse return error.MissingVersion },
                .status = .{ .observedGeneration = generation },
            });
            var result = try clusters.raw.patch(req.name, "status", .merge, body, .{});
            defer result.deinit();
            try kube.client.check(result.status);
            changed = true;

            _ = try self.events.record(.{
                .regarding = .{
                    .apiVersion = parent.value.apiVersion,
                    .kind = parent.value.kind,
                    .name = req.name,
                    .namespace = req.namespace,
                    .uid = m.uid,
                },
                .kind = .Normal,
                .reason = "Configured",
                .action = "Reconcile",
                .note = "GPU workload and claim template configured",
            });
        }

        if (changed) return .{ .requeue_after_ns = std.time.ns_per_ms };
        self.synced.set(ctx.io);
        return .done;
    }
};

const parent_path = "/apis/infra.example.com/v1alpha1/namespaces/demo/gpuclusters/training";
const collections = [_]Str{
    "/api/v1/namespaces/demo/configmaps",
    "/apis/resource.k8s.io/v1/namespaces/demo/resourceclaimtemplates",
    "/apis/apps/v1/namespaces/demo/deployments",
    "/api/v1/namespaces/demo/services",
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var workload: GPUCluster = .{
        .metadata = .{ .name = "training", .namespace = "demo", .uid = "cluster-1", .generation = 4, .resourceVersion = "a" },
        .spec = .{ .replicas = 2, .image = "registry.example.com/worker:v1", .deviceClassName = "gpu.example.com" },
    };

    var script: std.ArrayList(kube.testing.Exchange) = .empty;
    try script.append(a, .{ .path = parent_path, .reply = try kube.client.encode(a, workload) });
    const expected = try plan(a, workload);
    for (collections, expected) |path, child| {
        try script.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/training", .{path}), .status = 404, .reply = "{}" });
        try script.append(a, .{ .path = path, .method = .POST, .body = child.body, .status = 201, .reply = child.body });
    }

    workload.metadata.resourceVersion = "b";
    workload.status = .{ .observedGeneration = 4 };
    const updated = try kube.client.encode(a, workload);
    try script.append(a, .{
        .path = parent_path ++ "/status",
        .method = .PATCH,
        .content_type = "application/merge-patch+json",
        .body = "{\"metadata\":{\"resourceVersion\":\"a\"},\"status\":{\"observedGeneration\":4}}",
        .reply = updated,
    });
    try script.append(a, .{
        .path = "/apis/events.k8s.io/v1/namespaces/demo/events",
        .method = .POST,
        .status = 201,
        .reply = "{\"metadata\":{\"name\":\"gpu-configured\",\"resourceVersion\":\"c\"}}",
    });

    try script.append(a, .{ .path = parent_path, .reply = updated });
    for (collections, expected) |path, child| {
        const with_defaults = try kube.machinery.mergePatch(a, child.body, "{\"metadata\":{\"resourceVersion\":\"server-version\"}}");
        defer with_defaults.deinit();
        try script.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/training", .{path}), .reply = try kube.client.encode(a, with_defaults.value) });
    }

    var server: kube.testing.FakeClient = .{ .script = script.items };
    const rest = server.rest(init.gpa);
    var events = try kube.events.EventRecorder.init(init.io, rest, .{ .reporting_controller = "infra.example.com/gpu-operator", .reporting_instance = "local" });
    defer events.deinit();
    var reconciler: Reconciler = .{ .client = rest, .events = &events };
    const builder = comptime ctrl.Builder(Reconciler).forResource(GPUCluster)
        .owns(api.ConfigMap).owns(api.ResourceClaimTemplate).owns(api.Deployment).owns(api.Service);
    var c = builder.complete(init.gpa, init.io, &reconciler, .{});
    defer c.deinit();
    var manager = kube.Manager.init(init.gpa, init.io, .{});
    defer manager.deinit();

    try manager.addController(&c);
    try c.onEvent(.{ .resource = GPUCluster.resource, .after = workload.metadata });
    try manager.start();
    try reconciler.synced.waitTimeout(init.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try manager.stop();
    try server.verify();
    if (c.metrics().attempts != 2 or c.metrics().errors != 0) return error.DidNotConverge;
    std.debug.print("Reconciled four owned resources, status and one event. The second pass was read-only.\n", .{});
}
