# kube-zig

A native, type-safe, high-performance Kubernetes client and controller runtime for Zig.

**Development preview** · Zig 0.17.1 · Kubernetes 1.35+ target · Apache-2.0

Use generated Pod, Deployment and DRA models, make scoped JSON requests, watch objects, reconcile keyed changes and generate CRDs from Zig structs. The current implementation is under development. Read the [feature matrix](docs/feature-matrix.md) and [limitations](docs/known-issues.md) before evaluating it for a cluster.

## Try it locally

```sh
zig version
zig build
zig build test
zig build run-list-pods
zig build run-configmap-controller
zig build run-gpu-operator
```

The examples above run against scripted inputs. The default test suite includes ephemeral loopback HTTP and never selects a cluster. For a read-only request with an explicit configuration, see the [client guide](docs/client.md) and [live-list example](examples/live-list). Review the [transport and authentication limits](docs/transport.md) first.

## Add the package

Replace COMMIT with a reviewed Git revision and commit the resulting dependency hash.

```sh
zig fetch --save=kube https://github.com/daemon365/kube-zig/archive/COMMIT.tar.gz
```

In build.zig, add the module to your executable. The optional kubernetes setting selects an API schema at build time.

```zig
const sdk = b.dependency("kube", .{
    .target = target,
    .optimize = optimize,
    .kubernetes = "1.35",
});
exe.root_module.addImport("kube", sdk.module("kube"));
```

The package uses lazy Zig declarations. A client can use the generated models and transport without starting any controller or background service.

```zig
const std = @import("std");
const kube = @import("kube");

pub fn firstPage(rest: kube.RESTClient, namespace: []const u8) !usize {
    const pods = rest.typed(kube.api.Pod, namespace);
    const page = try pods.list(.{ .limit = 100 });
    defer page.deinit();

    return page.value.items.len;
}
```

## Kubernetes versions

The minimum target is **1.35**. The default schema is 1.38. Choose one of the pinned minors with `-Dkubernetes=1.35`, `1.36`, `1.37` or `1.38`. The selected version controls types, resource metadata and the scaffold snapshot. Discovery still determines what a server actually serves. Newer server releases need separate validation.

| Build option | Pinned inputs | Schemas | Collections |
|---|---|---:|---:|
| 1.35 | v1.35.12 | 735 | 90 |
| 1.36 | v1.36.8 | 771 | 95 |
| 1.37 | v1.37.4 | 862 | 100 |
| 1.38 | v1.38.0 | 838 | 97 |

The counts come from offline generation. No live Kubernetes version has passed a cluster compatibility suite yet.

## Build and test

| Command | Purpose |
|---|---|
| `zig build` | Install the local CLI under zig-out/bin |
| `zig build check` | Check formatting and compile test targets |
| `zig build test` | Run the four isolated test suites below |
| `zig build test-unit` | Run SDK and tool tests |
| `zig build test-integration` | Exercise clients, cache and lifecycle with fixtures |
| `zig build test-e2e` | Exercise reconnect and recovery over TCP loopback |
| `zig build test-conformance` | Cross-check generated paths against Swagger |
| `zig build test -Dkubernetes=1.35` | Run the isolated suite using the minimum target |
| `zig build examples` | Compile all examples |
| `zig build test-examples` | Run the offline examples only |
| `zig build codegen` | Rebuild the checked-in default models |
| `zig build docs` | Generate API docs under zig-out/docs |
| `zig build bench -Doptimize=ReleaseFast` | Run the [microbenchmarks](benchmarks) |

The [pinned YAML library](vendor/README.md) and Kubernetes schema inputs are bundled for offline builds. Use `-j2` on memory-constrained builders.

## Guides

- [Client guide](docs/client.md), [authentication](docs/transport.md), [compatibility](docs/feature-matrix.md)
- [Code generation](docs/codegen.md), [selectors and quantities](docs/selectors.md), [JSON Patch](docs/patch.md), [discovery](docs/discovery.md)
- [ListWatch and cache](docs/cache.md), [indexing](docs/indexer.md), [work queues](docs/workqueue.md), [controller and manager](docs/controller.md)
- [Leader election](docs/leader-election.md), [events](docs/events.md), [metrics](docs/metrics.md)
- [CRDs](docs/crd.md), [CLI](docs/cli.md), [admission and conversion](docs/webhook.md), [GPU example](examples/gpu-operator)
- [Roadmap](ROADMAP.md), [coverage](docs/coverage.md), [contributing](CONTRIBUTING.md), [security](SECURITY.md)

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE) for upstream credits and third-party licenses.
