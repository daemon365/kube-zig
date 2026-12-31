# Feature coverage

The table identifies working features, their test fixtures and remaining gaps. See [known limitations](known-issues.md) before connecting to a cluster.

| Area | Available | Limitations |
|---|---|---|
| Package | Zig package, builds, isolated tests, examples, generated API docs | CI covers Linux x86_64 and aarch64 only |
| Machinery | [Machinery](../src/machinery.zig), metadata, dynamic JSON, RFC 7396, [RFC 6902](patch.md), [selectors](../src/selectors.zig), [quantities](../src/quantity.zig) | Scheme conversion and defaults, semantic equality, strategic merge, full wire codecs |
| API models | [OpenAPI generator](codegen.md), layout checks, field metadata and [route consistency](../tests/conformance.zig) | Binary protobuf, external Gateway API, live version compatibility |
| Authentication | [Trusted config, HTTP/1.1 and token rotation](transport.md), loopback, timeouts and limits | mTLS, exec, OIDC, proxy, HTTP/2 and TLS integration |
| Clients | [Typed and dynamic REST](../src/client.zig), CRUD, subresources, patches, apply, pagination and logs, [scripted integration](../tests/integration.zig) | Clientset facades, streaming exec/attach/port-forward, specialized helpers |
| Discovery | [Discovery](discovery.md), partial results, mapping and memory cache | Persistent discovery cache, live CRD churn |
| Watch | Bounded Watch frames, atomic paginated List, bookmark reconnect, HTTP 410 and cancellation, [loopback scenario](../tests/e2e.zig) | WatchList, long disruptions, retry policy refinement |
| Cache | [Shared informer](cache.md), [secondary indexes](indexer.md), copied reads, resync, tombstones, duplicate and UID handling, [allocation tests](../tests/integration.zig) | DeltaFIFO, RealFIFO, factories, transforms, listener isolation, metadata-only cache |
| Queue | [Thread-safe queues and limiters](workqueue.md), model, stress and allocation tests | Sustained large-scale profiling |
| Runtime | [Builder, routing, worker policies and manager](controller.md), cache startup and drain tests | Dynamic clusters, signals, managed servers |
| Election and events | [Lease election](leader-election.md) and [event recorder](../src/events.zig) | Real multi-replica tests, partition simulation and event sink integration |
| Custom resources | [CRD and RBAC](crd.md), reverse generation for selected schema shapes | Full schema vocabulary, third-party conformance |
| Webhooks | [Admission and conversion handlers](webhook.md) | HTTPS listener, certificate management and registration |
| CLI | [Local scaffolding](cli.md) | Operator lifecycle, deployment, install, uninstall, Helm and Kustomize |
| Metrics | [Prometheus rendering, counters and allocation tracking](metrics.md) | HTTP endpoint, health probes, logs and tracing |
| Testing | Scripted transport, local HTTP and offline schema tests | Object tracker, reactors, envtest, disposable Kind clusters |
| Examples | [Compilable examples](../examples) | Pod exec, port forwarding, complete sample operator and chart |
| Benchmarks | [Measured queue and JSON microbenchmarks](../benchmarks) | Million-object workloads, index and watch benchmarks, other languages, long runs |
| Documentation | English documentation and development workflows | Full CI evidence and release review |

## Kubernetes compatibility

| Minor | Schema | Live cluster |
|---|---|---|
| 1.38 | v1.38.0, isolated tests passed | Unverified |
| 1.37 | v1.37.4, isolated tests passed | Unverified |
| 1.36 | v1.36.8, isolated tests passed | Unverified |
| 1.35 | v1.35.12, isolated tests passed | Unverified |

The minimum targeted minor is 1.35. Each minor was tested with its own pinned Swagger and Protobuf descriptors. The API server in end-to-end tests is an isolated HTTP fixture. Later minors must be added and verified before claiming support. See the [coverage method](coverage.md) for the SDK line target.
