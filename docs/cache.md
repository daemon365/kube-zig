# ListWatch and cache

A SharedInformer has a single writer and supports concurrent readers. Give it a thread-safe allocator and a stable address. The [example](../examples/shared-informer) attaches two listeners to one initial snapshot. A listener receives a borrowed Change synchronously outside the lock. Copy keys before retaining them. The work queue does this on add. Never call writer methods from a listener.

## Recovery and backpressure

Each LIST page must carry the same nonempty snapshot version. The previous cache stays readable while a separate map receives the pages. Failures discard the staged map. On success the new map and cursor become visible together. Replacements of a name with a different UID emit a tombstone for the previous object and an addition. Relisting also emits deletions for missing objects. A stale delete with a different UID cannot remove the new object.

A WATCH starts at the committed opaque cursor. Each frame is limited to 16 MiB. A bookmark advances only the cursor. A broken stream reconnects with exponential delay and jitter. HTTP 410 and expired in-stream status events force a new listing. Terminal errors such as Forbidden propagate to the caller. A full relist may miss historical transitions. A repeated version for the same UID suppresses a redundant update. Explicit resync emits local objects without fetching a new snapshot.

Blocking listeners provide backpressure and bound the number of frames being dispatched. A slow callback can cause the watch to time out. It must cooperate with cancellation. There is no queue per listener. Use getCopy and lastSyncResourceVersion for independently owned bytes, free them with the allocator supplied to the call. Use metrics() for concurrent counter access.

## Running with a manager

```zig
var informer = kube.cache.SharedInformer.init(allocator, io, listeners);
defer informer.deinit();

var service: kube.cache.Service = .{
    .http = &http,
    .informer = &informer,
    .route = .{ .resource = kube.api.Pod.resource, .namespace = "demo" },
    .filters = .{ .labelSelector = "app=worker" },
};
var manager = kube.Manager.init(allocator, io, .{});
defer manager.deinit();

try manager.addCache(&service);
try manager.addController(&controller);
try manager.run();
```

The manager starts the service and waits for initial notification delivery before starting workers. A fatal service error signals the manager. A stop request or cancellation joins the writer before its storage is released. Keep the client, callback contexts and informer alive until manager shutdown completes. Create separate services for different clusters, scopes, projections or filter sets.
