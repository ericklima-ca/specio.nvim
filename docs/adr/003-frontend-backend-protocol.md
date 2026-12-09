# ADR-003: Frontend–Backend Protocol

- **Status**: Accepted
- **Date**: 2026-12-04
- **Amended by**: [ADR-009](009-source-faithful-spreadsheet-presentation.md) (2026-12-09) — additive v1 `workbook.presentation` capability and `workbook.sheet_layout` method

## Context

The frontend and `specio-core` must communicate over stdin/stdout with MessagePack-RPC while
supporting asynchronous non-blocking requests, bidirectional progress notifications, cancellation,
binary cleanliness, and standalone protocol testing.

During pre-implementation verification on Neovim 0.12:
- `vim.fn.jobstart(..., { rpc = true })` coupled with `vim.rpcrequest` blocks Neovim's main thread
  synchronously, and incoming notifications are dispatched as Neovim API calls rather than arbitrary
  client handlers.
- `vim.fn.jobstart(..., { rpc = false })` splits `on_stdout` on newlines and translates NUL bytes
  (`\0`), corrupting arbitrary binary MessagePack frames.
- `vim.uv.spawn` with `vim.uv.new_pipe(false)` provides 100% binary-clean stdio streams, and
  `vim.mpack.Unpacker()` natively decodes streaming MessagePack frames across arbitrary chunk
  boundaries.

## Decision

1. Spawn `specio-core` directly via `vim.uv.spawn` with raw stdin, stdout, and stderr pipes (no
   shell invocation).
2. Exchange standard MessagePack-RPC v1 frames (`[0, id, method, [params]]`, `[1, id, err, res]`,
   `[2, method, [params]]`) encoded via `vim.mpack.encode` / `vim.mpack.Unpacker()` on Lua and
   `rmpv` / `rmp-serde` on Rust.
3. Enforce a hard `16 MiB` maximum frame size on the Rust reader via bounded I/O before decoding.
4. Reserve `stdout` exclusively for MessagePack-RPC; route all diagnostics to `stderr`.
5. Include `session_id`, `source_revision`, and `view_revision` in data responses so the client
   deterministically discards stale asynchronous responses.
6. *(Amended by ADR-009)* Extend the v1 protocol additively via capability negotiation: cores
   advertising `workbook.presentation` expose `workbook.sheet_layout` and optional presentation
   fields (`presentation_version`, `style_id`, `styles`, `hidden`, `has_hidden_rows`,
   `has_hidden_cols`) while remaining backwards-compatible with older frontends and cores (see
   `docs/protocol.md`).

## Consequences

- True non-blocking async RPC with zero UI freezes and zero binary corruption.
- `specio-core` has zero Neovim-specific protocol coupling and can be integration-tested directly in
  both Rust and headless Neovim.
- The Lua client manages its own lightweight request-ID correlation table and timeouts (~150 lines).
