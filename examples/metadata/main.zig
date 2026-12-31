const std = @import("std");
const kube = @import("kube");

pub fn main() !void {
    const gv = try kube.machinery.GroupVersion.parse("resource.k8s.io/v1");
    const mapper: kube.machinery.Mapper = .{};
    const route = try mapper.byKind(gv.withKind("ResourceClaim"));
    std.debug.print("{s}/{s} {s} namespaced={}\n", .{ route.group, route.version, route.plural, route.namespaced });
}
