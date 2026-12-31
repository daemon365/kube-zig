# Indexed object storage

Create one `kube.indexer.Indexer` for each cluster and group/version/resource. The store owns JSON payloads and all membership keys. It borrows index definitions and names until deinit. Every object uses its metadata namespace and name as a key, or the bare name at cluster scope. The built-in namespace index uses the empty string for cluster-scoped objects.

A custom `IndexFunc` receives a request-scoped allocator and a borrowed dynamic object. Return zero or more strings allocated from scratch or borrowed from that object. The store copies and deduplicates values before scratch is released. Extractors run outside the lock and must be thread-safe alongside the allocator. See the [Pod node example](../examples/custom-indexer/).

- `upsert` stages the record and all memberships before taking the write lock. Both maps reserve capacity before replacing a record. An extractor error, cancellation or allocation failure before publication leaves the previous record accessible.
- `remove` accepts an optional UID precondition. Supply it for watch deletions to protect a replacement with the same name. `apply` accepts a borrowed cache.Change during notification. The caller must handle update errors and retry or rebuild the index. The independent store and informer do not share a transaction.
- `getCopy` returns separately allocated JSON bytes. `byIndex` takes a shared lock and copies matching objects into an owned snapshot. Call its deinit after use. Snapshot order is unspecified. Copies remain valid across writes and store shutdown. `stats` reports payload bytes, object count and distinct index buckets. Payload bytes exclude auxiliary memory.
- Access may be concurrent. Keep the store at a stable address. When several writers operate on a key, write lock order determines publication. Callers are responsible for preserving event order. Resource versions are opaque. Stop and join users before deinit.

Each membership is linked into its bucket, allowing removal without scanning all objects. The store retains no history. Whole-list replacement, runtime registration of new index definitions and automatic recovery from failed listener updates remain open.
