# Vendored dependencies

The yaml directory contains the library sources from [yaml-zig v0.6.0](https://github.com/sakakibara/yaml-zig/tree/274fcc11c78df279332de0a2de10565dbcf913ca/src) under the [MIT license](../NOTICE). Only the introductory documentation in decode.zig was edited. The copy excludes the two standalone test drivers conformance.zig and document_property.zig. The original package hash is `yaml-0.6.0-MIhruJByDQA7YzTxNpJRb_H2AFnhqBw17iZ9FCCqUBJZ`. Verify replacements against the pinned upstream tree and refresh the checksums when upgrading.

The library is bundled so a package consumer can build from one archive without fetching a second package. Keep source formatting as distributed by upstream.
