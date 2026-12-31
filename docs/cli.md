# kube-zig CLI

Use the Linux binary from the [release page](https://github.com/daemon365/kube-zig/releases) or run `zig build` from the source tree and use the executable under `zig-out/bin`. Put the executable directory and Zig 0.17.1 on PATH. The CLI does not discover or modify clusters.

## Start a project

Run these commands in an empty directory. An existing .git directory is permitted.

```sh
kube-zig init --domain example.com
kube-zig create api --group infra --version v1alpha1 --kind GPUCluster
kube-zig create api --group policy --version v1 --kind Policy --plural policies
kube-zig build
kube-zig test
kube-zig generate --namespace demo
```

The domain is stored in `.kube-domain`. Group and domain are joined to form the Kubernetes group. Each Kind gets a separate editable file under `src/apis`. Fields in the initial sample model describe an image and desired replica count. Set `--plural` when lowercasing Kind and appending s would produce the wrong resource name. The CLI rejects duplicate kinds, including the same name in a different group. A group or version change can be made directly in the Zig type.

`init` creates a local API and CRD source snapshot in `vendor/kube`, including attribution and license. It lets the generated executable build and emit JSON offline. The CLI provides the YAML renderer. To link the full SDK, run `zig fetch --save=kube` with the URL of a reviewed immutable archive and check in the resulting dependency and content hash. The generated build selects the package when present. The generated package fingerprint uses a random project identity.

## Generate manifests

- `kube-zig generate crd` writes `config/crd.yaml`.
- `kube-zig generate rbac --namespace demo` writes `config/rbac.yaml`. The default namespace is default. Generated roles grant read-only access.
- `kube-zig generate` writes both files. Each file contains one document per resource.
- `kube-zig run` prints the project executable's newline-delimited JSON manifests. Define a resource before running or generating.

Each generated file is replaced atomically. Keep manual edits in the type files. The CLI maintains `src/resources.zig` and generated manifests. Use a single writer per project. Running build, test, generate or run invokes Zig and executes project build logic. Use these commands in trusted projects only.

## Import a CRD

```sh
kube-zig import crd --file widget.yaml --version v1 > widget.zig
```

This command reads one CRD and prints a typed Zig module without building a project. It can run outside a scaffold directory. Omit the version to select the unique storage version. See [CRD import limitations](crd.md#importing-an-existing-crd).

The current scaffold is a schema and manifest project. It does not create a running controller, webhook, deployment, binding, Helm chart or cluster management commands.
