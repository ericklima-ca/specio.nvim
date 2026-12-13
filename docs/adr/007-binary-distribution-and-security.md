# ADR-007: Binary Distribution and Supply-Chain Security

- **Status**: Accepted
- **Date**: 2026-12-04

## Context

End users installing Specio.nvim via plugin managers (e.g., lazy.nvim) should not be forced to
install a Rust toolchain, while developers need frictionless local builds. Automatically executing
unverified downloaded binaries introduces supply-chain risk.

## Decision

1. Never automatically download or execute binaries without explicit user authorization
   (`core.auto_install = false` by default; explicit `:Specio install` / `:Specio update` commands).
2. Resolution order for `specio-core`:
   1. Explicit `config.core.path` if configured.
   2. Local plugin build (`core/target/release/specio-core`, then `core/target/debug/specio-core`)
      for source builds and development.
   3. User Neovim data directory (`vim.fn.stdpath("data") .. "/specio/bin/specio-core"`).
   4. `specio-core` on `PATH` if present.
3. GitHub Releases (`.github/workflows/release.yml`) publish platform binaries (`macos-arm64`,
   `macos-x86_64`, `linux-arm64`, `linux-x86_64`, `windows-x86_64`) alongside `SHA256SUMS`, and
   `lua/specio/core/installer.lua` enforces HTTPS (TLS >= 1.2) and verifies SHA-256 checksums on a
   temporary file before marking executable or atomically moving the binary into place.
4. `:checkhealth specio` validates Neovim version, binary discovery, version/protocol handshake, and
   active format adapters.

## Consequences

- Safe by default: no unexpected network access on plugin load.
- Clear separation between local source builds (`core/target/`) and verified GitHub Release binary
  installation (`stdpath("data")/specio/bin/`).
