# ConfigMap controller

Run `zig build run-configmap-controller` from the repository root. This isolated example uses the generated ConfigMap type, a scripted REST transport, resource event routing, a controller and a manager. It requires no cluster credentials.

One initial event triggers a GET. The reconciler changes only data.mode, includes the observed resourceVersion in the merge patch, and schedules one verification. A second GET observes the desired value. Any extra write or mismatched request fails the script. The script is single-threaded, so this example uses one worker.
