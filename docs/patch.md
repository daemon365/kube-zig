# JSON Patch

`kube.patch.apply(allocator, document, operations)` evaluates [RFC 6902](https://www.rfc-editor.org/rfc/rfc6902.html) operations locally. The server-facing client accepts a patch body separately. Use the JSON patch media type when sending that body.

```zig
const result = try kube.patch.apply(allocator,
    \\{"metadata":{"resourceVersion":"opaque","labels":{"example.com/tier":"test"}}}
,
    \\[
    \\  {"op":"test","path":"/metadata/resourceVersion","value":"opaque"},
    \\  {"op":"replace","path":"/metadata/labels/example.com~1tier","value":"stable"}
    \\]
);
defer result.deinit();
```

- The operation array is executed in order. Only a fully successful result is returned. Failure discards the private arena, including changes made by earlier operations.
- The result owns its strings, keys and collection storage. Both input buffers can be released immediately. The caller must deinitialize the result once. Independent calls can run concurrently with independent or thread-safe allocators.
- Paths follow [JSON Pointer](https://www.rfc-editor.org/rfc/rfc6901.html). The empty pointer targets the root. A slash by itself targets the empty object key. Escape tilde as `~0` and slash as `~1`. Numeric-looking object keys remain strings. Array indices reject leading zeroes and signs. A final dash appends for add, move and copy.
- Replace, remove and test require a target. Move removes the source before evaluating the destination and rejects moving into a descendant. Copy allocates independent mutable collections. Test compares objects without regard to key order, arrays in order and decimals by coefficient and scale. Numeric literals keep their input spelling in the result.

## Limits

`applyWithLimits` accepts a fourth argument with cumulative operation, copied-node and copied-byte limits. The defaults are 10,000 operations, 100,000 copied nodes and 16 MiB of copied string, number and key payloads. Copies consume the budgets even when later removed. These counters do not measure total arena usage. Cap untrusted input sizes separately. The result arena retains parsed operations and temporary storage until deinit.

The maximum path and result depth is 128. Duplicate JSON object fields are rejected. The root can be replaced, but removing it returns `error.RootRemoval` because a missing document cannot be represented in the result type. Exact comparison of differently spelled nonzero numbers requires exponents that fit a signed 128-bit integer. An unsupported exponent raises `error.ExponentRange`.
