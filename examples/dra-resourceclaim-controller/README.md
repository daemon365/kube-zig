# DRA ResourceClaim controller

Run `zig build run-dra-resourceclaim-controller` or `zig build examples` followed by `./zig-out/bin/dra-resourceclaim-controller`. The example runs entirely against a scripted API client. It never loads kubeconfig or connects to a cluster.

The typed reconciler reads a generated resource.k8s.io/v1 ResourceClaim, counts allocation results for gpu.example.com and mirrors the count to one annotation. A second driver's allocation is deliberately ignored. The controller leaves the scheduler's allocation data untouched. Missing claims or claims being deleted require no action. An unallocated claim without a managed annotation needs no write.

Each patch includes the resource version read in the same reconciliation. A simulated HTTP 409 forces a fresh GET. The subsequent patch succeeds. A final reconciliation sees the desired annotation and makes no further writes. The script checks paths, methods, media types, exact patch bodies and the number of attempts.

Expected output

```text
lab/training converged after one conflict and one successful patch
```

This example illustrates observing [Dynamic Resource Allocation](https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/). It does not implement device allocation, a DRA driver or a production operator. A deployment would need a live informer, an explicit namespace and a scoped Role granting get, list, watch and patch on resourceclaims in resource.k8s.io.
