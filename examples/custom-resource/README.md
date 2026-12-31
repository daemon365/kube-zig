# GPUCluster CRD and read-only Role

Run `zig build run-custom-resource` at the repository root. The program prints two YAML documents on stdout. It does not read credentials or contact a cluster.

`GPUCluster` is a namespaced custom resource. Its spec requires a DRA DeviceClass name and defaults to one exclusive replica. The example emits a status and scale subresource, an additional printer column and a CEL rule rejecting negative replica counts. The Role grants get, list and watch for GPUCluster objects in namespace `demo`. A RoleBinding and a controller are outside this example.

See [the schema guide](../../docs/crd.md) for the supported Zig types and ownership rules.
