# GPU workload operator

Run `zig build run-gpu-operator` from the repository root. The executable uses a single manager worker and a scripted API transport. It never reads cluster credentials, allocates hardware or creates resources outside the process.

The custom GPUCluster requests a container image, replica count and DRA DeviceClass. The reconciler creates four namespaced children with controlling owner references.

| Child | Purpose |
| --- | --- |
| ConfigMap | Supply GPU_DEVICE_CLASS to the worker |
| ResourceClaimTemplate | Request one accelerator per Pod using resource.k8s.io/v1 |
| Deployment | Attach the Pod claim to a worker and select Pods using the parent UID |
| Service | Route port 8080 to the selected Pods |

A new generation updates the status subresource with a resourceVersion precondition and records one Configured event. Observed generation reports configuration acceptance. Actual GPU availability and Pod readiness require a scheduler, compatible device driver and device inventory.

The script verifies collection URLs, request order, a guarded status patch and the absence of writes on a second pass with server-assigned metadata. Existing mutable resources can be repaired through server-side apply after verifying controller ownership. The operator refuses to replace an immutable claim template. A CEL transition rule keeps the device class fixed.

The example compares the fields it owns and tolerates injected defaults. Each desired list has one element. A production operator with multi-element lists needs schema-aware list keys and removal semantics. Kubernetes garbage collection is expected to handle owned children. The example does not deploy RBAC, install admission policies, elect a leader or test cluster cleanup.
