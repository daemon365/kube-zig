# Kubernetes events

Run `zig build run-kubernetes-events` from the repository root. A scripted transport accepts a Warning Event and its series update. The example checks that two identical occurrences generate one POST and one PATCH without contacting a cluster.

Review [delivery and aggregation semantics](../../docs/events.md) before using a real client.
