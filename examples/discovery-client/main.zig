//! Offline discovery. Replace fake.rest with kube.RESTClient.init(a, &http)
//! only when targeting an explicitly selected isolated test cluster.

const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    var fake: kube.testing.FakeClient = .{ .script = &.{
        .{ .path = "/api", .reply =
        \\{"versions":["v1"]}
        },
        .{ .path = "/api/v1", .reply =
        \\{"groupVersion":"v1","resources":[{"name":"pods","kind":"Pod","namespaced":true,"shortNames":["po"]}]}
        },
        .{ .path = "/apis", .reply =
        \\{"groups":[{"name":"infra.example.com","versions":[{"version":"v1alpha1"}]}]}
        },
        .{ .path = "/apis/infra.example.com/v1alpha1", .reply =
        \\{"groupVersion":"infra.example.com/v1alpha1","resources":[{"name":"gpuclusters","kind":"GPUCluster","namespaced":false}]}
        },
    } };
    const d = kube.discovery.DiscoveryClient.init(fake.rest(init.gpa));
    var mapper = kube.discovery.CachedDiscoveryClient.init(d);
    defer mapper.deinit();
    const pod = try mapper.byResource(.{ .resource = "po", .version = "v1" });
    const gpu = try mapper.byKind(.{ .group = "infra.example.com", .version = "v1alpha1", .kind = "GPUCluster" });
    for ([_]kube.api.Resource{ pod, gpu }) |r| {
        std.debug.print("{s} -> {s} namespaced={}\n", .{ r.kind, r.plural, r.namespaced });
    }
    try fake.verify();
}
