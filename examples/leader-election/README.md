# Leader election

Run `zig build run-leader-election` from the repository root. This script simulates a missing Lease, successful creation and conditional release. One task runs after acquisition. A production contender needs a unique identity per process and a cancellation-aware task.

Read [the consistency and shutdown notes](../../docs/leader-election.md) before connecting to an API server.
