# Work queue

The [offline example](../examples/workqueue) coalesces two notifications, retries once, and completes. TypedQueue(T) supports FIFO ordering, priority, timers and rate-limited retries. Queue specializes it for string keys.

## Lifetime and ordering

- init borrows the allocator and std.Io. A mutex serializes state changes across producers and consumers. Use a thread-safe allocator if other threads share it. Keep the queue at a stable address after starting workers.
- String keys compare by content. The queue copies each new key. Other keys must work with std.AutoHashMap and are stored by value. Pointers inside a key remain caller-owned. A string returned by get, getFor or tryGet is borrowed until done. Immediately defer queue.done(key) for each successful get.
- Add marks a key dirty. A worker removes the dirty flag and sets processing when taking it. Concurrent adds during processing set dirty again. Done schedules exactly one rerun. Higher priorities run first, equal priorities in arrival order. A repeated addPriority can raise an existing priority. A steady stream of urgent work can starve low-priority keys.
- addAfter takes nanoseconds. The earliest pending deadline per key wins. Immediate adds and timers can coexist. Two indexed binary heaps order ready and future work respectively. Insertion and priority promotion take O(log n). Reserving capacity when a new key enters the queue keeps done allocation-free. Waiting consumers wake at the nearest deadline, without a background timer task.
- get and shutDownWithDrain support std.Io cancellation. getFor and shutDownWithDrainFor also bound the wait. shutDown rejects new work, discards future reservations and preserves ready and already dirty keys. Keep consumers running during a drain. After a timeout, still cancel or join all callers before deinit.
- OutOfMemory during insertion leaves no partially published key. The number of distinct keys is unbounded. Forget abandoned retry histories explicitly. The heaps and map retain peak capacity until deinit.

## Rate limiting and metrics

addRateLimited returns true on a retry reservation and false after max_retries. numRequeues counts accepted reservations, including those superseded by an earlier timer. forget clears only this count. The default policy takes the larger of a per-key exponential delay from 5 ms to 1000 s and a global bucket delay at 10 tokens per second with a burst of 100.

QueueWithLimiter(T, Policy) accepts a policy implementing when(previous: u32, now_ns: i96) u64. Policies include ItemFastSlowRateLimiter, ItemExponentialFailureRateLimiter, BucketRateLimiter, MaxOfRateLimiter and WithMaxWaitRateLimiter. Policy code executes under the mutex and must avoid re-entering the queue.

metrics returns a snapshot of ready, delayed and processing counts, deduplicated adds, retries, exhausted retries, gets, completions, cumulative queue latency and processing time in nanoseconds. It carries no resource names.

Run `zig test src/workqueue.zig` for allocation failures, timers, cancellation, concurrency, a 50,000-operation reference model and fuzz seeds. Four producers perform 100,000 adds in the stress test. Four workers check exclusive processing and accounting after drain. A normal run exercises seeds only.
