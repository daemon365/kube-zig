# Finalizer controller

Run `zig build run-finalizer-controller` from the repository root. An isolated API script simulates a ConfigMap entering deletion after a controller adds its cleanup finalizer. The reconciler validates the child's controller UID, submits a delete with the observed child UID as a precondition, waits until a new GET confirms absence, and removes only its own finalizer. Each parent patch includes resourceVersion.

The script checks request order, payloads and idempotent completion. A same-name child controlled by a different owner would cause a safe failure. Real deployments should use a longer verification delay and surface exhausted retries to operators.
