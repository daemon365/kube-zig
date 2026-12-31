# Client guide

Use the [offline Pod example](../examples/list-pods) first. The example supplies a scripted transport. To issue a real read in an authorized isolated environment, accept a trusted kubeconfig path and an explicit context from the caller.

```zig
const std = @import("std");
const kube = @import("kube");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedConfigPathAndContext;

    var config = try kube.config.load(init.gpa, init.io, init.environ_map, .{
        .path = args[1],
        .context = args[2],
    });
    defer config.deinit();

    var http = try kube.transport.Client.init(init.gpa, init.io, config.value);
    defer http.deinit();

    const rest = kube.RESTClient.init(init.gpa, &http);
    const pods = rest.typed(kube.api.Pod, config.value.namespace);
    const page = try pods.list(.{ .limit = 100 });
    defer page.deinit();

    std.debug.print("First page contains {d} Pods\n", .{page.value.items.len});
}
```

RESTClient borrows the backend at a stable address. The backend owns connections and borrows config. Release results first, then transport and configuration. A typed read returns an owning parsed document. Use pages with a visitor to process multiple pages. A visitor must copy any retained data. Never concatenate snapshots across an expired continuation.

Use `rest.dynamic(kube.api.Pod.resource, namespace)` for access to the original status, body, warnings and Retry-After. Check the status before parsing. Call response.deinit even for non-2xx results. Use client.status to parse structured failures. Typed writes omit null optionals. Use dynamic JSON or a patch to remove a field explicitly. Pass the wire media type to rawRequest, and use DynamicClient.request for a named subresource such as scale.

See [transport](transport.md) for trust settings and unsupported authentication methods.
