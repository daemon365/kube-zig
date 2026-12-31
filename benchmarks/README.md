# Microbenchmarks

Run `zig build bench -Doptimize=ReleaseFast`. The executable uses the process general-purpose allocator and the awake clock. Samples include clock overhead. The queue loop adds a numeric key twice, dequeues once and calls done. The JSON loop decodes the same small Pod into a fresh arena and destroys it on every iteration. Only one Pod is live at a time. The sample array is sorted after timing.

Single local run on macOS 26.7.5 x86_64, Intel Core i7-9750H, Zig 0.17.1 ReleaseFast. No CPU isolation or warmup. Other development jobs could run concurrently.

| Workload | Iterations | Elapsed ns | p50 ns | p95 ns | p99 ns |
|---|---:|---:|---:|---:|---:|
| Queue cycle | 100000 | 53837163 | 425 | 595 | 618 |
| Pod decode and free | 1000 | 2945416 | 2199 | 3661 | 21934 |
| Pod decode and free | 10000 | 29163849 | 2237 | 4514 | 4777 |
| Pod decode and free | 100000 | 274445420 | 2249 | 4356 | 4699 |

These measurements do not predict cluster throughput. A future comparison needs matching workloads for client-go and controller-runtime, resident object sets, RSS, allocation counts, CPU profiles, watch, index, serialization, startup and binary measurements.
