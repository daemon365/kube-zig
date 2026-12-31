# Regenerating API models

`zig build codegen` runs the generator on the build host against pinned local inputs. The default is Kubernetes 1.38. Select a different minor with `-Dkubernetes`. Older versions generate into an isolated build tree and install a model file under `zig-out/api`. Only the default generator updates `src/api.zig`.

```sh
zig build codegen -Dkubernetes=1.35
zig build codegen -Dkubernetes=1.36
zig build codegen -Dkubernetes=1.37
zig build codegen -Dkubernetes=1.38

zig run cmd/codegen/main.zig -- spec/v1.38.0.json generated.zig spec/v1.38.0-proto
cmp src/api.zig generated.zig
zig test cmd/codegen/main.zig
zig test src/api_test.zig
```

The third argument points to a directory of Kubernetes generated.proto files. Omitting it produces only OpenAPI models. To add a release, replace both inputs, verify provenance and hashes, review schema differences, update version assertions and compile the new module. The generator sorts paths and names independently of directory order. Give different minor versions distinct Zig module names. No cross-version binary layout compatibility is assumed.

## Inputs and coverage

The input pair for each release is `spec/v<release>.json` and `spec/v<release>-proto/`. Each proto file retains its relative path under the corresponding Kubernetes staging/src directory. The counts below were obtained by generating and compiling all model layouts with Zig 0.17.1. They measure offline schema coverage. Live API behavior requires separate cluster testing.

| Kubernetes Swagger | Definitions | Collections | Proto sources | Messages | Fields |
| --- | ---: | ---: | ---: | ---: | ---: |
| [1.35.12](https://raw.githubusercontent.com/kubernetes/kubernetes/v1.35.12/api/openapi-spec/swagger.json) | 735 | 90 | [40](https://github.com/kubernetes/kubernetes/tree/v1.35.12/staging/src/k8s.io) | 878 | 3,043 |
| [1.36.8](https://raw.githubusercontent.com/kubernetes/kubernetes/v1.36.8/api/openapi-spec/swagger.json) | 771 | 95 | [40](https://github.com/kubernetes/kubernetes/tree/v1.36.8/staging/src/k8s.io) | 912 | 3,153 |
| [1.37.4](https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.4/api/openapi-spec/swagger.json) | 862 | 100 | [40](https://github.com/kubernetes/kubernetes/tree/v1.37.4/staging/src/k8s.io) | 976 | 3,332 |
| [1.38.0](https://raw.githubusercontent.com/kubernetes/kubernetes/v1.38.0/api/openapi-spec/swagger.json) | 838 | 97 | [38](https://github.com/kubernetes/kubernetes/tree/v1.38.0/staging/src/k8s.io) | 924 | 3,116 |

Use trusted Kubernetes Swagger 2.0 inputs up to 64 MiB. The pinned Swagger SHA-256 values are recorded here for verification.

```text
483500149ee52ce5753d75f5639101d985bb4f5e902cc05b1ba7627465d62446  spec/v1.35.12.json
dcede2063da1d7ad62ecb5af8adb6d7fabd0b52385a7fa0048afb491dac90450  spec/v1.36.8.json
465276aedf437726de5a6ed23a41b86d78bb0d347edf251a755ae26a93cdd8a6  spec/v1.37.4.json
a5ffd0509edb2be823776fd0432bd480de8d0783038331a8087435c8ac1de66f  spec/v1.38.0.json
```

- The generator recognizes flat proto2 declarations produced by go-to-protobuf. The apimachinery/pkg/version path returned no generated.proto in any of these four snapshots. The apiextensions-apiserver/pkg/apis/apiextensions/v1 path returned no generated.proto for 1.38.0. Counts include helper messages.
- `api.protobuf` indexes raw message fields by Swagger-style model name. Matching structs expose `T.protobuf_fields`. Names, numbers and declarations reflect each original message. Binary encoding, JSON field flattening, naming differences, type metadata and envelope handling remain separate codec work.
- Both inputs use Apache-2.0. See NOTICE. Tests cover model layouts, route uniqueness, recursion, DRA scopes and field numbers, error cases and generator allocation failures.

## Usage

```zig
const kube = @import("kube");
const Pod = kube.api.core.v1.Pod;
const Claim = kube.api.resource.v1.ResourceClaim;
const claim: Claim = .{
    .apiVersion = "resource.k8s.io/v1",
    .kind = Claim.resource.kind,
    .metadata = .{ .namespace = "demo", .name = "gpu" },
};
```

Full names work through `kube.api.models.@"io.k8s.api.core.v1.Pod"`. Prefer explicit package and version names. The top-level aliases cover v1 collection resources and select the first sorted match when names collide. For example, `api.Event` selects core/v1 and `api.events.v1.Event` selects events.k8s.io/v1. Collection descriptors come from paths. A matching List definition supplies list_kind. Subresources such as Scale lack standalone collection routes.

Fields use JSON names, arrays use slices and maps use `std.json.ArrayHashMap(T)`. Fields default to null so partial objects can be constructed. `T.required_fields` records the original schema requirements. Validate complete writes separately. Use `.emit_null_optional_fields = false` for partial writes. Typed models conflate absence and explicit null. Use dynamic documents to preserve unknown fields or precise patch semantics. IntOrString, open JSON, empty objects and untyped unions use `std.json.Value`. Quantity is a string and byte strings retain their encoded base64 text.

Manually constructed slices borrow caller memory. For independent JSON decoding use `.allocate = .alloc_always` and call `deinit()` on the returned Parsed. `api.deepCopy(allocator, value)` round-trips JSON into an independent arena with the same ownership convention. The temporary JSON incurs an allocation and only projected data survives.
