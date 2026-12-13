# ADR-009: Workspaces as First-Class Neovim Buffers

- **Status**: Accepted
- **Date**: 2026-12-09

## Context

Until now a Specio workspace was a disposable view. Its buffer used `bufhidden=wipe` and
`buflisted=false`, so switching to another file wiped it and closed the backend session.
Returning to a dataset meant running `:Specio` again and losing the cursor, filters, sort,
expanded tree nodes, worksheet and viewer overrides. The workspace was also tied to the window
it opened in.

## Decision

A Specio workspace is a listed, persistent Neovim buffer. Native buffer navigation (`:b`,
`<C-^>`, `:bn`/`:bp`, bufferlines, Snacks, Telescope, `:ls`) reaches it, and Specio adds no
tab bar of its own for open files. Persistence lasts for the current Neovim process only.

### Identity layers

| Layer | Owner | Lifetime |
|---|---|---|
| Source identity (`source_key`) | `session.lua` | `file:<realpath>` or `buffer:<bufnr>` (plus `changedtick`) |
| Backend session (`session_id`) | `specio-core` | Until the workspace closes; replaced on reconnect |
| Workspace state (`workspace_id`, views) | `Session` object | Until explicit close |
| Neovim buffer (`buf`) | Workspace | Same as the workspace |
| Window / tab placement | Neovim | Any number, including none |

The registry is keyed by `workspace_id`, not `session_id`, because a reconnected workspace gets
a new `session_id` from a restarted core whose IDs can collide with other workspaces' old ones.

### Invariants

1. **One workspace per source.** `open` reuses an existing workspace for the same `source_key`
   and compatible options (`format`, `delimiter`, `has_header`), focusing it instead of creating
   a duplicate. If the reused workspace is currently hidden, it is displayed in the current
   window unless an explicit `layout` override is provided (`ui.layout` governs initial
   creation). Concurrent opens of the same source share one in-flight request. `reuse = false`
   opts out. An edited unsaved buffer (changed `changedtick`) opens a fresh snapshot.
2. **No window owns a workspace.** Closing a window or tab never closes the workspace while its
   buffer is alive (`bufhidden=hide`). One buffer may show in several windows; the active one
   is the current window if it shows the buffer, otherwise the last one used.
3. **Explicit close only.** `q`, `:Specio close`, `specio.close()`, `:bdelete` and `:bwipeout`
   close a workspace. Each one releases the backend session exactly once (`session.close`),
   removes autocommands and notification subscriptions, closes the Inspector and restores
   affected windows. `q` closes the window only if Specio created it and it is not the last
   window. Otherwise that window switches to the alternate or most recent listed buffer.
4. **Window appearance stays local.** Specio's window options are set with `scope = "local"`,
   so Neovim restores the window's own options when it shows another buffer. The workbook's
   highlight namespace belongs to the window rather than the buffer, so Specio saves it on
   `BufWinEnter` and restores it on `BufWinLeave`/`WinClosed`. New windows split from a Specio
   window inherit the saved namespace.
5. **Hidden workspaces do no work.** While hidden, `render()` only marks the workspace
   `render_dirty` and no viewport fetches go out. Async responses still update logical state,
   but they never move another window's cursor, steal focus or open an Inspector. A workspace
   redraws when shown if it is dirty or the new window's size differs from the last render.
6. **Live log follow pauses when hidden.** Hiding a following log, or switching to another view
   inside its workspace, sends `events.pause`. Showing the workspace again sends `events.resume`,
   which reads the lines appended in the meantime. A pause the user made stays in place across
   hide and show.
7. **Backend loss is per workspace.** If `specio-core` exits, every workspace is marked
   `backend_lost` and visible ones say so. `r` / `:Specio refresh` reopens the source into the
   same buffer with a new backend session.

## Consequences

- Workspaces fit into bufferline, buffer pickers and `:ls` with no integration code.
- `:Specio switch` (`gw`) is a lightweight picker (`vim.ui.select`, or Snacks / Telescope when
  installed, set by `ui.picker`) for users who want only Specio workspaces listed.
- Listed `specio://` buffers appear in `:ls`; users who never return to datasets close them with `q`.
- `ui.layout` defaults to `"current"`, opening workspaces in place like `:edit` instead of
  spawning a new tab per file (`"tab"`, `"split"`, `"vsplit"`, and `"float"` remain supported).
- Restoring workspaces across Neovim restarts is out of scope for this decision.
