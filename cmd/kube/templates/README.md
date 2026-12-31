# Custom resource project

This project emits manifests for the resources under `src/apis`. It can be built and tested offline with Zig 0.17.1. The initial executable is a schema generator. Add your reconciliation logic before deploying a controller.

```sh
kube-zig create api --group infra --version v1alpha1 --kind GPUCluster
kube-zig generate --namespace demo
zig build test
zig build run
```

Edit the declarations in `src/apis` to change the schema. The CLI manages `src/resources.zig` and `config/*.yaml`. The bundled API and CRD snapshot in `vendor/kube` supports JSON output. The CLI renders YAML. To use the full SDK run `zig fetch --save=kube` with a reviewed URL pinned to a release or commit and check in the resulting package hash. The build then selects that dependency automatically.

Generated roles are read-only. No command in this workflow contacts the cluster.
