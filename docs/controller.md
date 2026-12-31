# Controller and manager

The [ConfigMap controller](../examples/configmap-controller) reads the current object through a typed client, conditionally patches it with a resourceVersion precondition, and reads again to confirm convergence. The script uses an isolated REST transport.

## Reconciliation contract

Implement `pub fn reconcile(self: *R, ctx: kube.controller.Context, req: kube.controller.Request) !kube.controller.Result`. The request borrows namespace and name until return. Scratch allocations in ctx.scratch are reclaimed after each attempt. Use ctx.io for cancelable work. Workers share a reconciler. Different keys can run concurrently, so protect shared state and use a single worker with a single-threaded FakeClient.

|Outcome|Behavior|
|---|---|
|.done|Clear failure history. A key dirtied during processing runs again.|
|.requeue|Reserve a rate-limited retry. On exhaustion clear history and count a drop.|
|.requeue_after_ns|Clear history and schedule the delay. Zero means immediate.|
|Recoverable error|Defaults to .requeue. The error_policy can return retry, drop or fail.|
|fail|Record the first error, close the queue, wake the manager and propagate the error through join.|
|Cancellation|Exit the worker and call done. Reserve error.Canceled for std.Io cancellation.|
|Timeout|Cancel and join the callback before sending ReconcileTimeout to the error policy.|

One worker and 15 retries are the defaults. Options.queue controls retry behavior. Setting reconcile_timeout_ns runs the timer and callback concurrently, requiring concurrency support in std.Io. Cancellation is cooperative. Long CPU loops must call ctx.io.checkCancel(). Zig panics cannot be recovered safely in-process. Use error unions for application failures. metrics returns attempts, active calls, errors, timeouts, drops and cumulative duration. See [queue metrics](workqueue.md) for scheduling details.

## Sources and routing

Build the primary route at compile time with Builder(R).forResource(T). Use owns(U) to route child events to a controlling owner and watches(V, map) for custom mappings. Updates map both old and new objects so a former owner can clean up. withPredicate accepts generation, resourceVersion, labels and annotations tests, plus all, either and negate combinators. Built-in predicates admit creation, deletion, UID changes and transitions into pending deletion. Custom combinations may filter cleanup events.

After complete, feed events into onEvent or enqueue a namespace/name or name key directly. The builder leaves network subscriptions to the caller. Reread current state on every reconciliation and tolerate repeated delivery, replay and cache lag. setControllerReference and setFinalizer copy the changed slice into the supplied arena. They borrow the input strings.

## Lifecycle

The manager borrows controllers and shared services. Controllers borrow their reconcilers. Keep addresses stable after registration and share the same std.Io. addCache takes a service adapter implementing start, waitForSync(timeout_ns) and cancel. The adapter owns the service tasks, synchronization and cleanup. A standalone SharedInformer needs an adapter for this contract.

- start launches dependencies, waits for cache sync and then starts controllers. Startup failures cancel started components in reverse order. ready is safe to query concurrently.
- run combines startup, waiting and shutdown. Signal it from another task with requestStop. When using start directly, call stop from the lifecycle owner.
- stop closes all queues before draining them under a shared time budget. A timeout triggers cancellation and joins the workers. cancel skips the drain. Deinitialize the manager first, then the controllers and services.
- Each instance starts once. Dynamic registration, signal handling and automatic cluster discovery remain open. Adapters handle asynchronous dependency failures after initial synchronization.

Run `zig test src/manager.zig` to exercise convergence, ownership transfers, timeouts, sync ordering, rollback, error propagation and cancellation.

## More offline examples

- [Deployment controller](../examples/deployment-controller) demonstrates a version conflict, rate-limited retry and conditional patch on a fresh read.
- [Finalizer controller](../examples/finalizer-controller) checks a child's owner and UID, waits for confirmed deletion and preserves unrelated finalizers.
- [Multi-cluster controller](../examples/multi-cluster-controller) shares one manager across independent clients and queues for identical keys.
- [Leader election](../examples/leader-election) runs a leader-only task through a scripted Lease API. Read [the consistency limits](leader-election.md) before using this pattern.
- [Kubernetes events](../examples/kubernetes-events) aggregates recurring warnings into an Event series. Review [delivery semantics](events.md) and [metrics](metrics.md) for production integrations.
