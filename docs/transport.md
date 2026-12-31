# Configuration and HTTP transport

Only use kubeconfigs whose origins, merge order and environment you trust. Files can refer to users from other files by name. A malicious context can direct an existing token to a different server. See [Kubernetes kubeconfig rules](https://kubernetes.io/docs/concepts/configuration/organize-cluster-access-kubeconfig/). Selecting a user with an exec plugin returns `ExecDisabled`. The library never launches a credential process. Unsupported OIDC, client certificate, basic authentication and proxy settings cause errors.

## Read-only example

This code belongs inside `pub fn main(init: std.process.Init) !void`. It contacts the selected endpoint. Only run against a trusted, isolated test cluster.

```zig
const a = init.gpa;
var loaded = try kube.config.load(a, init.io, init.environ_map, .{
    .context = "isolated-test",
});
defer loaded.deinit();
loaded.value.qps = 5;
loaded.value.burst = 10;
var http = try kube.transport.Client.init(a, init.io, loaded.value);
defer http.deinit();
var response = try http.request(a, .GET, "/version", null, "");
defer response.deinit();
try kube.client.check(response.status);
```

## Loading and ownership

- `config.load` selects an explicit path, the KUBECONFIG list or .kube/config in the home directory. Earlier entries win by name. Options allow context and namespace overrides. `config.parse` accepts one YAML or JSON document. Each file is limited to 4 MiB, parsing depth to 32 and alias expansion to zero. Duplicate keys in the main configuration maps are rejected.
- File references require `allow_file_references = true`. Resolve relative paths from the originating file. Trust every referenced path and its symlinks. Prefer absolute paths when a process changes working directories.
- Pods can use `config.inCluster` or `inClusterAt`. The service address comes from the environment, namespace and CA from the mounted directory. Per-request token file reads fail closed. Configuration and response data can contain credentials. Never log entire structures.
- `Config` borrows all slices. `Loaded` owns the parsed data. Keep a Client at a stable address after first use. For concurrent requests provide a thread-safe allocator. Wait for all tasks before releasing the client and configuration, in that order. Each Response independently owns the body and selected header values.

## Transport behavior

The default HTTPS path verifies the hostname and certificate chain. Supplying a CA PEM replaces the system trust roots. HTTP is restricted to 127.0.0.1 for local tests. Redirect responses are returned directly. Request headers support Accept, User-Agent, user impersonation and multiple impersonated groups. Zero QPS disables throttling. Otherwise a thread-safe token bucket uses a monotonic clock. The client leaves retries to the caller. Retry-After retains the raw value and exposes numeric seconds. HTTP dates are available as text.

HTTP/1.1 connections are pooled. The default 30-second deadline covers throttling, connection establishment, body reads and streaming callbacks. It requires a concurrent `std.Io` backend. Timeout and cancellation cancel and join the request task. Callbacks must cooperate with cancellation to bound shutdown latency. Buffered responses are limited to 32 MiB by default. `Client.stream` lends the callback a temporary `*std.Io.Reader`. Limit record sizes inside the callback. Non-success responses remain buffered.

The current transport lacks mTLS, certificate rotation, HTTP/2, compression, proxy support and literal IPv6 addresses. Zig 0.17.1 standard TLS lacks client certificate request handling. Handshakes to some API servers may fail even with bearer tokens. There is no insecure TLS or kubectl fallback.

Tests use temporary directories and IPv4 loopback sockets. They cover file merging, context selection, file opt-in, token rotation, pooled requests, PATCH bodies, impersonated groups, throttling headers, redirects, streaming reads, response limits, deadlines and selected allocation failures. Live HTTPS compatibility remains unverified.

## Manual TLS check

A separate local smoke test used Zig 0.17.1 on macOS x86_64 with OpenSSL 3.6.2. A temporary test CA signed a one-day EC server certificate whose sole DNS SAN was localhost. An OpenSSL HTTPS server listened on an ephemeral IPv4 loopback port. With that CA passed as `ca_pem`, GET /version over https://localhost returned HTTP 200. Connecting to the same port using https://127.0.0.1 returned TlsInitializationFailed, as expected for a name mismatch. The temporary keys were discarded. This manual check covers single-direction TLS on a local fixture only. It did not use a Kubernetes API server.
