#!/usr/bin/env sh
# Run from the repository root. Fetch only pinned public schemas.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
zig build-exe cmd/codegen/main.zig -femit-bin="$tmp/codegen"
for release in v1.35.12 v1.36.8 v1.37.4 v1.38.0; do
    case "$release" in
        v1.35.12) hash=483500149ee52ce5753d75f5639101d985bb4f5e902cc05b1ba7627465d62446 ;;
        v1.36.8) hash=dcede2063da1d7ad62ecb5af8adb6d7fabd0b52385a7fa0048afb491dac90450 ;;
        v1.37.4) hash=465276aedf437726de5a6ed23a41b86d78bb0d347edf251a755ae26a93cdd8a6 ;;
        v1.38.0) hash=a5ffd0509edb2be823776fd0432bd480de8d0783038331a8087435c8ac1de66f ;;
    esac
    file="spec/$release.json"
    if [ ! -f "$file" ]; then
        file="$tmp/$release.json"
        curl -fsSL --retry 3 "https://raw.githubusercontent.com/kubernetes/kubernetes/$release/api/openapi-spec/swagger.json" -o "$file"
    fi
    printf '%s  %s\n' "$hash" "$file" | shasum -a 256 -c -
    "$tmp/codegen" "$file" "$tmp/$release.zig"
    printf 'test { try checkModels(@import("%s.zig")); }\n' "$release" >> "$tmp/check.zig"
done
cat >> "$tmp/check.zig" <<'ZIG'
const std = @import("std");

fn checkModels(comptime api: type) !void {
    @setEvalBranchQuota(300000);
    const decls = comptime std.meta.declarations(api.models);
    inline for (decls) |decl| _ = @sizeOf(@field(api.models, decl));

    try std.testing.expectEqualStrings("pods", api.Pod.resource.plural);
    try std.testing.expect(api.resource.v1.ResourceClaim.resource.namespaced);
    try std.testing.expect(api.resource.v1.ResourceClaimTemplate.resource.namespaced);
    try std.testing.expect(!api.resource.v1.DeviceClass.resource.namespaced);
    try std.testing.expect(!api.resource.v1.ResourceSlice.resource.namespaced);
    std.debug.print("{s}: {d} schemas, {d} routes\n", .{ @typeName(api), decls.len, api.resources.len });
}
ZIG
zig test "$tmp/check.zig"
