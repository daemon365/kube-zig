# Custom resource controller

Run `zig build run-custom-resource-controller`. A scripted transport supplies a Banner and its existing ConfigMap. No network, credentials or Kubernetes cluster are required.

A single worker observes Banner and owned ConfigMap events. It reads the current parent and child, rejects a mismatched controller UID and writes only the message field guarded by the observed resourceVersion. A missing child can be created with a controlling owner reference. Kubernetes garbage collection handles deletion in a live deployment.

The script verifies recovery from a stale message, preservation of unrelated data and convergence after one patch. A second pass must finish without a write. The local scenario does not exercise server-side garbage collection or concurrent writers.
