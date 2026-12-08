# ADR-002: Lua Frontend and Rust Backend Architecture

- **Status**: Accepted
- **Date**: 2026-12-04

## Context

Neovim's LuaJIT runtime is ideal for UI layout, buffer/window management, keymaps, and highlight
rendering, but parsing multi-hundred-megabyte CSVs, XLSX archives, or continuous log streams inside
Neovim's single-threaded event loop would block editing and exhaust LuaJIT's 2 GB memory limits.

## Decision

Split Specio into two cooperating components:

1. **Neovim Lua frontend (`lua/specio/`)**: Uses only native Neovim `>= 0.11` APIs (`vim.api`,
   `vim.uv`, `vim.mpack`, `vim.ui`, `vim.keymap`, extmarks, highlight groups) with zero mandatory
   plugin dependencies.
2. **Persistent Rust companion executable (`specio-core`)**: Handles all file I/O, parsing, indexing,
   filtering, sorting, searching, and export work asynchronously off Neovim's main thread.

## Consequences

- Neovim remains responsive even while indexing or sorting large files.
- Format parsing benefits from memory-safe, zero-cost Rust crates (`csv`, `serde`, `calamine`,
  `regex`) without requiring Python, Node.js, or LibreOffice.
- Requires distributing precompiled `specio-core` binaries or building from source (addressed in
  ADR-007).
