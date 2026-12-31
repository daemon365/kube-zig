# Known limitations

* Use Zig 0.17.1. Builds include the pinned YAML sources.
* The default test-e2e suite uses TCP loopback. Live cluster compatibility, authentication, admission and RBAC need separate validation.
* Typed models are projections. Missing and null fields both decode as null. Use machinery.decode to preserve unknown fields and explicit nulls. Protobuf field metadata alone cannot encode a Kubernetes message. See [code generation](codegen.md).
* Read the [transport limitations](transport.md) before connecting to a cluster. Only use trusted kubeconfigs. Exec plugins are rejected. SPDY and multiplexed WebSockets remain open.
* Synchronous informer callbacks can stall a stream. Relisting holds two snapshots at peak. There is no WatchList, asynchronous listener backlog or persistent cache. The scripted fake checks exchanges without emulating admission or storage.
* Benchmarks cover only the stated workloads. Production readiness, cross-language performance and four-minor compatibility have yet to be established.
