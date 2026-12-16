# Specio.nvim

[![CI](https://github.com/ericklima-ca/specio.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/ericklima-ca/specio.nvim/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**See beyond raw data.**

An extensible, local-first, high-performance data exploration, inspection, and visualization workspace for Neovim (`>= 0.11`).

## Philosophy

- **Local-first & read-only by default** — never modifies source files, zero telemetry, zero network listeners.
- **Native Neovim UX** — pure native Lua (`vim.api`, `vim.uv`, `vim.mpack`, floating windows, extmarks, highlight groups) with zero mandatory plugin dependencies (no Telescope, Plenary, Nui, or Nerd Fonts required).
- **Colorscheme-adaptive** — all `Specio*` highlight groups link to standard Neovim groups (`default = true`) for light and dark themes.
- **Off-main-thread engine** — a persistent Rust companion binary (`specio-core`) handles parsing, byte-offset indexing, filtering, sorting, searching, and exports asynchronously over stdio MessagePack-RPC.
- **Standalone & composable** — works completely standalone while exposing a clean Lua API so other Neovim plugins (HTTP clients, database tools, log viewers) can hand off structured data without duplicating visualization.

## Supported Formats

| Format | Extensions | Default View | Alternate Views |
|---|---|---|---|
| Comma-separated values | `.csv` | Table | Raw |
| Tab-separated values | `.tsv` | Table | Raw |
| Delimited / JSON Neovim buffers | unsaved / unnamed buffers | Auto-detected (Table / Tree) | Raw |
| JSON | `.json` | Tree | Table (arrays of objects), Raw |
| JSON Lines | `.jsonl`, `.ndjson` | Table | Tree (per record), Event Stream, Analytics, Raw |
| Excel Workbook | `.xlsx` | Workbook | Table (Dataset Mode) |
| Logs | `.log` | Event Stream | Analytics, Raw |

## Features

- **Standards-aware CSV/TSV engine**: UTF-8 BOM stripping, delimiter auto-detection (`,`, `\t`, `;`, `|`, plus manual override), header detection with override, multiline quoted fields, escaped quotes, CRLF/LF line endings, duplicate header disambiguation, and ragged-row preservation without silent data loss.
- **Semantic value preservation**: distinguishes empty strings (`""`), explicit unquoted `null`, missing fields in short rows (`∅`), numeric `0`, boolean `false`, leading-zero string identifiers (e.g., `00101`), and invalid UTF-8 cells (`invalid` with diagnostic details).
- **Virtualized Table view**: constant-size Neovim buffer backed by a 2-D column-windowed LRU page cache (scales beyond 500 columns), overscan prefetching, frozen column headers, optional frozen leading columns (`table.frozen_columns`), optional vertical gridlines (`table.gridlines`), optional text wrapping (`table.wrap`), optional row numbers, type-aware alignment and highlighting, horizontal/vertical navigation, column resizing/autofit (`=`/`g=`)/reordering/visibility controls, and rectangular range selection.
- **Column type icons**: Table headers show the sampled column type, including text (`ᴀ`), integer (`#`), decimal (`½`), boolean (`✓`), date (`▣`), date/time (`◷`), mixed (`◈`), and null (`∅`). The icons follow `ui.icon_style` and yield to names and sort/filter indicators in narrow columns. Set `ui.icons = false` to hide them.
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
  - Powered by `calamine` plus a streaming XML layout reader with upfront ZIP Central Directory security validation (rejects encrypted/legacy OLE2 `.xls` files, corrupt archives, excessive entry counts, and zip-bomb decompression ratios).
  - **Source-faithful spreadsheet presentation (ADR-008)**: renders sheets from `A1` in `source` mode (default), `compact` mode, or `semantic` mode using the workbook's own column widths, row heights, text wrapping, text overflow into blank neighbors, alignment, fonts, fills, borders, gridline visibility, frozen panes, merged regions, hidden rows/columns/sheets, and locale-aware Excel number/date formatting (`workbook.locale` or `v:lc_time`), with 4.5:1 WCAG AA contrast lifting for source font colors on terminal backgrounds and 3:1 lifting for borders.
  - **Reversible viewer overrides**: `:Specio freeze` / `unfreeze` (`zf`/`zF`), `autofit [all]` (`=`/`g=`), `wrap` (`zw`), `gridlines`, `hidden` (`zh`), `presentation`, and `reset-view` adjust display locally without modifying the file.
  - Lazy on-demand worksheet loading with bounded memory (at most 8 loaded sheets; inactive sheets capped at 2M cells) and 64-column viewport windows, live formula bar, Cell Inspector showing stored cached values, formulas, number formats, and source style facts, formula & value search, range selection/copy/export using stored values and absolute coordinates, and Dataset Mode (`d` / `:Specio table`) projecting any range into full filterable/sortable Table view.
- **Log Event Stream & Live Follow**:
  - Compact byte-offset event indexing supporting standard ISO timestamped logs, JSON logs, logfmt, syslog, and plain unstructured text without hiding unparseable lines.
  - Automatic multiline stack-trace grouping (`at ...`, `Caused by:`, `Traceback`, `stack backtrace:`, indented continuations) with full Event Inspector displaying parsed structured `fields` and sanitized multiline bodies.
  - Instant severity filtering (`f` / `F`) directly on the in-memory index, text & regex filtering/search (`re:`, `cs:`), error/warning jumps (`]e`/`[e`, `]w`/`[w`), and seamless `.jsonl` Event Stream view (`E` / `:Specio events`).
  - Non-blocking live follow (`Space`) with partial-line deferral, auto-pause on upward scroll, resume with backlog ingestion (`Space` / `G`), and automatic detection/reload on file truncation or Unix inode rotation.
- **Security & reliability**: ANSI escape and Unicode BiDi sanitization prior to rendering, 16 MiB RPC frame limit, 128-level JSON depth cap, XLSX zip-bomb & encryption guards, regex compile/DFA limits, structured errors, request cancellation, stale-file detection, and automatic recovery if `specio-core` terminates unexpectedly.

## Installation

Requires **Neovim >= 0.11**.

### Prebuilt Binary (Recommended — no Rust required)

Prebuilt `specio-core` binaries for `macos-arm64`, `macos-x86_64`, `linux-x86_64`, `linux-arm64`, and `windows-x86_64` are published on GitHub Releases with `SHA256SUMS` verification (`curl` required; binaries are verified before installation).

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "ericklima-ca/specio.nvim",
  version = "*",
  build = ":Specio install",
  cmd = { "Specio" },
  opts = {},
}
```

### Build from Source

Requires a stable Rust toolchain (`rustc` + `cargo`):

```lua
{
  "ericklima-ca/specio.nvim",
  build = "cd core && cargo build --release",
  cmd = { "Specio" },
  opts = {},
}
```

Or build manually from a local clone:

```bash
cd core && cargo build --release
```

Verify your environment inside Neovim:

```vim
:checkhealth specio
```

## Quick Start

1. Open any `.csv` or `.tsv` file in Neovim (or try `tests/fixtures/inventory.csv`).
2. Run `:Specio`.
3. Navigate with `h`/`j`/`k`/`l`, press `<CR>` to inspect a cell, `/` to search, `f` to filter, `s` to sort, `v` to select a range, `y` to copy, `gd` to jump to the original line, `?` for the action palette, and `q` to close.

## Commands

| Command | Action |
|---|---|
| `:Specio` | Inspect the current buffer or file |
| `:Specio open [path]` | Open a file (prompts if omitted); reuses its workspace if already open |
| `:Specio switch [query]` | Pick an open workspace (`gw`); a unique query match jumps directly |
| `:Specio actions` | Open the action palette for the current view or inspector |
| `:Specio goto [n]` | Jump to 1-based row or line `n` (prompts if omitted) |
| `:Specio table` | Switch workspace to Table view |
| `:Specio tree` | Switch workspace to Tree view (JSON / JSONL) |
| `:Specio workbook` | Switch workspace to Workbook view (XLSX) |
| `:Specio events` | Switch workspace to Event Stream view (Logs / JSONL) |
| `:Specio analytics` | Open Log Analytics in the current log or JSONL workspace |
| `:Specio chart [type]` | Open the log dashboard or a specific chart |
| `:Specio raw` | Switch workspace to Raw view |
| `:Specio refresh` | Re-read active source from disk |
| `:Specio freeze [cell]` / `unfreeze` | Freeze rows & columns before cursor or `cell` (e.g. `D5`) / unfreeze (Workbook view) |
| `:Specio autofit [all]` | Fit active column (or visible columns with `all`) to loaded text (Workbook view) |
| `:Specio wrap [on\|off\|toggle]` | Override text wrapping locally (Workbook view) |
| `:Specio gridlines [on\|off\|toggle]` | Override gridline visibility locally (Workbook view) |
| `:Specio hidden [on\|off\|toggle]` | Reveal or re-hide hidden rows & columns (Workbook view) |
| `:Specio presentation <source\|compact\|semantic>` | Switch workbook presentation mode |
| `:Specio reset-view` | Clear local view overrides and restore the workbook's own layout |
| `:Specio close` | Close the current workspace and release its backend session |
| `:Specio close all` | Close every workspace and release their backend sessions |
| `:Specio install [tag\|latest]` | Download, SHA-256 verify, and install the prebuilt `specio-core` binary |
| `:Specio update [tag\|latest]` | Update the installed `specio-core` binary to the latest (or given) release |
| `:Specio profile` | Planned column profiling command |

## Action Palette

Press `?` in any Specio view or inspector, or run `:Specio actions` from any buffer.
Type to filter available actions by name, alias, or keyword. Use the arrow keys to
navigate, `Enter` to execute, and `Esc` to return to the originating window.
With mouse input enabled, click a result to select it and double-click to execute.
Choose **Keyboard reference** to see the shortcuts for the current view. The palette
and footer use your configured shortcuts, including `keymaps.help` for the palette.

Specio uses the same native dialogs for filters, sorting, column management, search,
exports, worksheets, and workspace switching. Use `Tab` or `Shift+Tab` to complete file
paths and `Esc` to cancel a dialog. The earlier `ui.picker` setting is accepted for
compatibility. Specio dialogs use the built-in picker.

## Workspaces and Buffers

Each Specio workspace is a listed Neovim buffer (`specio://inventory.csv`). Switching to
another file keeps it alive with its view, cursor, worksheet, expanded nodes, filters, sort,
search, selection and viewer overrides, so you can come back the way you return to any buffer:
`<C-^>`, `:b inventory`, `:bn`, your bufferline, or Snacks / Telescope buffer pickers.
`:Specio switch` (`gw`) lists only Specio workspaces.

- Running `:Specio` on a file that is already open focuses its existing workspace (showing it in the current window if hidden, without creating a new tab).
- Closing a window or tab does not close the workspace; its buffer stays listed.
- `q`, `:Specio close` or `:bdelete` close the workspace and release its backend session.
- Hidden workspaces do no rendering or fetching. A log in live follow pauses while hidden and
  reads what was appended when you return.
- Workspaces last for the current Neovim session; they are not restored after a restart.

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
| `=` / `g=` | Autofit active / visible columns to loaded text |
| `gd` | Jump to original source file & line |
| `T` / `R` | Switch to Tree view (JSON/JSONL) / Raw view |
| `gw` | Switch Specio workspace |
| `r` / `?` / `q` | Refresh / actions / close workspace |

### Workbook View (XLSX)

| Key | Action |
|---|---|
| `h`, `j`, `k`, `l` | Navigate cells (supports Vim `[count]`; `j`/`k` move by logical row even on wrapped rows) |
| `Shift+Up` / `Shift+Down` | Jump previous / next page of rows below frozen rows (also `PageUp` / `PageDown`) |
| `Shift+Left` / `Shift+Right` | Jump previous / next screen of columns |
| `gg`, `G`, `[n]G` | First / last row, or Excel row `n` |
| `go` | Prompt to jump to an Excel cell (e.g. `D5`) or row number |
| `0`, `$` | First / last column of the used range |
| `]s` / `[s` / `w` | Next / previous worksheet / interactive worksheet picker |
| `<CR>` | Open Cell Inspector (formula, stored cached value, number format, source style facts) |
| `d` | Project a range into Dataset Mode (filterable/sortable Table view) |
| `/` (`n` / `N`) | Search values and formulas; next / previous match |
| `v` / `<Esc>` | Toggle rectangular range selection / clear selection & search |
| `y` / `e` | Copy stored cell or range / export (`csv`, `tsv`, `json`) |
| `>` / `<` | Widen / narrow active column |
| `=` / `g=` | Autofit active / visible columns to loaded text |
| `zf` / `zF` | Freeze rows & columns before cursor / unfreeze |
| `zh` / `zw` | Toggle hidden rows & columns / toggle wrapping |
| `gw` | Switch Specio workspace |
| `r` / `?` / `q` | Refresh / actions / close workspace |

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
| `gw` / `r` / `?` / `q` | Switch workspace / refresh / actions / close workspace |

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
| `A` | Open Log Analytics |
| `T` / `R` | Switch to Table view (JSONL) / Raw view |
| `gw` / `r` / `?` / `q` | Switch workspace / refresh / actions / close workspace |

### Log Analytics

Open a log or JSONL workspace, then press `A` in Event Stream or run `:Specio analytics`.
The dashboard shows event counts, average rate, severity distribution, event volume, and
frequent errors. Use `?` in Event Stream or Analytics to find charts, or run
`:Specio chart volume`, `severity`, `metric`, `histogram`, `fields`, `heatmap`, or `errors`.
Metric and field charts discover fields from structured JSON, JSONL, and logfmt events.

| Key | Action |
|---|---|
| `h` / `l`, `j` / `k` | Move between buckets or rows |
| `v`, then `h` / `l` | Select a time span across buckets |
| `P` | Toggle a preview of the first few events in the selected time span |
| `Enter` or double-click | Open the matching events in Event Stream |
| `Esc` in drilled Event Stream | Return to the chart with its previous filter and selection |
| `E` | Return to Event Stream |
| `f` / `F` | Edit or clear shared Event Stream filters |
| `t` / `i` | Choose a time range or bucket interval |
| `Space` | Start, pause, or resume live follow |
| `m` | Show mean, percentiles, or max in a metric time series |
| `p` | Group error messages by masking variable numbers and IDs |
| `e` | Export aggregates as JSON to a register or new file |

Charts use the current Event Stream filters and update as new events are indexed. Average rate
divides the number of comparable timestamped events by the elapsed time from first to last.
An explicit
bucket interval can widen to fit the viewport. Time ranges from `t` are anchored to the most
recent timestamp in the selection. Dated timestamps appear in UTC. Date-and-time strings
without a zone are interpreted as UTC. Clock-only logs are grouped by time of day when there
are no dated timestamps. Missing or ambiguous timestamps still count in severity and
frequency summaries. Large percentiles and histograms use bounded samples, and high-cardinality
rankings mark estimated counts with `~`.

## Configuration

No configuration is required. Override defaults via `require("specio").setup({...})`:

```lua
require("specio").setup({
  core = {
    path = nil, -- auto-discovers local build, data dir, or PATH
    auto_install = false, -- opt-in automatic download on first launch
    repo = "ericklima-ca/specio.nvim",
    version = nil, -- nil = match plugin version on install / latest on update
    log_level = "warn",
  },
  ui = {
    layout = "current", -- "current" | "tab" | "split" | "vsplit" | "float"
    icons = true,       -- set false for ASCII glyphs
    icon_style = "unicode", -- "unicode" | "nerd" | "ascii"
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
    frozen_columns = 0,  -- keep the first N visible columns on screen
    gridlines = "none",  -- "none" | "vertical"
    wrap = false,        -- wrap text cells (up to 8 lines per row)
  },
  workbook = {
    initial_view = "spreadsheet", -- "spreadsheet" | "dataset"
    show_formula_bar = true,
    presentation = "source",      -- "source" | "compact" | "semantic"
    locale = nil,                 -- month/day names, e.g. "pt_BR"; nil follows v:lc_time
    max_row_lines = 8,            -- tallest row in screen lines
    reveal_hidden = false,        -- start with hidden rows & columns shown
  },
  keymaps = {
    enabled = true,
    close = "q",
    inspect = "<CR>",
    search = "/",
    filter = "f",
    sort = "s",
    autofit = "=",
    autofit_all = "g=",
    freeze = "zf",
    unfreeze = "zF",
    toggle_hidden = "zh",
    toggle_wrap = "zw",
    workspaces = "gw",  -- open the workspace switcher
  },
})
```

## Public Lua API

```lua
local specio = require("specio")

specio.setup({})

specio.open({
  path = "/path/to/inventory.csv",
  view = "table",   -- or "raw"
  layout = "current", -- optional override ("current" | "tab" | "split" | "vsplit" | "float")
  reuse = true,     -- default: focus an existing workspace for this source
})

specio.actions()       -- contextual action palette
specio.switch()        -- workspace picker
specio.workspaces()    -- open workspaces, most recently used first
specio.current()       -- workspace in the current buffer, or nil
specio.refresh()
specio.close()         -- or specio.close({ all = true })
specio.install()       -- download & SHA-256 verify specio-core binary
specio.update()        -- update installed specio-core binary to latest release
```

> An in-memory `specio.inspect({ format = "json" | "table", ... })` API for third-party plugin integration is planned.

## Architecture

See [docs/architecture.md](docs/architecture.md), [docs/protocol.md](docs/protocol.md), and Architecture Decision Records in [docs/adr/](docs/adr/) — workspace lifecycle in [ADR-009](docs/adr/009-persistent-workspaces.md).

## Performance

Measured locally via `./scripts/bench_csv.sh` using a release `specio-core` binary on Apple Silicon (macOS arm64, 16 GB RAM, local NVMe SSD):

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

- XLSX formulas display their stored cached results (Specio intentionally does not recalculate spreadsheets). Legacy binary `.xls` and encrypted `.xlsx` workbooks are rejected with actionable diagnostics.
- Prebuilt binaries cover `macos-arm64`, `macos-x86_64`, `linux-x86_64`, `linux-arm64`, and `windows-x86_64`; other platforms can build from source with Cargo.
- `stylua` and `luacheck` are configured (`.stylua.toml`, `.luacheckrc`) for local linting and formatting if installed.

## Roadmap

- In-memory `specio.inspect()` Lua API for external plugin integration
- Column statistical profiling (`:Specio profile`) and charts for tabular datasets

## Contributing

See [docs/development.md](docs/development.md) for local build instructions, Rust and headless Neovim test suites, render goldens, and benchmarks.

## License

[MIT](LICENSE)
