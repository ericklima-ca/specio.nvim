# Specio.nvim

**See beyond raw data.**

An extensible, local-first, high-performance data exploration, inspection, and visualization workspace for Neovim (`>= 0.11`).

> **Development status:** Phases 0–4 are implemented and tested — covering all 6 MVP formats (`.csv`, `.tsv`, `.json`, `.jsonl`/`.ndjson`, `.xlsx`, `.log`) and all 4 principal visualization providers (Table, Tree, Workbook, Event Stream) plus Raw view. Profiling/charts/in-memory `specio.inspect()` API (Phase 5) and prebuilt GitHub Release binaries (Phase 6) are planned next.

## Product Philosophy

- **Local-first & read-only by default** — never modifies source files, zero telemetry, zero network listeners.
- **Native Neovim UX** — pure native Lua (`vim.api`, `vim.uv`, `vim.mpack`, `vim.ui`, extmarks, highlight groups) with zero mandatory plugin dependencies (no Telescope, Plenary, Nui, or Nerd Fonts required).
- **Colorscheme-adaptive** — all `Specio*` highlight groups link to standard Neovim groups (`default = true`) for light and dark themes.
- **Off-main-thread engine** — a persistent Rust companion binary (`specio-core`) handles parsing, byte-offset indexing, filtering, sorting, searching, and exports asynchronously over stdio MessagePack-RPC.
- **Ecosystem-ready** — standalone by design, built to complement sister plugins (`Nuntio.nvim` for HTTP/APIs and `Qaero.nvim` for SQL/databases) without duplicating their responsibilities.

## Supported Formats

| Format | Extensions | Default View | Status |
|---|---|---|---|
| Comma-separated values | `.csv` | Table (`raw` available) | Implemented (Phase 1) |
| Tab-separated values | `.tsv` | Table (`raw` available) | Implemented (Phase 1) |
| Delimited / JSON Neovim buffers | unsaved/unnamed buffers | Auto-detected (`table` / `tree`) | Implemented (Phase 1–2) |
| JSON | `.json` | Tree (`table` for arrays of objects, `raw`) | Implemented (Phase 2) |
| JSON Lines | `.jsonl`, `.ndjson` | Table (`tree` per record, `events`, `raw`) | Implemented (Phases 2 & 4) |
| Excel Workbook | `.xlsx` | Workbook (`table` via Dataset Mode) | Implemented (Phase 3) |
| Logs | `.log` | Event stream (`raw` available) | Implemented (Phase 4) |

## Implemented Features (Phases 0–4)

- **Standards-aware CSV/TSV engine**: UTF-8 BOM stripping, delimiter auto-detection (`,`, `\t`, `;`, `|`, plus manual override), header detection with override, multiline quoted fields, escaped quotes, CRLF/LF line endings, duplicate header disambiguation, and ragged-row preservation without silent data loss.
- **Semantic value preservation**: distinguishes empty strings (`""`), explicit unquoted `null`, missing fields in short rows (`∅`), numeric `0`, boolean `false`, leading-zero string identifiers (e.g., `00101`), and invalid UTF-8 cells (`invalid` with diagnostic details).
- **Virtualized Table view**: constant-size Neovim buffer backed by a bounded LRU page cache, overscan prefetching, frozen column headers, optional frozen row numbers, type-aware alignment and highlighting, horizontal/vertical navigation, column resizing/reordering/visibility controls, and rectangular range selection.
- **Cell Inspector**: adaptive side split (on wide terminals) or floating panel displaying column/row metadata, semantic and inferred types, byte size, exact source file & 1-based line number, safely sanitized multiline values, quick copy (`y`), and source jump (`gd`).
- **Typed filtering, sorting, search, and export**:
  - 13 structured filter operators (`eq`, `neq`, `contains`, `not_contains`, `starts_with`, `ends_with`, `gt`, `gte`, `lt`, `lte`, `is_null`, `is_not_null`, `regex`) with `AND`/`OR` combinators and no arbitrary code evaluation.
  - Stable, type-aware multi-column sorting with deterministic `nulls: last | first` placement and instant reset to source order.
  - Plain-text and bounded regex search (global or column-scoped, case-insensitive or case-sensitive) with match highlighting and `n`/`N` navigation.
  - Safe CSV/TSV/JSON export to register/clipboard or a new file (refuses to overwrite the active source file).
- **Read-only Raw view**: paginated source inspection (`:Specio raw` / `R`) that preserves active filters/sorts when switching back to Table view.
- **Interactive JSON Tree view & JSONL support**:
  - Standards-compliant RFC 8259 JSON parser preserving exact key order, source line/byte coordinates, duplicate keys (flagged via diagnostics), and arbitrary-precision integers (> 53-bit / > `i64` preserved losslessly as raw text), guarded by a 128-level nesting limit.
  - Lazy child loading with paginated `"Load more..."` for large containers, bounded recursive expansion (`E`), sibling navigation (`]n`/`[n`, `J`/`K`), structural key/value/regex search that auto-expands ancestors, adaptive Node Inspector, JSON Pointer (`gp`) / JSONPath (`gP`) / subtree (`Y`) copying, and `gd` source jump.
  - Seamless Table projection (`T` / `:Specio table`) for homogeneous JSON arrays of objects and byte-offset-indexed JSONL files (isolating malformed records in `_error` without hiding valid rows, and inspecting any focused JSONL record as an expandable Tree with `]r`/`[r` stepping).
- **XLSX Workbook view & Dataset Mode**:
  - Powered by `calamine` with upfront ZIP Central Directory security validation (rejects encrypted/legacy OLE2 `.xls` files, corrupt archives, excessive entry counts, and zip-bomb decompression ratios).
  - Lazy on-demand worksheet loading preserving original sheet order, exact Excel coordinates (`A1`, `C3:F9` offset ranges never shifted to `A1`), merged cell regions (directional continuation glyphs, anchor resolution in Formula Bar & Cell Inspector), sparse blank cells, Excel error cells (`#DIV/0!`), live formula bar, stored cached value inspection (explicitly distinguished from live recalculation), formula & value search, range selection/copy/export, and Dataset Mode (`d` / `:Specio table`) projecting any range into full filterable/sortable Table view without altering the workbook.
- **Log Event Stream & Live Follow**:
  - Compact byte-offset event indexing supporting standard ISO timestamped logs, JSON logs, logfmt, syslog, and plain unstructured text without hiding unparseable lines.
  - Automatic multiline stack-trace grouping (`at ...`, `Caused by:`, `Traceback`, `stack backtrace:`, indented continuations) with full Event Inspector displaying parsed structured `fields` and sanitized multiline bodies.
  - Instant severity filtering (`f` / `F`) directly on the in-memory index, text & regex filtering/search (`re:`, `cs:`), error/warning jumps (`]e`/`[e`, `]w`/`[w`), and seamless `.jsonl` Event Stream view (`E` / `:Specio events`).
  - Non-blocking live follow (`Space`) with partial-line deferral, auto-pause on upward scroll, resume with backlog ingestion (`Space` / `G`), and automatic detection/reload on file truncation or Unix inode rotation.
- **Security & reliability**: ANSI escape and Unicode BiDi sanitization prior to rendering, 16 MiB RPC frame limit, 128-level JSON depth cap, XLSX zip-bomb & encryption guards, regex compile/DFA limits, structured errors, request cancellation, stale-file detection, and automatic recovery if `specio-core` terminates unexpectedly.

## Installation (Source Build)

Prebuilt GitHub Release binaries (`:Specio install`) will be introduced in Phase 6. Currently, build `specio-core` locally with Cargo (`rustc` + `cargo` required):

```bash
cd core && cargo build --release
```

With [lazy.nvim](https://github.com/folke/lazy.nvim) (pointing at your local clone or repository):

```lua
{
  dir = "/path/to/specio.nvim", -- or "OWNER/specio.nvim" once published
  cmd = { "Specio" },
  opts = {},
}
```

Verify your environment inside Neovim:

```vim
:checkhealth specio
```

## Quick Start

1. Open any `.csv` or `.tsv` file in Neovim (or try `tests/fixtures/inventory.csv`).
2. Run `:Specio`.
3. Navigate with `h`/`j`/`k`/`l`, press `<CR>` to inspect a cell, `/` to search, `f` to filter, `s` to sort, `v` to select a range, `y` to copy, `gd` to jump to the original line, `?` for contextual help, and `q` to close.

## Commands

| Command | Action |
|---|---|
| `:Specio` | Inspect the current buffer or file |
| `:Specio open [path]` | Open a file (prompts if omitted) |
| `:Specio goto [n]` | Jump to 1-based row or line `n` (prompts if omitted) |
| `:Specio table` | Switch workspace to Table view |
| `:Specio tree` | Switch workspace to Tree view (JSON / JSONL) |
| `:Specio workbook` | Switch workspace to Workbook view (XLSX) |
| `:Specio events` | Switch workspace to Event Stream view (Logs / JSONL) |
| `:Specio raw` | Switch workspace to Raw view |
| `:Specio refresh` | Re-read active source from disk |
| `:Specio close` | Close active workspace (or all workspaces) |
| `:Specio profile` / `chart` / `install` / `update` | Planned commands (report clear status explanations) |

## Default Keymaps (Buffer-Local)

### Table View

| Key | Action |
|---|---|
| `h`, `j`, `k`, `l` | Navigate cells (supports Vim `[count]`) |
| `Shift+Up` / `Shift+Down` | Jump previous / next page of rows (also `PageUp` / `PageDown`) |
| `Shift+Left` / `Shift+Right` | Jump previous / next screen of columns |
| `gg`, `G`, `[n]G` | First / last row, or jump directly to row `n` |
| `go` | Prompt to jump to row number |
| `0`, `$` | First / last visible column |
| `<C-d>`, `<C-u>` | Scroll half page down / up |
| `<CR>` | Open Cell Inspector |
| `/` | Search (optional prefixes: `re:` regex, `cs:` case-sensitive, `col:` current column) |
| `n`, `N` | Next / previous search match |
| `f` / `F` | Open filter builder / clear all filters |
| `s` / `S` | Open sort options / reset sort order |
| `v` / `<Esc>` | Toggle range selection / clear selection & search |
| `y` / `e` | Copy selected cell or range / export (`csv`, `tsv`, `json`) |
| `c` | Column visibility and reordering |
| `>` / `<` | Widen / narrow current column |
| `gd` | Jump to original source file & line |
| `T` / `R` | Switch to Tree view (JSON/JSONL) / Raw view |
| `r` / `?` / `q` | Refresh / contextual help / close workspace |

### Tree View (JSON / JSONL)

| Key | Action |
|---|---|
| `j`, `k`, `Shift+Up`/`Down`, `gg`/`G`, `go` | Navigate, page, and jump to visible node line |
| `Space` / `l` / `Right` | Expand or collapse container node |
| `h` / `Left` | Collapse expanded node or jump to parent |
| `]n` / `[n` (`J` / `K`) | Next / previous sibling node |
| `E` / `C` | Bounded recursive expand / collapse all |
| `<CR>` | Open Node Inspector (full value, subtree, Pointer, Path) |
| `/` (`n` / `N`) | Structural search (`key:`, `val:`, `re:`, `cs:`), auto-expanding ancestors |
| `y` / `Y` | Copy scalar value / copy complete JSON subtree |
| `gp` / `gP` | Copy canonical JSON Pointer / human-readable JSONPath |
| `]r` / `[r` | Next / previous record (JSONL) |
| `gd` / `T` / `R` | Jump to source / switch to Table view / Raw view |

### Event Stream View (Logs / JSONL)

| Key | Action |
|---|---|
| `j`, `k`, `Shift+Up`/`Down`, `gg`/`G`, `go` | Navigate, page, and jump to event (`k`/scroll up pauses live follow; `G` resumes) |
| `Space` | Toggle live follow / pause / resume |
| `f` / `F` | Filter by severity presets, custom levels, or text/regex / clear all filters |
| `]e` / `[e` | Jump to next / previous `ERROR` or `FATAL` event |
| `]w` / `[w` | Jump to next / previous `WARN` event |
| `<CR>` | Open Event Inspector (multiline stack trace & structured fields) |
| `/` (`n` / `N`) | Search events (prefixes: `re:` regex, `cs:` case-sensitive) |
| `y` / `gd` | Copy raw event / jump to original source file & line |
| `T` / `R` | Switch to Table view (JSONL) / Raw view |

## Configuration

No configuration is required. Override defaults via `require("specio").setup({...})`:

```lua
require("specio").setup({
  core = {
    path = nil, -- auto-discovers local build, data dir, or PATH
    auto_install = false,
    log_level = "warn",
  },
  ui = {
    layout = "tab", -- "tab" | "split" | "vsplit" | "float"
    icons = true,   -- set false for pure ASCII glyphs
    show_help = true,
    show_status = true,
    border = "rounded",
  },
  table = {
    row_numbers = true,
    freeze_header = true,
    min_column_width = 6,
    max_column_width = 40,
    overscan = 20,
  },
  keymaps = {
    enabled = true,
    close = "q",
    inspect = "<CR>",
    search = "/",
    filter = "f",
    sort = "s",
  },
})
```

## Public Lua API

```lua
local specio = require("specio")

specio.setup({})

specio.open({
  path = "/path/to/inventory.csv",
  view = "table", -- or "raw"
  layout = "tab", -- optional override
})

specio.refresh()
specio.close()
```

> The in-memory `specio.inspect({ format = "json" | "table", ... })` API for Nuntio/Qaero integration is scheduled for Phase 5.

## Architecture Overview

See [docs/architecture.md](docs/architecture.md), [docs/protocol.md](docs/protocol.md), and Architecture Decision Records in [docs/adr/](docs/adr/).

## Measured Performance (Phase 1)

Measured locally via `./scripts/bench_csv.sh` using the release `specio-core` binary on **Apple M4 MacBook Air (16 GB RAM, macOS arm64)** with **Neovim 0.12.7**:

| Scenario | Measured |
|---|---|
| `plugin/specio.lua` load time (lazy init) | `0.26 ms` |
| Small CSV (7 rows, `inventory.csv`) cold open + first viewport | `3.83 ms` |
| Small CSV (7 rows, `inventory.csv`) warm open + first viewport | `1.03 ms` |
| Cached table navigation (avg per move + render) | `0.10 ms` |
| 1,000,000-row CSV (`42.5 MiB`) open & byte-offset index | `44.7 ms` |
| 1,000,000-row CSV open + first viewport render | `47.1 ms` |
| 1,000,000-row CSV jump to row 1,000,000 (`G`) + seek | `3.16 ms` |
| 1,000,000-row CSV cached navigation (avg per move) | `0.19 ms` |
| 1,000,000-row CSV 2-clause typed filter (`40,000` matches) | `100.8 ms` |
| 1,000,000-row CSV sort filtered (`40,000` rows) by float column | `58.8 ms` |
| `specio-core` RSS after 1M-row open, filter, and sort | `40.1 MiB` |

*Limitations of current measurements:* Synthetic 7-column ASCII CSV on local NVMe SSD; sorting an unfiltered 1,000,000-row file by a long-string column will allocate proportional sort keys and take longer than sorting 40,000 numeric rows.

## Known Limitations

- Very wide tables (`> 500` columns) currently fetch the first 500 columns per page; horizontal backend column paging for `> 500`-column datasets will be added if needed.
- XLSX formulas display their stored cached results (Specio intentionally does not recalculate spreadsheets). Legacy binary `.xls` and encrypted `.xlsx` workbooks are rejected with actionable diagnostics.
- Prebuilt binary downloads (`:Specio install` / `:Specio update`) are not yet published (Phase 6).
- `stylua` and `luacheck` are configured (`.stylua.toml`, `.luacheckrc`) but require installing those tools to run locally.

## Roadmap

- **Phase 0 (Done)**: Repo setup, ADRs, MessagePack-RPC v1 protocol, Rust core, async Lua client, lifecycle, health check.
- **Phase 1 (Done)**: CSV/TSV byte-offset adapter, virtualized Table view, Raw view, Cell Inspector, filter/sort/search/export, source jump.
- **Phase 2 (Done)**: RFC 8259 JSON parser, Hierarchical Tree view, lazy children & recursive expand, structural search with auto-expand, JSON Pointer/JSONPath, JSON array-of-objects Table projection, byte-offset JSONL with malformed record isolation and per-record Tree inspection.
- **Phase 3 (Done)**: XLSX workbook adapter (`calamine`), archive security guards, lazy multi-sheet navigation (`]s`/`[s`/`w`), original offset/sparse coordinates, merged cells, live formula bar & cached-value inspector, range export, and Dataset Mode Table projection.
- **Phase 4 (Done)**: Log event stream adapter (`.log` + `.jsonl` Event Stream view), multi-format parser, multiline stack-trace grouping, severity/text/regex filtering, live tailing with partial-line deferral and rotation/truncation reload, and Event Inspector.
- **Phase 5 (Next)**: Public `specio.inspect()` in-memory API, column profiling, terminal-native charts.
- **Phase 6**: Cross-platform GitHub Release binaries with SHA-256 verification and `:Specio install`/`update`.

## License

[MIT](LICENSE)
