# Lease leader election

The [offline example](../examples/leader-election) exercises acquisition, work and release through a scripted RESTClient. LeaderElector targets a named coordination.k8s.io/v1 Lease. Grant get, create and patch on leases in the target namespace. Pre-provisioning the Lease allows omitting create when a missing Lease should fail. Use a unique identity for each contender, including after process restarts.

Each run represents one session. Keep the namespace, name, identity, REST backend and callback context valid until deinit. The onStartedLeading callback must propagate std.Io cancellation and join child tasks before returning. It can run a dedicated Manager.run. onStoppedLeading runs after all local work has joined. onNewLeader receives a borrowed holder string, possibly empty on an unowned Lease. Keep notifications short and protect state shared with concurrent leader work.

## Acquisition and renewal

- Create an absent Lease. For an existing Lease, track when each opaque resourceVersion was first observed locally. Attempt takeover only after the same record has remained unchanged for the other holder's advertised lease duration. Coordinated election strategies are rejected.
- A JSON Merge Patch carries metadata.resourceVersion as a precondition and preserves unrelated fields. A 409 triggers another read on the next attempt. Acquisition retries use jitter. Permanent authorization errors terminate the session. Cancel the acquisition loop through std.Io.
- The defaults are 15 seconds for lease duration, 10 seconds for the renewal deadline and 2 seconds for the retry period. acquireTime and renewTime use UTC microseconds. A local monotonic clock measures elapsed time, including request latency. Configure transport timeouts shorter than the renewal deadline.
- An independent timer cancels leader work and renewal when the deadline expires. Lease deletion or a new holder also ends the term with LeaseLost. Release is opt-in. With release_on_cancel enabled, after normal task completion or cancellation, a healthy session still observing its own identity attempts conditional release using the observed version. Failures increment release_errors and leave expiry to the protocol.
- metrics and healthy support concurrent readers. Followers are healthy. Read metrics().leading for leadership. Create a fresh instance to run again.

## Consistency limits

A Lease depends on API server conflict detection. Long pauses, clock-rate differences, partitions and callbacks that ignore cancellation can allow overlapping external effects. Use idempotency keys, conditional writes or downstream fencing for such operations. Election alone cannot guarantee exactly-once execution.

Tests cover creation, release, conflicts, conservative expiry, renewal, takeover, API 503 responses, allocation failure and cancellation. Real multi-replica failover and network partitions remain unverified.
