# Contributing

Select Zig 0.17.1. Run `zig build test check examples docs` and include the compiler, target and optimization mode in reports. Run `zig fmt build.zig build.zig.zon src cmd examples tests benchmarks`. Leave a blank line between functions. Add a regression test with synthetic inputs and check allocator cleanup on failed operations. Explain ownership, cancellation and thread safety for public APIs.

Generated source changes belong in cmd/codegen or the pinned inputs. Regenerate with `zig build codegen` and inspect the diff. Keep examples and tests isolated from existing clusters. Contributions must be compatible with Apache-2.0. Include upstream notices where required.

Versions follow Semantic Versioning. Public interfaces may change during 0.x. Document breaking changes and migration paths in the changelog. A release requires separate maintainer review and authorization.

## Publishing a release

Update the package version, changelog and installation examples together. After review, use **New release** on GitHub and publish a tag matching the package version with a leading `v`. The tag archive is immediately available. The [Release workflow](.github/workflows/release.yml) runs Linux CI on the tagged commit, tests the packaged CLI on both architectures and attaches the archives, Zig package hash and SHA-256 checksums. A separate job verifies public downloads and builds a fresh consumer. Manual workflow runs prepare artifacts only.
