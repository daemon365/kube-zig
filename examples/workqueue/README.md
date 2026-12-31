# Work queue

Run this offline example from the repository root with Zig 0.17.1.

```sh
zig run --dep kube -Mroot=examples/workqueue/main.zig -Mkube=src/root.zig
```

Two notifications enqueue one key. The first attempt requests a rate-limited retry. The second clears retry history and closes the queue. The example checks that exactly two attempts completed and one retry was scheduled.

```text
retry default/example
reconciled default/example
```

[Queue semantics and ownership](../../docs/workqueue.md)
