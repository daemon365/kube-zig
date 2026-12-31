# Deployment controller

Run `zig build run-deployment-controller` from the repository root. A scripted API rejects the first conditional replica patch with HTTP 409. The controller retries through the work queue, reads the newer version, patches only the desired replica count and verifies convergence. The example checks both patch bodies, the number of attempts and the retry count. It never contacts a cluster.

Production deployments must choose a single authority for replica count. An autoscaler writing the same field can otherwise cause competing reconciliations.
