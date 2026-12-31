# Prometheus metrics

Call `kube.metrics.render` with a writable buffer and a Snapshot. The returned bytes borrow the buffer. The default text format is Prometheus 0.0.4, with one sample per metric and no labels. No names, URLs, dimensions, headers or response bodies are accepted by the renderer. A snapshot containing every component emits at most 34 samples. An 8192-byte buffer accommodates all integer widths. A smaller buffer may return error.NoSpaceLeft. Discard partial output on error.

```zig
var buffer: [8192]u8 = undefined;
const text = try kube.metrics.render(&buffer, .{
    .controller = controller.metrics(),
    .queue = controller.queue.metrics(),
    .informer = informer.metrics(),
    .leader = elector.metrics(),
});
try writer.writeAll(text);
```

Each component provides its own synchronized snapshot. Sampling several components is sequential. Omitted components emit no samples. Expose one snapshot per scrape target or aggregate multiple components before rendering. Concatenating repeated snapshots creates duplicate series. The renderer starts no network listener.

## Metric names and units

Every name below has the prefix `kube_`. Names ending in `_total` are counters. Other names are gauges. Times are in seconds with nine fractional digits. Counters restart with their component.

|Names without prefix|Meaning|
|---|---|
|api_requests_total, api_errors_total, api_throttled_total|Completed requests, transport errors plus non-2xx HTTP responses, HTTP 429 responses|
|api_request_duration_seconds_total|Cumulative time inside the REST backend|
|reflector_list_requests_total, watch_reconnects_total|List attempts including each page, and scheduled list/watch retries|
|informer_objects, informer_synced|Current cached object count and initial synchronization flag (0 or 1)|
|informer_initial_sync_seconds|Duration of the first successful relist including initial listener delivery. Absent until synchronized.|
|workqueue_depth, workqueue_processing, workqueue_delayed|Ready keys, active keys and pending timers|
|workqueue_adds_total, workqueue_retries_total, workqueue_exhausted_total|Distinct dirty transitions, accepted retries and exhausted retry requests|
|workqueue_gets_total, workqueue_completed_total|Processing starts and completions|
|workqueue_latency_seconds_total, workqueue_processing_seconds_total|Accumulated queue wait and processing durations|
|controller_reconcile_total, controller_active_workers|Attempts and active callbacks|
|controller_reconcile_errors_total, controller_reconcile_timeouts_total, controller_dropped_total|Failed attempts including cancellation, timed-out attempts and abandoned work|
|controller_reconcile_duration_seconds_total|Cumulative attempt duration including timeout handling|
|leader_elected|Active leader flag (0 or 1)|
|leader_acquisitions_total, leader_renewals_total, leader_conflicts_total|Successful acquisitions, successful renewals and API conflicts|
|leader_errors_total, leader_losses_total, leader_release_errors_total|Polling errors, involuntary terminations and failed voluntary releases|
|memory_allocations_total, memory_live_bytes|Successful raw allocation calls and currently requested live bytes through the counting adapter|

## Optional instrumentation

Wrap an existing RESTClient with MeasuredTransport. Send calls through its rest() result, then pass its metrics() to the snapshot's api field. Direct calls to the underlying transport, including unwrapped watch streams, bypass the adapter. HTTP throttling counts server responses. Waiting for local token bucket credit is included in elapsed time when performed by the backend.

Wrap a backing allocator with CountingAllocator. Allocate and free through its allocator() result and pass metrics() to the memory field. Keep both adapters at stable addresses through the last use. Byte counts exclude allocator metadata, retained capacity internal to the backing allocator and unrelated process memory. Counter reads are individually atomic. RSS requires separate OS measurements.

Use a PromQL rate ratio for the five-minute API error fraction.

```promql
rate(kube_api_errors_total[5m]) / rate(kube_api_requests_total[5m])
```

For mean queue latency divide the rate of kube_workqueue_latency_seconds_total by the rate of kube_workqueue_gets_total. These counters cannot yield latency percentiles. The tests exercise bounded storage, exact conversion, instrumentation, sensitive path exclusion and informer synchronization. Run `zig build test-unit`.
