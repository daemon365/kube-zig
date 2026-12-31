# Coverage

The CI coverage job runs the unit tests, builds [kcov v44](https://github.com/SimonKagstrom/kcov/tree/v44) on Linux and collects unstripped, non-PIE LLVM Debug line hits from the SDK unit, integration and TCP loopback suites. It uploads the raw reports and a summary by source file. The combined target is **80%**. Reproduce with `hack/coverage.sh` on Linux with the pinned Zig, kcov and Python 3 on PATH. Python is used only for CI report aggregation.

The denominator is the union of executable source lines emitted in debug information for hand-written files in src/. The numerator counts unique lines with at least one hit. Generated api.zig, api_test.zig, in-source Zig test blocks, tool binaries, examples, dependencies and the standard library are excluded. Zig lazily analyzes declarations. Uninstantiated generic code may have no emitted lines and the report labels files with no data. This is a line metric for compiled code, not branch coverage or a measure of Kubernetes compatibility. Empty or missing suite reports fail the job.

## Codecov

The [Codecov dashboard](https://app.codecov.io/gh/daemon365/kube-zig) tracks the same combined line hits as the CI gate. The reporter writes a single Cobertura file named `codecov.xml` with paths relative to the repository. Raw kcov output remains available in the `sdk-line-coverage` artifact.

On pushes to main and pull requests from this repository, a separate job downloads the artifact and sends only the combined report. It authenticates with GitHub OIDC. No long-lived Codecov upload token is needed. Fork pull requests, release builds and manual checks still run the local coverage gate without uploading to Codecov.
