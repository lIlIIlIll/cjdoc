# Third-party notices

The cjdoc executable statically incorporates the following pinned dependencies.
Their license texts are distributed with every binary archive.

## markdown 0.9.0

- Upstream: <https://github.com/lIlIIlIll/markdown>
- Commit: `db4f9527944b589db8436669f1d255192388cee2`
- License: MIT
- Repository license text: `third_party/licenses/markdown-LICENSE`
- Binary-archive license text: `licenses/markdown-MIT.txt`

## Oros 0.1.0 (pure core and JSON algorithms)

- Upstream: <https://github.com/lIlIIlIll/oros>
- Commit: `798e8f11709ee062b01bc3b25cf111cc0c6e3e55`
- License: Apache-2.0 (`vendor/oros/LICENSE`, distributed as `licenses/oros-Apache-2.0.txt`)

`vendor/oros/vendor-manifest.toml` lists the unmodified upstream files and their
SHA-256 digests. It includes the two static package manifests and the pure
sources for JSON, Schema, encoding and their dependencies, not native providers,
macros or test suites. Source paths are relative to the pinned upstream tree.

The JSON implementation includes code adapted by Oros from
[yjson](https://github.com/lIlIIlIll/yjson/tree/419990fa8978f45ae2537c06b598bccb61e960e0).
Its Apache-2.0 license is retained in `vendor/oros/third_party/yjson/LICENSE`
and distributed as `licenses/yjson-Apache-2.0.txt`.

## Highlight.js 11.11.1 (optional generation-time adapter)

The separately installed package under `tools/highlight` uses Highlight.js core
and the JSON, Bash, Python, TOML/INI and YAML grammars. It is not statically
incorporated into cjdoc and must not be copied into generated websites.

- Upstream: <https://github.com/highlightjs/highlight.js>
- Release: <https://github.com/highlightjs/highlight.js/releases/tag/11.11.1>
- License: BSD-3-Clause (core and all five grammars)
- Repository license text: `third_party/licenses/highlight.js-LICENSE`
- Adapter-package license text: `tools/highlight/highlight.js-LICENSE`
- Adapter notice: `tools/highlight/NOTICE`
- Exact archive checksum: SHA-512 integrity in `tools/highlight/package-lock.json`
