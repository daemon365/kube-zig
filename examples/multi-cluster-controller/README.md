# Multi-cluster controller

Run `zig build run-multi-cluster-controller` from the repository root. Two scripted API servers each expose a ConfigMap named demo/settings. The east object already carries its expected region label. Only the west object needs a conditional label patch and a second read.

A single manager starts and stops two controllers. Each controller has a distinct queue and an injected REST client. This isolates duplicate namespace/name keys across clusters. The example checks each server's request sequence and each controller's attempt count. It uses static registration and never reads local credentials.
