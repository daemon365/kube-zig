# Admission and conversion webhooks

Handlers implement the JSON request and response protocols for [admission.k8s.io/v1](https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/) and [apiextensions.k8s.io/v1 ConversionReview](https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/). Try the offline examples for [defaulting](../examples/admission-webhook/) and [field conversion](../examples/conversion-webhook/).

## Handling a request

`Route.handle` checks the path, POST method, application/json media type and body limit, then invokes a validating, mutating or conversion callback. Applications can also call `validate`, `mutate` or `convert` directly. Free the returned bytes using the original allocator. Callback allocations belong to a temporary request arena. Never retain objects or slices across requests. Routes are read-only. Use thread-safe callbacks and allocators for concurrent access.

- Admission policies can allow, deny, issue warnings or return JSON Patch operations. Keep denial messages free of secrets. Validation rejects patches. Mutators must honor dryRun and check existing values for idempotence. The handler checks JSON Pointer syntax and required operation arguments, base64-encodes patches and echoes the request UID.
- Converters modify objects in order. The handler sets the destination apiVersion and checks the group, Kind, metadata.name, namespace and UID. Objects already at the destination version skip conversion. Any failed object yields a single failure review without partial results. Allocation failure and cancellation propagate to the caller. Preserve unknown fields and avoid overwriting metadata.
- The HTTP adapter must enforce a body limit while reading, authenticate peers and return HTTP 200 with application/json for processed reviews, including policy denials and conversion failures. Map parse and routing errors to HTTP errors. Never log full reviews.

Only v1 wire handlers have been tested. The project does not yet provide an HTTPS listener, certificate reload, automatic registration, built-in webhook deadlines or webhook metrics. Deployment requires a verified TLS server, request deadlines, live compatibility testing and least-privilege configuration.
