# Discovery client

Run `zig build examples` and then `./zig-out/bin/discovery-client`. This example uses a scripted API server and never reads kubeconfig. The first lookup fetches the discovery documents. The second resolves a custom resource from the same cached snapshot.

Expected output

```text
Pod -> pods namespaced=true
GPUCluster -> gpuclusters namespaced=false
```

For a trusted, isolated live endpoint, construct the HTTP transport as in [transport](../../docs/transport.md), pass `kube.RESTClient.init(init.gpa, &http)` to the discovery client, and remove the fake exchange assertions. Use a group and kind installed on that endpoint. See [discovery](../../docs/discovery.md) for partial failures and invalidation.
