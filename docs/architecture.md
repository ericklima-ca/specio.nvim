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
Format Adapters       (delimited CSV/TSV, JSON, JSONL, XLSX, Logs)
    |
    v
Logical Data Models   (Tabular, Hierarchical, Workbook with source presentation, EventStream)
    |
    v
Data Operations       (viewport paging, cell inspection, filtering, sorting, search, export)
    |
    v
MessagePack-RPC       (async stdio transport via vim.uv + vim.mpack <-> specio-core)
    |
    v
Visualization Views   (Table, Tree, Workbook, Event Stream, Analytics, Raw)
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
  - `lifecycle.lua`: Resolves `specio-core` binary (configured path, local dev build, installed
    data path, or `PATH`) and detects host platform targets.
  - `installer.lua`: Downloads platform binaries and `SHA256SUMS` over HTTPS (`curl --proto =https
    --tlsv1.2`), verifies SHA-256 checksums before atomic installation into `stdpath("data")`, and
    supports `:Specio install` / `:Specio update` (ADR-007).
  - `client.lua`: Binary-safe MessagePack-RPC multiplexing over libuv pipes using `vim.mpack`,
    pending-request correlation, timeouts, cancellation requests, and notification dispatch.
- **Sessions & workspaces (`lua/specio/session.lua`)**: Tracks per-source state (`session_id`,
  `source_revision`, `view_revision`, active view, cursor, column visibility/order/widths,
  filters, sorts, search, file-change staleness). Each workspace is a listed, persistent Neovim
  buffer that no window owns. It is reused when its source is opened again, survives window
  and tab closes, pauses rendering and live follow while hidden, and releases its backend
  session only when closed explicitly (`q`, `:Specio close`, `:bdelete`). See
  [ADR-009](adr/009-persistent-workspaces.md).
- **Actions (`lua/specio/actions/`)**: Resolves the originating view or inspector and defines
  supported actions, availability, execution, and shortcuts. The palette, keyboard reference,
  footer hints, buffer-local mappings, and applicable Ex commands use the registry.
- **UI Primitives (`lua/specio/ui/`)**:
  - `highlights.lua`: Colorscheme-adaptive `Specio*` groups derived from native Neovim highlights.
  - `chrome.lua` and `icons.lua`: Shared headings, status, shortcuts, and terminal-width-aware glyphs.
  - `modal.lua` and `frame.lua`: Specio-owned floating selectors, text prompts, file completion,
    and shared styling and geometry for floating windows.
  - `palette.lua`: Contextual action search using the shared selector.
  - `charts.lua`: Terminal-width bar, ranking, and Braille series rendering with ASCII fallback.
  - `layout.lua`: Places workspace buffers in the current window (default), a new tab, a
    split or a float. Applies Specio window options buffer-locally, saves and restores the
    per-window highlight namespace, and closes workspaces without closing the user's windows.
  - `switcher.lua`: The `:Specio switch` picker shows filename, format, view and the shortest
    distinguishing path for same-named workspaces.
  - `inspector.lua`: Full-value inspection with multiline handling, metadata, copy, and source jump.
  - `help.lua`: Keyboard reference for the active view or inspector.
  - `picker.lua`: Native dialog flows for filters, sorts,
    columns, and exports.
- **Views (`lua/specio/views/`)**:
  - `table.lua`: Virtualized table view with bounded LRU page cache, overscan prefetching, frozen
    header synchronization, horizontal column scrolling, range selection, search/filter/sort UX,
    and semantic type highlighting.
  - `analytics.lua`: Native log dashboard, chart navigation, and drill-down into the Event Stream.
    It requests bounded aggregates and shares filters and follow state with the Event Stream.
  - `raw.lua`: Read-only raw source viewer using paged backend reads so large files never freeze
    Neovim.
  - `workbook.lua`: Workbook view in three presentations (ADR-008): `source` draws the sheet from
    A1 with its own widths, row heights, wrapping, styles, borders, gridline setting, frozen
    panes, merged regions and hidden rows and columns; `compact` keeps the source styles with
    one line per row; `semantic` is the pre-ADR-008 type-colored view. Viewer overrides (freeze,
    autofit, wrap, gridlines, reveal hidden, presentation) never touch the file.
- **Grid (`lua/specio/ui/grid/`)**, shared by the Workbook and Table views (design §6):
  - `axis.lua`: pure one-dimensional geometry: which tracks fit, keeping the cursor visible,
    paging, variable row heights.
  - `pages.lua`: two-dimensional page cache: 100-row pages filled one column window at a time,
    LRU eviction, pinned pages for frozen rows, stale-response protection.
  - `compose.lua`: one logical row into buffer lines and extmarks: boundary columns, text
    overflow into known-blank cells, alignment, wrapped lines, merged regions.
  - `borders.lua`: which glyph each column boundary shows (source border, gridline, frozen
    separator) and horizontal borders as underlines.
  - `style.lua`: source styles as highlight groups in a Specio-owned namespace bound to the
    workbook's windows; bounded, deduplicated, contrast-lifted on the terminal background.
  - `wrap.lua`: word wrapping by display width.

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
  - `xlsx.rs`, `xlsx_layout.rs`, `xlsx_guard.rs`: worksheet values and formulas through calamine,
    and the source presentation calamine does not expose (column widths, row heights, panes,
    hidden rows and columns, merges, gridline setting, themes) read from the package's XML parts
    through its relationships. Before any part is read, `xlsx_guard.rs` checks the archive's
    size, total uncompressed size, compression ratio and entry count. The layout reader also
    caps each small XML part (workbook, styles, theme, relationships) at 8 MiB.
- **`models/`**: Capability-oriented logical data models (`TabularModel`, `CellValue`, `CellKind`,
  `ColumnSchema`, `SourceLocation`). Distinct variants preserve `Empty`, `Null`, `Missing`,
  `Integer(0)`, `Boolean(false)`, `Blank`, and `Invalid` without conflation.
  - `workbook.rs`: worksheets with absolute coordinates, loaded lazily and bounded (at most 8
    loaded; inactive ones hold at most 2,000,000 cells together).
  - `presentation.rs`: one style registry per workbook (each style resolved once, referenced by
    id), per-sheet style runs and a merge index.
  - `numfmt.rs`: display-only number formatting for a subset of Excel format codes, with month
    and day names in the viewer's locale.
- **`operations/`**:
  - Structured typed filter expressions (`AND`/`OR` groups, 13 operators, bounded regex engine, no
    arbitrary code evaluation).
  - Stable, type-aware multi-column sorting with deterministic null/missing placement.
  - Plain-text and regex search (global or column-scoped) with match coordinates.
  - Safe non-destructive export (CSV, TSV, JSON) for selections or filtered ranges.
- **`sessions/`**: Thread-safe `SessionManager` managing active sessions, revision numbers, derived
  view indices (`filtered_rows`), and per-request `CancellationToken` tracking.

## Current Implementation Status

- **Implemented**: Core engine and Neovim frontend (CSV/TSV Table view, JSON/JSONL Tree view,
  XLSX Workbook view with ADR-008 source presentation, Log Event Stream with live follow, Raw view,
  ADR-009 persistent workspaces and switcher, and ADR-007 GitHub Release packaging with SHA-256
  verified installer).
- **Planned (reserved in architecture & protocol)**:
  - Public in-memory `specio.inspect()` API, column profiling, and charts for tabular data.
