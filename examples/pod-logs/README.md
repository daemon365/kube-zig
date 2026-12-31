# pod-logs

Read the last ten log lines of a named container. Only print logs in a trusted environment.

Run `zig build run-pod-logs` from the repository root. The scripted transport checks the request path and verb offline. For authenticated transport setup see [the client guide](../../docs/client.md).
