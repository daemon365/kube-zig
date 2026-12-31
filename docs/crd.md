# Derive a CRD from Zig

The [runnable example](../examples/custom-resource/main.zig) defines `kube.crd.Resource(options, Spec, Status)`. Run `zig build run-custom-resource` to print the GPUCluster CRD and a read-only Role without contacting a cluster.

Set group, version, kind and plural explicitly. Resources are namespaced by default. Use `namespaced = false` for cluster scope. A generated `T.resource` is compatible with the dynamic client. The typed constructor is `rest_client.typed(T, namespace)`. New objects default apiVersion, kind and metadata, require spec and omit status by default.

## Fields and validation

| Zig declaration | OpenAPI mapping |
| --- | --- |
| Nonoptional field with no default | Listed in required |
| `?T = null` | May be omitted. Missing and null share one Zig representation |
| Non-null default | Schema default, including false and zero |
| `[]const u8`, `bool` | string, boolean |
| Supported integers, f32, f64 | integer or number with a format |
| Exhaustive enum | String enum using tag names |
| Other slices, nested structs | Recursive items or properties |

Declare `pub const kube_schema = .{ .driver = .{ .description = "Device class", .minLength = 1 } };` on a struct to annotate a field. Supported annotations are description, pattern, minLength, maxLength, minItems, maxItems and x-kubernetes-validations. Provide root CEL rules in options.validations. Other options include short_names, columns and scale. The status subresource is always enabled.

## Ownership and access

- `T.manifestJson(allocator)` and `T.manifestYaml(allocator)` emit a single-version apiextensions.k8s.io/v1 custom resource definition. Free the bytes with the same allocator.
- `T.rbacYaml(allocator, permissions)` and `T.rbacJson(allocator, permissions)` emit a Role or ClusterRole. Default verbs are get, list and watch. Enabling `write_status` adds patch and update on the status subresource. Namespaced roles require a namespace. Cluster roles reject one. Free the returned bytes with the same allocator.
- Manually constructed values borrow strings and slices. `value.deepCopy(allocator)` returns a Parsed with its own arena. Call deinit after use. The generators read comptime descriptions and support concurrent calls with independent or thread-safe allocators.

Use `?T = null` for fields that may be absent. A plain `?T` still requires a key during standard JSON decoding. Recursive types, arbitrary pointers, u64, values exceeding i64 and complex unions are unsupported. The schema depth limit is 32. Multi-version conversion and CEL evaluation remain separate work. Local tests cover output structure and memory behavior. Final validation of names, defaults, CEL types and JSONPath expressions belongs to the API server. See the [Kubernetes CRD guide](https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definitions/).

## Importing an existing CRD

Call `kube.import_crd.fromYaml(allocator, bytes, version)` with a version string or null for the storage version. The caller owns the returned Zig source bytes. The resulting module exports `Resource` with an `api.Resource` descriptor for typed client use. It relies on the `kube` module import. See the [CLI guide](cli.md) for file conversion.

The importer expects one apiextensions.k8s.io/v1 document with a structural object root. Fields preserve JSON names. It handles required fields, nullable values, nested objects and arrays, maps, string enumerations and primitive types. It emits `std.json.Value` for unstructured values, IntOrString and composed schemas. A top-level `resource` property conflicts with the descriptor and is rejected. External references are unsupported. Structural conversion projects fields only. It does not recreate defaults, CEL validation or webhook configuration from a manifest.

The importer limits input to 8 MiB, disallows alias expansion, bounds recursive schema traversal and formats identifiers and strings through Zig's escaping functions. Parsing checks syntax without executing generated code. Review generated source before compiling it.
