# Admission webhook

Run `zig build examples` and `./zig-out/bin/admission-webhook`. The offline example submits a synthetic Deployment to a mutating route and prints the v1 AdmissionReview response. Decode the base64 patch to see an add operation setting spec.replicas to 2. An explicit replica count, including zero, is left alone.

No network listener or cluster access is required. For HTTP integration and current limits see [webhooks](../../docs/webhook.md).
