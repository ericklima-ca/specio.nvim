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
3. Release artifacts (Phase 6) will publish platform binaries (`macos-arm64`, `macos-x86_64`,
   `linux-arm64`, `linux-x86_64`, `windows-x86_64`) alongside signed/published `SHA256SUMS`, and the
   installer must verify SHA-256 checksums before moving the binary into place or executing it.
4. `:checkhealth specio` validates Neovim version, binary discovery, version/protocol handshake, and
   active format adapters.

## Consequences

- Safe by default: no unexpected network access on plugin load.
- Clear separation between local source builds (available immediately in Phase 0/1) and GitHub
  Release binary distribution (completed in Phase 6).
