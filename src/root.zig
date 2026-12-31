//! kube-zig — native Kubernetes clients and controller components for Zig.
//! Import individual declarations to keep analysis lazy.

const std = @import("std");

/// Compiled Kubernetes OpenAPI baseline.
pub const kubernetes_version = std.SemanticVersion.parse(@import("release.zig").version) catch unreachable;

pub const api = @import("api.zig");
pub const machinery = @import("machinery.zig");
pub const patch = @import("patch.zig");
pub const selectors = @import("selectors.zig");
pub const quantity = @import("quantity.zig");
pub const Quantity = quantity.Quantity;
pub const crd = @import("crd.zig");
pub const import_crd = @import("import_crd.zig");

pub const config = @import("config.zig");
pub const transport = @import("transport.zig");
pub const rest = @import("rest.zig");
pub const client = @import("client.zig");
pub const discovery = @import("discovery.zig");
pub const RESTClient = client.RESTClient;
pub const TypedClient = client.TypedClient;
pub const DynamicClient = client.DynamicClient;

pub const watch = @import("watch.zig");
pub const cache = @import("cache.zig");
pub const indexer = @import("indexer.zig");
pub const workqueue = @import("workqueue.zig");
pub const controller = @import("controller.zig");
pub const manager = @import("manager.zig");
pub const Manager = manager.Manager;
pub const webhook = @import("webhook.zig");
pub const leaderelection = @import("leaderelection.zig");
pub const events = @import("events.zig");
pub const metrics = @import("metrics.zig");
pub const testing = @import("testing.zig");

test {
    _ = @import("api_test.zig");
    _ = machinery;
    _ = patch;
    _ = selectors;
    _ = quantity;
    _ = crd;
    _ = import_crd;
    _ = config;
    _ = transport;
    _ = rest;
    _ = client;
    _ = discovery;
    _ = watch;
    _ = cache;
    _ = indexer;
    _ = workqueue;
    _ = controller;
    _ = manager;
    _ = webhook;
    _ = leaderelection;
    _ = events;
    _ = metrics;
}

test "Kubernetes release input matches baseline" {
    const expected = switch (kubernetes_version.minor) {
        35 => "1.35.12",
        36 => "1.36.8",
        37 => "1.37.4",
        38 => "1.38.0",
        else => return error.UnsupportedMinor,
    };
    try std.testing.expectEqual(std.math.Order.eq, kubernetes_version.order(try std.SemanticVersion.parse(expected)));
}
