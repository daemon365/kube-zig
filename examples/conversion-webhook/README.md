# Conversion webhook

Run `zig build examples` and `./zig-out/bin/conversion-webhook`. This offline request converts one synthetic WorkerPool from demo.example/v1 to demo.example/v2. Its spec.count becomes spec.replicas, retaining the value 3. This example only converts in the demonstrated direction.

No network listener or cluster access is required. See [webhooks](../../docs/webhook.md).
