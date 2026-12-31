# Selectors and resource quantities

Use [Kubernetes label syntax](https://github.com/kubernetes/apimachinery/blob/v0.38.0/pkg/labels/selector.go) for labels, and [field selectors](https://github.com/kubernetes/apimachinery/blob/v0.38.0/pkg/fields/selector.go) for literal field paths. The SDK does not infer the set of fields selectable on a specific server.

```zig
var labels = try kube.selectors.LabelSelector.parse(a, "app in (worker, api),!disabled");
defer labels.deinit();
const match = labels.matches(&.{.{ .key = "app", .value = "worker" }});
var fields = try kube.selectors.FieldSelector.parse(a, "status.phase!=Failed");
defer fields.deinit();
const active = fields.matches(&.{.{ .key = "status.phase", .value = "Running" }});
```

Selectors own the source and parsed requirements. Concurrent readers may share them until deinit. Matching uses no allocations. A comma means conjunction. Labels support equality, inequality, in, notin, existence, negated existence and integer comparisons. Missing labels satisfy negative requirements and fail positive ones. Field selectors use =, == or !=. Escape commas, equal signs and backslashes in field values with a backslash. Missing fields compare as empty strings. Pass the original source to REST query options. URL encoding is handled separately.

## Quantities

```zig
const cpu = try kube.quantity.Quantity.parse("0.125");
const milli_cpu = try cpu.milliValue();
const memory = try kube.quantity.Quantity.parse("1.5Gi");
const bytes = try memory.value();
std.debug.print("{d}m {f} {d} bytes\\n", .{ milli_cpu, memory, bytes });
```

The parser follows [apimachinery v0.38.0](https://github.com/kubernetes/apimachinery/blob/v0.38.0/pkg/api/resource/quantity.go). It handles decimal and binary SI suffixes and signed decimal exponents without floating point or allocation. Values finer than one nano round away from zero. Input precision is bounded at 29 decimal or 70 pre-multiplication binary significant digits. Binary quantities saturate at signed 64-bit maximum magnitude. Numeric equality uses the normalized coefficient and scale. Integer conversion reports Overflow for an unrepresentable result. Formatting emits an exact integer and suffix. For the example the outputs are 125m, 1536Mi and 1610612736 bytes.

Generated resource models currently store quantity strings. Parse and format explicitly at application boundaries. Edge behavior for extreme exponents and all historical Kubernetes releases has not been differentially tested.
