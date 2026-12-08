# Specio.nvim Architecture

Specio.nvim is a local-first, read-only data exploration and visualization workspace for Neovim
(`>= 0.11`). Heavy parsing, indexing, filtering, sorting, searching, and export work run in a
persistent Rust companion process (`specio-core`), while Neovim renders virtualized views natively
in Lua using standard buffers, windows, extmarks, and highlight groups.

## Layered Design

```text
Data Sources          (local files, Neovim buffers, in-memory Lua datasets, live files)
    |
    v
Format Adapters       (delimited CSV/TSV; planned: JSON, JSONL, XLSX, Logs)
    |
    v
Logical Data Models   (Tabular; planned: Hierarchical, Workbook, EventStream)
    |
    v
Data Operations       (viewport paging, cell inspection, filtering, sorting, search, export)
    |
    v
MessagePack-RPC       (async stdio transport via vim.uv + vim.mpack <-> specio-core)
    |
    v
Visualization Views   (Table, Raw; planned: Tree, Workbook, EventStream)
    |
    v
Neovim Native UI      (tab/split/float workspace, frozen headers, extmarks, inspector)
```

## Responsibilities

### Lua Frontend (`lua/specio/`)

- **Entry & lazy loading (`plugin/specio.lua`, `lua/specio/init.lua`)**: Registers `:Specio` without
  eagerly loading heavy modules until first invocation.
- **Configuration (`lua/specio/config.lua`)**: Validates options with actionable error messages and
  provides sensible defaults requiring zero mandatory setup.
- **RPC Client & Lifecycle (`lua/specio/core/`)**:
  - `protocol.lua`: Protocol version constants, frame construction, structured error helpers.
  - `lifecycle.lua`: Resolves `specio-core` binary (configured path, local dev build, or installed
    data path), spawns the process with `vim.uv.spawn`, monitors stderr, performs graceful shutdown,
    and supports automatic crash recovery.
  - `client.lua`: Binary-safe MessagePack-RPC multiplexing over libuv pipes using `vim.mpack`,
    pending-request correlation, timeouts, cancellation requests, and notification dispatch.
- **Sessions (`lua/specio/session.lua`)**: Tracks per-source state (`session_id`, `source_revision`,
  `view_revision`, active view, cursor, column visibility/order/widths, filters, sorts, search,
  file-change staleness).
- **UI Primitives (`lua/specio/ui/`)**:
  - `highlights.lua`: Colorscheme-adaptive `Specio*` highlight groups linked to native Neovim groups.
  - `layout.lua`: Dedicated tab (default), horizontal/vertical split, or floating workspace layout
    with header, body, footer, and adaptive inspector panel.
  - `inspector.lua`: Full-value inspection with multiline handling, metadata, copy, and source jump.
  - `help.lua`: Context-sensitive floating keymap help.
  - `picker.lua`: Native `vim.ui.select` / `vim.ui.input` interactive flows for filters, sorts,
    columns, and exports.
- **Views (`lua/specio/views/`)**:
  - `table.lua`: Virtualized table view with bounded LRU page cache, overscan prefetching, frozen
    header synchronization, horizontal column scrolling, range selection, search/filter/sort UX,
    and semantic type highlighting.
  - `raw.lua`: Read-only raw source viewer using paged backend reads so large files never freeze
    Neovim.

### Rust Backend (`core/src/`)

- **`protocol/`**: Standard MessagePack-RPC framing over stdin/stdout with strict frame size caps
  (16 MiB) and dedicated blocking reader/writer tasks feeding bounded Tokio channels. Standard output
  is exclusively reserved for protocol traffic; diagnostics write strictly to stderr.
- **`sources/`**: Abstraction for read-only data inputs (`FileSource`, `BufferSnapshotSource`) with
  metadata (`size_bytes`, `modified_unix_ms`, staleness checks) and safe non-destructive I/O.
- **`adapters/`**: Format detection and parsing into logical models.
  - `delimited.rs`: Standards-aware CSV/TSV/custom-delimiter parser built on `csv::Reader` using
    raw byte records, UTF-8 BOM stripping, delimiter & header heuristics with override, multiline
    quoted fields, ragged row tracking, conservative reversible type inference, and byte-offset row
    indexing for low-memory random-access viewport reads.
- **`models/`**: Capability-oriented logical data models (`TabularModel`, `CellValue`, `CellKind`,
  `ColumnSchema`, `SourceLocation`). Distinct variants preserve `Empty`, `Null`, `Missing`,
  `Integer(0)`, `Boolean(false)`, `Blank`, and `Invalid` without conflation.
- **`operations/`**:
  - Structured typed filter expressions (`AND`/`OR` groups, 13 operators, bounded regex engine, no
    arbitrary code evaluation).
  - Stable, type-aware multi-column sorting with deterministic null/missing placement.
  - Plain-text and regex search (global or column-scoped) with match coordinates.
  - Safe non-destructive export (CSV, TSV, JSON) for selections or filtered ranges.
- **`sessions/`**: Thread-safe `SessionManager` managing active sessions, revision numbers, derived
  view indices (`filtered_rows`), and per-request `CancellationToken` tracking.

## Current Implementation Status

- **Implemented**: Phase 0 (Foundation, MessagePack-RPC transport, lifecycle, health checks, ADRs)
  and Phase 1 (CSV/TSV delimited adapter, tabular model, table viewport/search/filter/sort/export,
  raw view, cell inspector, source navigation).
- **Planned (reserved in architecture & protocol)**:
  - Phase 2: JSON & JSONL adapters and Tree view.
  - Phase 3: XLSX adapter and Workbook view.
  - Phase 4: Log adapter and live Event Stream view.
  - Phase 5: Public in-memory `specio.inspect()` API, column profiling, terminal charts.
  - Phase 6: Cross-platform release packaging, SHA-256 verified installer, benchmarks.
