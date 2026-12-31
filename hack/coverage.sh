#!/usr/bin/env bash
# Linux only. Run from the repository root with kcov and the pinned Zig on PATH.
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
report=$(mktemp -d "$PWD/coverage-XXXXXXXX")
echo "Reports: $report"

zig test -fllvm -fno-strip -fno-PIE --test-no-exec -femit-bin="$out/unit" --dep yaml -Mroot="$PWD/src/root.zig" -Myaml=vendor/yaml/yaml.zig
for suite in integration e2e; do
    zig test -fllvm -fno-strip -fno-PIE --test-no-exec -femit-bin="$out/$suite" --dep kube -Mroot="$PWD/tests/$suite.zig" \
        --dep yaml -Mkube="$PWD/src/root.zig" -Myaml=vendor/yaml/yaml.zig
done

for suite in unit integration e2e; do
    # Require line information before invoking the collector.
    readelf --debug-dump=decodedline "$out/$suite" > "$out/$suite.lines"
    grep -m1 'client.zig' "$out/$suite.lines"
    kcov --include-path="$PWD/src" --exclude-path="$PWD/src/api.zig,$PWD/src/api_test.zig" \
        --configure=cobertura-full-paths=1 "$report/$suite" "$out/$suite"
done
python3 hack/coverage.py "$report"
