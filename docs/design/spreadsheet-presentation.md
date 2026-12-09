# Spreadsheet Rendering and Viewport Improvements: Technical Design

- **Status**: Implemented (Deliveries A–D complete). Maintainer decisions are recorded in §15.
  Architectural decisions are recorded in
  [ADR-009](../adr/009-source-faithful-spreadsheet-presentation.md) (Accepted; gates G1–G5 met).
- **Date**: 2026-12-08
- **Scope**: Workbook view (XLSX) presentation fidelity, a grid infrastructure shared with Table
  view, and the protocol and Rust adapter changes they need.
- **Guiding rule**: Specio reveals the document; it does not reinterpret its appearance.

## 1. Summary

Today the Workbook view draws every cell independently: content-based widths clamped to 6–40
columns, a fixed two-space gap, type-based colors, and ellipsis truncation. It reads no
presentation metadata from the workbook.

This design adds source-faithful presentation in four independently shippable deliveries. The
central decisions are:

1. **Rust reports facts, Lua computes geometry.** `specio-core` extracts presentation metadata
   (styles, widths, heights, hidden dimensions, panes, merges, gridline flag) and reports it in
   source units. The Lua grid converts these units to terminal cells, because display widths
   depend on Neovim settings (`ambiwidth`, emoji width) that Rust cannot see.
2. **One extraction pass owned by Specio, plus one calamine pass.** calamine 0.39 already resolves
   cell styles (fonts, fills, borders, alignment, number formats, and theme, indexed and tinted
   colors). It exposes no sheet layout. A Specio-owned streaming pass over each worksheet part
   collects style ids, row attributes, merges and the layout prelude. calamine's one-pass
   `next_cell_with_formula` supplies values and formulas. Measured on a 1,000,020-cell sheet, this
   replaces today's three full passes (≈750 ms) with two (≈555 ms) while adding all presentation
   metadata (§4.4).
3. **A single virtualized buffer with four-region composition.** Frozen panes are a layout
   computation, not synchronized windows. Specio already re-renders the visible window into one
   buffer on every move, so the frozen corner, frozen rows, frozen columns and scrollable body are
   composed into the same lines.
4. **One boundary column between cells.** Each column boundary is exactly one terminal column. It
   shows a source border glyph, a dim gridline, a space, or overflowing text. Horizontal borders
   are drawn as underline attributes, so ordinary rows never double in height.
5. **Additive protocol changes behind a capability.** Protocol v1 stays. New optional fields and
   one new method are gated by a `workbook.presentation` capability, so a newer frontend still
   works with an older `specio-core`.

Section 15 lists decisions that need the maintainer. Section 13 is the delivery plan.

## 2. Current State (verified against `main` at `087d243`)

### 2.1 Rust workbook pipeline

- `adapters/xlsx.rs` validates the archive (`xlsx_guard.rs`: 100 MiB file, 256 MiB uncompressed,
  10,000 entries, 100× ratio, OLE2 and encryption rejection). It then makes **three full passes**
  over the worksheet XML through calamine: `worksheet_range`, `worksheet_formula`, and
  `merge_cells_by_sheet_name`. The last re-reads the whole sheet only to reach `<mergeCells>`.
- A loaded sheet is materialized as `HashMap<(usize, usize), WorksheetCell>`, capped at 2,000,000
  populated cells. Sheets load lazily and stay loaded for the life of the session.
- `col_widths` is a content heuristic: the character count of the raw value, clamped to 6–40.
- `merge_info_at` scans every merged region linearly for every cell in a viewport.
- Viewport coordinates are offsets relative to the used range's top-left cell. Rows or columns
  before the used range cannot be addressed.
- No presentation metadata is read: no styles, `<cols>`, row heights, hidden flags, `<sheetViews>`,
  panes, or `showGridLines`.

### 2.2 Lua Workbook view (`lua/specio/views/workbook.lua`, 1,519 lines)

- A single scratch buffer holds the title, formula bar, column letters, body, sheet tabs, status
  and hints. Every move calls `nvim_buf_set_lines(0, -1)`, clears the namespace, and re-adds all
  extmarks.
- Cells are fitted independently with `text.fit_cell()` and separated by `COL_GAP = "  "`.
  Numbers are right-aligned and everything else left-aligned.
- Colors come from inferred value types (`highlights.for_value`).
- Merged cells: covered cells show `←`, `↑` or `↖` continuation glyphs.
- Page cache: 100-row pages, LRU of 20 pages, revision-guarded responses.

### 2.3 Table view (`lua/specio/views/table.lua`, 1,508 lines)

Table view duplicates the viewport machinery almost verbatim: page cache and LRU,
`ensure_viewport_loaded`, `clamp_cursor`, `_ensure_cursor_col_visible`, the column-fitting loop,
the line and extmark assembly, and the selection, search and active-cell overlay priorities.
Provider-specific parts (column order and visibility, sort and filter indicators, schema headers)
are interleaved with this shared logic.

### 2.4 Findings from the assessment

| # | Finding | Impact |
|---|---|---|
| F1 | **Columns beyond 500 are never fetched.** Both views always request `col_offset = 0, col_limit = min(500, cols)`, and the core caps `MAX_VIEWPORT_COLS = 500`. Verified on a 600-column sheet: cells in columns 501+ render blank in Workbook view (`∅` in Table view), although `inspect_cell` returns their values. | Silent display data loss on wide sheets. Pre-existing. |
| F2 | `merge_info_at` is O(merges) per cell. A 100 × 12 page on a sheet with 12,000 merges costs 14.4 M comparisons. | Scales badly; merged geometry will need an index. |
| F3 | Each page carries every column (up to 500). A 100-row page of a 200-column sheet is 1.5 MiB of MessagePack and takes 39–46 ms. | Payload grows with sheet width, not visible width. |
| F4 | Loading a 1,000,020-cell sheet raises `specio-core` RSS from 4.6 MiB to 609 MiB. This includes allocator-retained transient memory from calamine's dense ranges. Loaded sheets are never evicted. | Pre-existing; constrains how much per-cell metadata can be added. |
| F5 | ADR-006 §4 says frozen headers live in "non-scrolling fixed windows". Both views actually render headers into the single body buffer. | Documentation drift; ADR-009 corrects it. |
| F6 | Hidden and very-hidden worksheets are listed and selectable like visible ones. | Related source-fidelity gap (§15, Q6). *Fixed in D3:* dimmed and marked `(hidden)`, still selectable. |
| F7 | The preliminary review's observations hold. One addition: `ui/layout.lua` is the *workspace window* layout, unrelated to grid geometry. | Naming: the new grid modules live under `ui/grid/`. |

## 3. Baseline Measurements

Host: macOS (Darwin 27.2.0) on arm64 (Apple M4, 10 cores, 16 GiB), Neovim 0.12.7, release
`specio-core`. Headless editor sizes are 80×24 and 240×60. Ranges are over three runs, except where
more samples are stated. Wall-clock open time is noisy on this host (764–2105 ms across 12
samples), so **budgets are judged on the median of at least 5 runs**.

### 3.1 Workbook (`scripts/bench_xlsx.sh`, new in this change)

Small workbook: `examples/financial_report.xlsx`. Large workbook: generated by
`scripts/generate_large_xlsx.py` (6.5 MiB compressed). It carries Excel-like presentation
metadata (shared strings, a `cellXfs` table referenced by most cells, explicit column widths, a
frozen header pane, 5,001 custom-height rows, and 12,000 merges), so later deliveries are measured
on identical input.

| Measurement | 80×24 | 240×60 |
|---|---|---|
| Small workbook warm open + first page | 1.6–2.2 ms | 1.6–2.4 ms |
| Small workbook cached move + render | 0.15–0.17 ms | 0.17–0.19 ms |
| Large: open + load "Data" (50,001 × 20 = 1,000,020 cells, 300,000 formulas) | median 964 ms; 764–2105 ms over 12 samples at both sizes | (same) |
| "Data" one 100-row page (20 cols) | 7.9–9.1 ms, 174.1 KiB | 4.3–5.7 ms, 174.1 KiB |
| "Data" cached move + render | 0.09–0.10 ms | 0.20–0.26 ms |
| "Merged" (4,000 × 12, 12,000 merges) select + first page | 39.6–42.0 ms | 33–48 ms |
| "Merged" one page | 5.1–5.3 ms, 219.0 KiB | 4.4–7.9 ms, 219.0 KiB |
| "Merged" cached move + render | 0.18–0.19 ms | 0.81–1.00 ms |
| "Wide" (2,000 × 200) select + first page | 334–336 ms | 270–339 ms |
| "Wide" one page (200 cols) | 42–45 ms, 1515.3 KiB | 39–46 ms, 1515.3 KiB |
| "Wide" cached move + render (5 runs) | 0.17–0.24 ms | 1.55–2.09 ms |
| "Wide" horizontal page scroll | 0.20–0.23 ms | 1.78–1.89 ms |
| `specio-core` RSS after all three sheets (7 runs) | 638–646 MiB | 638–646 MiB |

### 3.2 Table view (`scripts/bench_csv.sh`, existing)

| Measurement | Result |
|---|---|
| Small CSV warm open + first viewport | 1.6–2.0 ms |
| Cached navigation (move + render) | 0.14–0.16 ms |
| 1M-row CSV open and index | 56.5–61.1 ms |
| 1M-row CSV jump to last row | 2.8–3.2 ms |
| 1M-row CSV cached navigation | 0.25–0.32 ms |
| 1M-row CSV two-clause filter / sort | 123–129 ms / 77.5–78.7 ms |
| `specio-core` RSS | 40.8–40.9 MiB |

## 4. XLSX Presentation Metadata

### 4.1 What calamine 0.39 provides

Verified by reading `calamine-0.39.0/src/xlsx/{mod.rs,style_parser.rs,cells_reader.rs}` and by a
probe against the generated workbook.

| Property | calamine 0.39 | Notes |
|---|---|---|
| Fonts: bold, italic, underline kind, strikethrough, color, name, size | Yes (`Style.font`) | Per `cellXfs` entry |
| Fills: pattern, foreground and background color | Yes (`Style.fill`) | Gradient fills are not parsed |
| Borders: left, right, top, bottom, diagonal; 13 styles; color | Yes (`Style.borders`) | |
| Alignment: horizontal, vertical, wrap, indent, shrink, rotation | Yes (`Style.alignment`) | |
| Number format code and id | Yes (`Style.number_format`) | Built-in codes per ECMA-376 |
| Theme colors, `indexed`, RGB, `tint` (HSL luminance) | Yes | Theme part path hard-coded to `xl/theme/theme1.xml`; custom `<indexedColors>` ignored |
| Style registry | Yes: `worksheet_cells_reader(name)?.styles()` returns the `cellXfs` palette | Costs 0.04 ms; the reader stops at `<sheetData>` |
| Per-cell style id | Yes: `next_style_id` or `next_cell_with_style_id` | Requires a full sheet pass |
| `cellStyleXfs` inheritance and `apply*` flags | No | `cellXfs` ids are used directly, which matches how Excel renders |
| "Automatic" color (`auto="1"`, indexed 64/65) | Lost: resolved to RGB | Matters for dark colorschemes (§7.8) |
| `<cols>`: widths, hidden, column styles | No | |
| `<row>`: `ht`, `customHeight`, `hidden`, `s` / `customFormat` | No | |
| `<sheetFormatPr>`: default width and height | No | |
| `<sheetViews>`: `showGridLines`, `topLeftCell`, `<pane>` | No | |
| Merged ranges | Yes, through a separate full pass | |
| Sheet visibility (`state="hidden"`) | Yes (`sheets_metadata`) | Unused by Specio today |
| Conditional formatting, rich-text runs, data bars | No | Out of scope (§4.6) |

Probe-verified resolution on the generated workbook:

- A1 resolves to bold, white `#FFFFFF` font, solid `#243447` fill, thin bottom border, centered.
- C2 resolves to `#,##0.00`, and D2 to built-in 14 (`mm-dd-yy`).
- E10 resolves to wrap with top vertical alignment.
- A `theme="1"` font color resolves to `#000000`.

### 4.2 What Specio parses itself

A **worksheet presentation pass** in a new `adapters/xlsx_layout.rs` streams the worksheet part
once with `quick-xml` over a `zip` entry. It collects:

- **Prelude** (before `<sheetData>`): `sheetView@showGridLines`, `sheetView@topLeftCell`,
  `sheetView@rightToLeft` (a diagnostic only), `<pane>` (`xSplit`, `ySplit`, `topLeftCell`,
  `activePane`, `state`), `<sheetFormatPr>` (`defaultColWidth`, `baseColWidth`, `defaultRowHeight`)
  and `<cols>` (`min`, `max`, `width`, `customWidth`, `hidden`, `style`, `outlineLevel`).
- **Rows**: `r`, `ht`, `customHeight`, `hidden`, `s` and `customFormat`, kept as sparse runs.
- **Cells**: `r` and `s` only. The pass skips cell bodies; values stay with calamine.
- **Tail** (after `</sheetData>`): `<mergeCell ref>` and the presence of conditional formatting.

The worksheet part path is resolved through `xl/_rels/workbook.xml.rels`, matching calamine's
relationship handling, never `sheet{N}.xml` by position. The theme part is located the same way.
If its target is not `theme/theme1.xml`, which calamine assumes, a diagnostic is emitted.

`zip` and `quick-xml` become direct dependencies at the exact versions calamine already locks
(`zip 9.9.0` with `deflate`, `quick-xml 0.42.0`). No new crate enters `Cargo.lock`. A test asserts
that no duplicate version is introduced.

### 4.3 Extraction plan per sheet load

```text
validate_xlsx_bytes (existing guard)
    │
    ├─ calamine Xlsx::new                         rels, shared strings, styles (palette), workbook
    ├─ calamine worksheet_cells_reader → styles() style palette (cellXfs), O(1)
    ├─ calamine next_cell_with_formula            values + formulas, ONE pass (replaces two)
    └─ Specio presentation pass                   style ids, row runs, prelude, merges, CF flag
                                                  (replaces merge_cells_by_sheet_name)
```

Before the switch to `next_cell_with_formula`, a parity test runs both readers over the fixture
corpus and requires identical values and formulas, including shared formulas, array formulas and
error cells.

### 4.4 Measured cost (probe on the generated workbook)

| Pass over "Data" (40.6 MB XML, 1,000,020 cells) | Time |
|---|---|
| calamine `worksheet_range` (today) | 265–281 ms |
| calamine `worksheet_formula` (today) | 272–282 ms |
| calamine `merge_cells_by_sheet_name` (today, 0 merges) | 204–206 ms |
| calamine `worksheet_style` | 239–244 ms |
| calamine `next_cell_with_formula` (values + formulas, one pass) | 300–303 ms |
| Specio prelude only (56 KB decompressed) | 0.15 ms |
| Specio pass: prelude + rows + cell style ids + merges | 254 ms |

**Today**: 3 passes, ≈750 ms. **Naive addition** (`worksheet_style` plus a row scan): ≈1,200 ms
of passes, adding ≈445 ms (about +45%) to the ≈964 ms median open. **Proposed**: 2 passes,
≈555 ms, with full metadata, which would cut open time by ≈195 ms. On the "Merged" sheet the
Specio pass takes 9.9 ms against 9.1 ms for calamine's merge-only pass. These are probe numbers;
Delivery A re-measures in `specio-core` itself.

### 4.5 Style registry

- The workbook-level `cellXfs` palette is converted once per source revision into
  `PresentationStyle` values. These keep only terminal-relevant fields: foreground, fill color,
  bold, italic, underline kind, strike, horizontal and vertical alignment, wrap, indent, shrink,
  rotation flag, four borders (style and color), and number format (id and code).
- Entries are **deduplicated by visual content**. Each `cellXfs` index maps to a `style_id` that
  is stable for the session's source revision. Id 0 is the default style.
- Explicit cell styles, for populated and blank cells alike, are stored as sorted per-row runs
  `(row, col_start, col_end, style_id)` collected by the presentation pass (A3 chose this over an
  inline `style_id` in `WorksheetCell`, so the value reader and the presentation pass stay
  independent). Column styles (`<col style>`) and row styles (`<row s customFormat="1">`) are
  layered as defaults: cell, then row, then column, then default. When a row or column style
  exists, explicit default-style cells are recorded too, so they still override it.
- Caps: at most 65,536 palette entries (Excel's limit is 64,000) and 3,000,000 style runs per
  sheet. Beyond a cap, styles degrade to the default style with a diagnostic, never an error that
  hides data.

### 4.6 Unsupported or approximated (reported, never silently claimed)

| Feature | Behavior |
|---|---|
| Exact font family and size | Ignored for rendering; shown in the Inspector |
| Pixel-exact widths and heights | Documented conversions (§7.1); the Inspector shows source units |
| Rotated or stacked text | Rendered horizontally; the Inspector shows the rotation |
| Gradient and pattern fills | Solid fills exact. Patterns use the pattern foreground color, and the Inspector names the pattern. *As built:* gradients are neither drawn nor reported, because calamine reads a gradient fill as no fill |
| Diagonal borders | Not rendered; the Inspector shows them |
| Conditional formatting, data bars, icon sets | Not rendered; the sheet status notes "conditional formatting present" |
| Rich-text runs inside one cell | Rendered with the cell-level style only |
| Right-to-left sheets | Rendered left-to-right with a diagnostic |
| Split (non-frozen) panes | Single pane with a diagnostic (§7.6) |
| Shrink-to-fit | Clipped with the truncation indicator |
| Unsupported number format codes | Raw value displayed; the Inspector shows the code |

## 5. Data Model and Protocol Changes

All changes are additive to protocol v1. Existing fields keep their meaning, and new fields are
omitted when they hold their default (`skip_serializing_if`).

### 5.1 Capability

`core.handshake` adds `"workbook.presentation"` to `operations` and
`"presentation_version": 1` to `capabilities`. The frontend uses source presentation only when
both are present. Otherwise it renders with the `semantic` presentation, which is today's look,
and `:checkhealth specio` warns that the core is too old.

### 5.2 New method: `workbook.sheet_layout`

Params: `{ session_id, sheet_index? }`. Result (sizes are in source units):

```text
{ session_id, source_revision, view_revision, sheet_index,
  show_grid_lines: bool,                       // sheetView default: true
  default_col_width: f64,                      // Excel character units
  default_row_height: f64,                     // points
  columns: [{ min, max, width?, custom_width, hidden, style_id? }],   // ≤ 16,384 ranges
  hidden_rows: [[start, end], ...],            // inclusive runs, capped (§11)
  pane: { kind: "none" | "frozen" | "split_unsupported",
          frozen_rows, frozen_cols,            // counts
          origin_row, origin_col,              // sheetView@topLeftCell (abs)
          scroll_row, scroll_col },            // pane@topLeftCell (abs, initial scroll)
  conditional_formatting: bool,
  diagnostics: [...] }
```

### 5.3 Extended `workbook.viewport`

- New optional params `abs_row_offset` and `abs_col_offset` request absolute windows. The legacy
  relative offsets keep working.
- `WorkbookViewportRow` gains `height_pt?`, `custom_height?`, `hidden?`, `style_id?`, and
  `wrap_hints?`. The hints list `[{ abs_col, width_estimate, breaks }]` covers wrap-enabled
  non-empty cells anywhere in the row, at most 64 per row. They let Lua compute a stable automatic
  row height without loading every column (§7.4).
- `WorkbookViewportCell` gains:
  - `style_id?`;
  - `formatted?`, the value rendered with its number format when supported, and
    `formatted_color?` for a `[Color]` section. Both need the `locale` param (B3);
  - `text?`, multiline sanitized text, present only for wrap-enabled text cells in requests
    with a `locale` (B4).
- `WorkbookViewportData` gains:
  - `styles: { [style_id]: PresentationStyleDto }`, holding only the styles referenced in this
    response. This keeps it stateless and bounded per page;
  - `merges: [{ r1, c1, r2, c2 }]` for every merge intersecting the window, including those whose
    anchor lies outside it.
- Colors are always normalized `"#RRGGBB"` strings validated in Rust.

### 5.4 Model changes (Rust)

- `WorksheetCell` is unchanged.
- `WorksheetData` gains:
  - `layout: SheetLayout` (prelude data, column ranges, row attributes, pane);
  - `style_runs` (§4.5);
  - `merge_index`, merges bucketed by 64-row blocks (merges taller than 16 blocks sit in a short
    list), which makes `merge_info_at` O(merges in the block);
  - `styles`, the shared registry.
- `WorkbookDocument` gains the `PresentationStyle` registry and per-sheet tab visibility;
  `SheetSummary` reports `visibility` when a sheet is hidden.

As built in A3, `workbook.sheet_layout` nests the source facts under `layout` (column ranges are
0-based `start_col`/`end_col`) and adds `extent_rows`/`extent_cols`, `hidden_rows`,
`default_font_name`/`size`, `default_fg`, `style_count` and `merge_count`. Absolute viewports
echo `abs_row_offset`/`abs_col_offset` and the extent. Rows report `height_pt`, `custom_height`
and `hidden`; the cell `style_id` already folds in row and column styles. `formatted` (B3),
`text` and `wrap_hints` (B4) are added by their slices. If the one-pass reader rejects a sheet,
the previous two-pass reader loads it with an `info` diagnostic. An entity-expansion workbook is
rejected by calamine before any expansion (`entities.xlsx` fixture).

### 5.5 Unchanged semantics

`workbook.inspect_cell`, `search`, `export` and `project_dataset` keep operating on raw values and
absolute coordinates. `formatted` is display-only and never reaches copy, export, search or
Dataset Mode.

## 6. Lua Grid Architecture

```text
lua/specio/ui/grid/
├── axis.lua       pure 1-D geometry: sizes, hidden, frozen band, offset, extent → segments
├── layout.lua     two axes + merges → GridLayout (cell rects, regions, physical line map)
├── pages.lua      2-D page cache: (row page, column window) keys, pinned pages, LRU, revisions
├── compose.lua    GridLayout + cells + styles + overlays → lines and extmarks
├── borders.lua    pure boundary-column and underline resolution
└── styles.lua     PresentationStyle → highlight groups (namespace, contrast, cterm, caps)
lua/specio/utils/text.lua   + wrap_display(), clip_display() (display-width aware)
```

This is six modules instead of the eight sketched in the request. "Viewport" behavior (cursor,
scrolling, ensure-visible) lives in `axis.lua` because it is the same algorithm for rows and
columns. "Coordinates" live in `layout.lua` because the logical-to-physical map is a by-product of
layout.

### 6.1 Responsibilities

| Concern | Owner |
|---|---|
| Sizes per index, hidden, frozen band, scroll offset, cursor visibility, overscan range | `axis.lua` (pure, Neovim-free tests) |
| Cell rectangles, merge spans, region boundaries, logical ↔ physical map (row, col, line, byte, display column) | `layout.lua` |
| Page and window math, which pages and column windows to fetch, pruning off-screen windows, pinning frozen pages, rejecting responses from before a cache clear | `pages.lua` (no I/O: the provider passes a `fetch` function and keeps its own revision checks) |
| Text placement, alignment, overflow, wrap, clip, boundary columns, overlays | `compose.lua` |
| Excel coordinates, sheet tabs, formula bar, source unit conversion, presentation mode policy | `views/workbook.lua` (provider) |
| Column order and visibility, filters and sorts, schema headers, semantic colors | `views/table.lua` (provider) |

A provider hands `compose` a `CellSource`: `get(abs_row, abs_col) -> { text, kind, style,
has_formula, is_loaded }` plus layout inputs. The renderer never computes layout. Providers never
emit extmarks for cells.

### 6.2 Coordinate model

The Workbook provider moves from used-range-relative coordinates to **absolute worksheet
coordinates** everywhere (`abs_row`, `abs_col`). The navigable extent is set by the
`source`-mode origin policy (§15, Q1). Hidden indices stay in the coordinate system with size 0,
so headers read A, C, D when B is hidden.

## 7. Rendering Design

### 7.1 Units

| Source | Terminal | Rule |
|---|---|---|
| Column `width` (Excel characters) | columns of content | `max(1, round(width))` (not subtracting Excel's 0.71 padding, so monospace columns do not clip proportional-font text or script-written integer widths). `width = 0` or `hidden` → 0. Capped at the body width |
| No `<col>` entry | default | `defaultColWidth` if present, else `baseColWidth` (default 8), giving 8 columns |
| Row `ht` (points) | lines | `clamp(round(ht / defaultRowHeight), 1, max_row_lines)`; `ht = 0` or `hidden` → 0 |
| No `ht`, row has wrap-enabled cells | lines | computed from wrap hints (§7.4), capped by `max_row_lines` |
| No `ht`, no wrap | 1 line | |

Every column boundary adds exactly one terminal column (§7.2). In `source` mode, the existing
`table.min_column_width` and `max_column_width` clamps do not apply to source widths. A source
column of width 2 renders 2 columns wide; text never widens it.

### 7.2 Boundary columns, gridlines and borders

Each boundary column shows exactly one of these, chosen from the highest-priority entry that applies:

1. **Viewer chrome**: the frozen-pane separator, and the active-cell brackets when enabled.
2. **Explicit source vertical border**, resolving a shared edge as below.
3. **Overflowing text** from a neighboring cell (§7.3).
4. **Fill continuation**: when both adjacent cells share the same fill, the boundary takes that
   background.
5. **Gridline**, when `showGridLines` is on: `│` in `SpecioGridLine`, a low-contrast link to
   `WinSeparator` or `NonText`.
6. A space.

Shared-edge resolution: the edge between A and B uses `A.right` if set, else `B.left`. When both
are set and differ, the heavier style wins (double > thick > medium > dashed/dotted > thin > hair).
This is a deterministic simplification of Excel's precedence; the Inspector reports both sides.

| Border style | Vertical glyph (`ui.icons = true`) | ASCII | Horizontal (underline attribute) |
|---|---|---|---|
| thin, hair | `│` | `\|` | `underline` |
| medium, thick | `┃` | `\|` | `underline` (thickness not representable) |
| double | `║` | `\|` | `underdouble` |
| dashed, mediumDashed, dashDot* | `┆` | `:` | `underdashed` |
| dotted | `┊` | `:` | `underdotted` |

**Horizontal borders do not add lines.** A bottom border (or the top border of the next row) is an
underline, colored through `sp`, on the last physical line of the cell's span. A top border on the
first visible row underlines the column-header line segment. Terminals without extended underline
support fall back to plain underline.

Known conflicts:

- A font underline and a bottom border share the same attribute. The border wins; the Inspector
  shows both.
- With `ambiwidth=double`, box-drawing glyphs switch to ASCII so the grid stays aligned.

Horizontal gridlines are not drawn in `source` mode. Excel's hairlines take no space, and drawing
them would double row height. This is the documented density approximation for ordinary gridlines
required by the request. Explicit borders are always kept.

### 7.3 Text, alignment and overflow

Text is the `formatted` value if present, else the existing display value.

- **Horizontal alignment**:
  - `general`: text left, numbers right, booleans and errors centered, matching Excel;
  - `left`, `right` and `center`: as named; `indent` adds 1 column per level;
  - `fill`: repeats the text across the cell;
  - `justify` and `distributed`: treated as left (and wrapped when wrap is on);
  - `centerContinuous`: centers across the run of following blank cells with the same alignment.
- **Vertical alignment** within multi-line rows: `top`, `center` or `bottom` (Excel's default is
  bottom).
- **Overflow eligibility.** Only non-wrapped, non-shrink text cells overflow. A destination cell
  must be **known blank**: present in a loaded page, `kind == "blank"`, no formula, and not part of
  a merge. Overflow stops at:
  - any non-blank cell, including an explicit empty string or a formula returning `""`;
  - an unloaded or unknown cell;
  - a merged region;
  - a frozen-pane boundary once scrolled (while unscrolled and contiguous, text crosses the seam as in Excel);
  - the viewport edge.

  Hidden columns are crossed only when every hidden cell between the two shown columns is
  known blank.
- **Overflow direction** follows alignment: left-aligned text extends right, right-aligned text
  extends left, and centered text extends both ways, half the excess on each side.
  - Right-aligned text that still does not fit keeps its end and shows `…` at its start.
  - *Approximation:* when one side of centered text is blocked, Specio shifts the text
    towards the free side to show as much of it as fits, where Excel clips it on the blocked
    side. The text is never moved off its own cell.
- **The grid continues past the used range** to the window edge, as in a spreadsheet. Those
  rows and columns are known blank, so text can overflow into them; the cursor stays inside
  the used range. *Limit:* a whole-column style (`<col style>`) is not drawn on padding
  columns.
- **Numbers and dates never overflow**, as in Excel. When they do not fit, see §15, Q2.
- **Text that does not fit and cannot overflow** is clipped, and the last column shows `…` in
  `SpecioCellTruncated`.
- **Ownership is logical.**
  - The active cell, selection and formula bar always refer to the cell under the cursor (B1),
    even when A1's text is painted there.
  - Search highlights cover the whole painted extent of the matching cell, overflow included,
    because that is where the matching text is visible.
  - Copy, export and inspect use stored values.

### 7.4 Wrapping and variable row heights

- Wrapping happens only when the source style sets `wrap_text`. It is word-aware and uses display
  width (`strdisplaywidth`), so CJK and combining characters are measured correctly. Explicit
  newlines in `text` are honored. Unbroken strings are hard-split.
- **Row height** comes from §7.1:
  - an explicit `ht` wins, and content that does not fit is clipped with a gutter indicator;
  - otherwise the height is the maximum wrap estimate from `wrap_hints` across the whole row,
    capped by `max_row_lines`. Rust computes `width_estimate` with an East Asian wide-character
    table, so heights do not depend on which columns are loaded or scrolled into view.
- **Scrolling stays logical.** `j` and `k` move between logical rows, and `row_offset` is a
  logical row. Ensure-visible and page moves accumulate the heights of at most one screen of
  rows. Hidden rows are skipped as runs, never one at a time. Rows whose page is not loaded count
  as their source height, or 1 line.
- The physical line map `{ abs_row, first_line, height }` plus per-line column spans
  `{ abs_col, byte_start, byte_end, display_col }` drive cursor placement on the first line of the
  active row, overlays, and future mouse support.

*As built (B4):*

- **No `wrap_hints`.** Excel writes `ht` for every row whose height differs from the sheet
  default, auto-fitted wrapped rows included, so a row's source height usually comes with its
  page. Only rows without `ht` size themselves from their wrapped cells, and those cells are in
  the loaded column windows: that is the whole row unless the sheet is wider than 500 columns.
  *Since D2* source view loads only the 64-column windows on screen, so in a file without row
  heights a row can grow when sideways scrolling brings a far-off wrapped cell into view. Files
  saved by Excel or LibreOffice store the heights, so they are not affected.
  The core sends multiline `text` only for wrap-enabled text cells in source requests.
- **Vertical placement.** Cells that do not wrap sit on the line their vertical alignment picks,
  bottom by default as in Excel. Overflowing text spills along that line only.
- **Cuts.** A wrapped cell whose lines do not fit its row (an explicit height, the
  `max_row_lines` cap, or the window bottom) shows `…` on its last visible line.
- `compose.row` returns `line_rects` and `line_spans` per physical line, and the view keeps
  heights per row (`_row_lines`), dropped when data, widths or styles change.
  `axis.follow_variable` measures at most one screen of rows.
- `compact` keeps one line per row and never wraps; text in a wrap-enabled cell may overflow
  there instead.

### 7.5 Merged cells

The anchor's text is laid out in the full merged rectangle: the summed widths plus inner
boundaries, and the summed heights, using its horizontal and vertical alignment and wrap. It is
then clipped to the visible part, so partially scrolled merges show the correct portion. Inside a
merge:

- inner boundaries and underlines are suppressed;
- the region's fill and outer borders apply;
- covered cells render no glyphs;
- the `←`, `↑` and `↖` continuation glyphs remain only in `semantic` mode.

Navigation stays per logical cell, as today. When the cursor is anywhere in a merge, the whole
region gets `SpecioCellActive`, and the formula bar names the real cell plus its anchor and range.

*As built (C2):*

- Per render, each visible region is laid out once: the anchor's text (formatted, wrapped when
  its style wraps) is placed over the region's full width and height. Every visible cell of
  the region shows its own slice of that layout, so a region scrolled half off screen, or cut
  by the frozen edge, shows the right part. The frozen separator replaces the boundary cell it
  sits on.
- Offsets are exact for the first 1,024 columns and 256 rows of a region; past that, columns
  count at the default width and rows as one line. Only text that long notices.
- The anchor's style (fill, font) covers the region. Each edge cell keeps its own borders, and
  the boundary beside a filled region hides its gridline, as Excel does.
- Merged cells never size rows, as in Excel, and never overflow.
- When the anchor's page is not loaded, its text comes from the preview every covered cell
  carries, unformatted, and the covered cell's own style is used.
- Copying or inspecting a covered cell still gives its merged cell's value, as before.
- Cost, on the benchmark's Merged sheet (about 144 regions on a 240x60 screen): medians of 5
  alternating runs against the commit before C2 went from 0.391 to 0.495 ms per move at
  80x24, and from 1.877 to 2.551 ms at 240x60. Other sheets stayed within run-to-run noise.
  Checking for merges inline then brought a 240x60 render to 1.73-1.77 ms, against
  1.33-1.64 ms before C2 (two short probe runs each, not the full benchmark).

### 7.6 Frozen panes

- **Source.** `<pane state="frozen" | "frozenSplit">` is a freeze. The frozen band consists of:
  - `ySplit` rows starting at `sheetView@topLeftCell`;
  - `xSplit` columns starting at the same cell.

  `pane@topLeftCell` is the initial scroll position of the bottom-right region. `state="split"`,
  or a missing state with splits in twips, is **not** treated as a freeze: Specio renders a single
  pane with a diagnostic.
- **Composition.** Every render emits:
  1. the frozen rows, with frozen columns plus scrolled columns;
  2. the scrolled rows, with frozen columns plus scrolled columns.

  The frozen corner, frozen rows, frozen columns and body come from one `GridLayout` into the
  same buffer. No logical row or column is emitted twice. A `SpecioFrozenSeparator` boundary
  column and an underline mark the pane edges.
- **Loading.** The pages holding frozen rows and the column windows holding frozen columns are
  pinned in `pages.lua`, never evicted, and requested alongside the scroll window. This supports
  non-contiguous loading.
- **Narrow windows.** Degradation is deterministic:
  - Frozen columns may use at most `W − max(12, ⌈0.4·W⌉)` body columns, and frozen rows at most
    `H − max(3, ⌈0.4·H⌉)` body lines.
  - Beyond that the band is clipped and the status line shows `frozen pane reduced (window too
    narrow)`.
  - If not even that fits, the freeze is suspended visually with the same notice.

  The source metadata is never changed, and widening the window restores the freeze.
- **Rows or columns before the frozen origin** (when the author scrolled before freezing) are
  unreachable in Excel. Specio keeps data reachable: jumping there suspends the freeze as a
  viewer override, with a notice, and `:Specio reset-view` restores it.

*As built (C1):*

- The sheet opens with the cursor on `pane@topLeftCell`, the first cell of the scrolling pane
  (D5 on a sheet frozen at D5).
- The frozen band is drawn first and the scrolling rows follow from `row_offset`, which never
  goes above the band's end. The edge between them is an underline (`SpecioFrozenEdge`, the
  `WinSeparator` color), so no line is spent on it. The column edge is `┃` (`|` in ASCII) in
  `SpecioFrozenSeparator`, in the header too. A thick source border uses the same glyph; the
  color and the header tell them apart.
- On a small window, frozen rows or columns past the limits above join the scrolling part
  instead of being cut off, so every cell stays reachable and none is drawn twice. When the body
  was unscrolled at the previous band edge, its offset pulls back to the reduced edge so dropped
  rows or columns appear immediately instead of vanishing off-screen; whenever visible columns
  lie scrolled off to the left, the header shows `◀` (`<` in ASCII). The status
  line says `frozen pane reduced (window too small)`. The source freeze is unchanged, and a
  larger window restores the full band.
- Moving into the band never scrolls the body; moving out of it scrolls the body back to the
  cursor, as Excel does.
- `compact` view keeps source freezes; only `semantic` view ignores them.
- The status line says `split panes shown as one` for a split that is not a freeze, and
  `freeze suspended` after a jump before the frozen origin.
- Measured against B6 (medians of 5 alternating runs): sheets without a freeze are unchanged
  (Small 0.325 → 0.323 ms per move, Merged 0.450 → 0.451 ms at 80x24). The benchmark's Data
  and Wide sheets freeze their header row, which source view now draws on every screen: Data
  0.102 → 0.159 ms and Wide 0.265 → 0.304 ms per move at 80x24, from one more styled row and
  its marks.

### 7.7 Hidden rows and columns

They are hidden by default and keep their coordinates, so headers skip letters and the gutter
skips numbers. Navigation skips them. A viewer override, `reveal_hidden`, shows them with
`SpecioHidden` header and gutter markers.

- Selection, copy and export cover the absolute rectangle, hidden cells included. The status line
  says so (`Sel A1:D20 · 3 hidden rows`).
- Search reports matches in hidden cells. Jumping to one enables `reveal_hidden` for that axis,
  with a notice.

*As built (C3):*

- Rows hidden in the source come from the `hidden_rows` runs of `workbook.sheet_layout`, plus
  each loaded row's own flag (for runs past the list's cap). Navigation, scrolling, rendering
  and loading skip a hidden run whole, so a sheet with 100,000 hidden rows costs one binary
  search per step, not 100,000.
- `compact` view hides them too; `semantic` view never did and still does not.
- Revealing applies to rows and columns together, not per axis: one override, `zh` (C4), and
  per sheet. Revealed rows and column letters are marked `SpecioHidden`, and the status line
  says `hidden cells shown`.
- A selection's status names the hidden rows and columns it includes; copy and export take the
  whole rectangle.

### 7.8 Styles and highlight composition

Layers, from lowest to highest extmark priority:

| Priority | Layer | Notes |
|---|---|---|
| 90 | Active row (`SpecioRowActive`) | Kept |
| 100 | Source cell style (`SpecioSrc_<n>`) | Generated from `PresentationStyle` |
| 105 | Semantic type color | Only in `semantic` mode, or for Table view |
| 108 | Boundary glyphs (`SpecioGridLine`, `SpecioGridBorder`, `SpecioFrozenSeparator`) | |
| 115 | Truncation indicator (`SpecioCellTruncated`) | |
| 130 | Search matches | Kept |
| 140 | Selection | Kept |
| 150 | Active cell (`SpecioCellActive`) | Kept |

Neovim combines decoration attributes, so a higher layer replaces only the attributes it sets.
Verified headlessly: a `Visual` selection over a source style keeps the source foreground, bold
and `underdouble`, and replaces the background. Overlays therefore stay visible over source fills.

The active cell is also distinguishable without color:

- the terminal cursor sits on it;
- its row number and column letter use `SpecioRowHeaderActive` and `SpecioColumnHeaderActive`,
  which are bold;
- with `ui.icons`, optional `▏`/`▕` brackets occupy its boundary columns.

Source colors:

- **Highlight namespace.** Generated groups live in a Specio-owned highlight namespace bound to
  the workspace window (`nvim_win_set_hl_ns`), so nothing is defined in the global namespace. The
  groups are keyed by visual attributes, capped at 1,024 per session, and cleared on close.
  Beyond the cap, the nearest existing group is reused, with a diagnostic.
- **Fallback.** If the window-namespace approach fails the validation gate (ADR-009), groups are
  defined globally with a session prefix and cleared on close.
- **Automatic colors.** A font color equal to the workbook default font color (`fonts[0]`) is
  treated as automatic and renders with `Normal`. Text on an explicit fill with automatic color
  picks black or white by fill luminance. calamine resolves "automatic" to RGB, so this is a
  documented heuristic.
- **Readability.** See §15, Q3. The lift applies to a font color on the terminal's own
  background (4.5:1, WCAG AA body text). A font color on a source fill is shown exactly, since
  the author chose that pair; border and underline colors lift to 3:1 (WCAG AA non-text UI).
- **`notermguicolors`.** RGB maps to the nearest xterm-256 color (cube and gray ramp only; the
  16 system colors are terminal-defined).
- **Patterned fills** (`gray125`, `darkGrid` and so on) render as a solid fill in the pattern's
  foreground color, the color that dominates them on screen.
- **Lifecycle.** Groups (`SpecioSrc_<n>`, `lua/specio/ui/grid/style.lua`) are shared by every
  workbook view, recomputed after `ColorScheme`, and cleared when the last workbook view closes.

### 7.9 Formula bar and Inspector

Formula bar (viewer chrome, one line):

```text
 D26 │ 2026-06-21
 D27 │ fx =SUM(D5:D26)  cached 2847.5  (shown as 2,847.50)
 B3  │ in merge A3:C4 → anchor A3: "Quarterly projection"
 E2  │ fx =A2/B2  no cached value
 F9  │ #DIV/0!  (error)
```

The formula bar never implies recalculation. A missing cached value is stated explicitly.

The Inspector gains an optional **Presentation** section that reports only source facts, effective
defaults (labelled `default`), and viewer overrides (labelled `viewer`):

- style id;
- horizontal and vertical alignment;
- wrap, indent and rotation;
- font attributes and color;
- fill;
- borders on each side;
- number format code;
- column width and row height in source units and in terminal units;
- hidden state.

## 8. Presentation Modes, Configuration and Commands

### 8.1 Modes

| Mode | Widths | Heights and wrap | Source styles and borders | Gridlines | Overflow | Type colors |
|---|---|---|---|---|---|---|
| `source` (default) | source | source | yes | source flag | yes | no |
| `compact` | content-fit within `[min_column_width, max_column_width]`, bounded sample | 1 line, no wrap | yes | off | yes | no |
| `semantic` | content-fit (today) | 1 line | no | off | no | yes (today's look) |

`semantic` reproduces the current Workbook view as an escape hatch and is the fallback for an
older core.

### 8.2 Configuration (small and backward compatible)

```lua
workbook = {
  initial_view = "spreadsheet",   -- existing
  show_formula_bar = true,        -- existing
  presentation = "source",        -- "source" | "compact" | "semantic"
  locale = nil,                   -- month and day names, e.g. "pt_BR"; nil follows v:lc_time
  max_row_lines = 8,              -- cap for tall and wrapped rows
  reveal_hidden = false,          -- start with hidden rows and columns revealed
},
```

The eight per-property `source_*` booleans from the request are folded into the three modes.
Fewer options cover the stated needs; per-property toggles can be added later if users ask.

### 8.3 Commands (viewer overrides only, all reversible)

```vim
:Specio freeze [B4]          " freeze rows above 4 and columns left of B (default: cursor)
:Specio unfreeze
:Specio autofit [all]        " active column, or all visible columns; bounded sample
:Specio wrap [toggle]
:Specio gridlines [toggle]
:Specio hidden [toggle]      " reveal or re-hide hidden rows and columns
:Specio presentation {source|compact|semantic}
:Specio reset-view           " drop all viewer overrides, restore the source presentation
```

These fit the existing flat subcommand dispatcher in `commands.lua` and its completion.
Subcommands take precedence over the `:Specio <existing-path>` fallback, as they do today.

Proposed keymaps, configurable under `keymaps` and confirmed free in Workbook view:

- `=`: autofit the active column;
- `g=`: autofit visible columns;
- `zf` / `zF`: freeze at the cursor / unfreeze;
- `zh`: toggle hidden rows and columns;
- `zw`: toggle wrap.

The existing `>` and `<` keep resizing.

Autofit samples loaded pages only (at most 2,000 rows) and runs synchronously on cached data. It
never triggers a full scan.

*As built (C4):*

- `:Specio wrap`, `gridlines` and `hidden` take `on`, `off` or `toggle` (the default).
  `:Specio presentation` without an argument reports the current mode.
- `freeze` freezes from the top-left cell on screen (the band's start when already frozen),
  so `freeze B4` with the sheet scrolled to row 10 freezes nothing above row 10, as in Excel.
  Freezing at the top-left cell itself unfreezes.
- `wrap on` in compact view wraps there too; `wrap off` in source view keeps source row
  heights and shows each wrapped cell's first line, marked as cut.
- The status line says `viewer freeze` or `unfrozen` while a freeze override is active.
- Freeze and reveal overrides are per sheet and end with a sheet switch; widths, wrap,
  gridlines and presentation last until `reset-view`, which also brings back a source freeze
  that `unfreeze` removed. The cursor stays on its cell, also across a switch to or from
  `semantic` view.
- The commands only act in the Workbook view and warn elsewhere.

## 9. Table View Integration (Delivery D)

Table view adopts `axis`, `pages` (gaining column windows, which also fixes F1 there), `compose`
and `borders`, and keeps its own column order, filtering, sorting, schema headers and semantic
colors. Options:

- `table.frozen_columns = 0`;
- `table.gridlines = "none" | "vertical"`;
- `table.wrap = false`;
- bounded autofit.

CSV, TSV and JSON carry no presentation metadata, so no source styles are invented for them.

*As built (D1):* Table view shares `axis`, `pages` (A2), `wrap` and the border glyph rules, but
keeps its own row painter instead of `compose`. Its columns are two cells apart and colored
by inferred type, and moving it onto `compose` would have changed every default line; the
render goldens prove the defaults are byte-identical. The options:

- `table.frozen_columns` keeps the first N visible columns (in display order) on screen, with
  the same narrow-window limit as workbook panes; the gap after them shows `┃ `.
- `table.gridlines = "vertical"` turns each two-space gap into `│ ` in `SpecioGridLine`.
- `table.wrap = true` wraps string cells in the columns on screen, up to 8 lines per row;
  `j`/`k` still move by row.
- `=` / `g=` fit the active or on-screen columns to their header and up to 2,000 cached rows,
  within `table.min_column_width` and 120.

## 10. Performance Plan and Budgets

Budgets are measured with `scripts/bench_xlsx.sh` and `scripts/bench_csv.sh` before and after
each delivery, on the same host and inputs as §3. They are proposals to be confirmed during
Delivery A.

| Metric | Baseline | Budget |
|---|---|---|
| Open + load "Data" (1M cells) with full presentation metadata | median 964 ms | median ≤ baseline + 10%; probe suggests ≈ −20% |
| RSS after loading "Data" | 609 MiB | ≤ +10% |
| "Data" page payload (100 × 20) | 174.1 KiB | ≤ +25% |
| "Wide" page payload | 1515 KiB (all 200 columns) | ≤ 600 KiB through 64-column windows |
| Cached move + render, "Wide" at 240×60 | 1.55–2.09 ms | ≤ 2× baseline and ≤ 8 ms |
| Cached move + render, "Data" at 240×60 | 0.20–0.26 ms | ≤ 2 ms |
| CSV benchmark (Table view) | §3.2 | within ±10% noise |

Techniques:

- column windows;
- per-page style subsets;
- merge bucket index;
- composed-row cache keyed by `(abs_row, widths_version, styles_version)`, invalidated precisely
  on width override, presentation mode change, sheet switch and refresh;
- render cost proportional to visible cells;
- autofit on cached data only.

The pre-existing memory profile (F4) is out of this roadmap's scope. Delivery D reviews a bounded
loaded-sheet cache.

### 10.1 Measured at the end of Delivery D (D2)

`eae9a14` (this design, before any rendering change) against `8eadd06` (D2), each in its own
worktree with a release build: 5 alternating runs of `scripts/bench_xlsx.sh` on the §3 workbook
and of `scripts/bench_csv.sh`, medians, run ranges in brackets.

| Metric | Baseline | D2 | Budget |
|---|---|---|---|
| Open + load "Data", 80×24 | 937.8 ms [793–1285] | 778.4 ms [733–855] | met (−17%) |
| Open + load "Data", 240×60 | 943.7 ms [774–960] | 830.8 ms [779–833] | met (−12%) |
| RSS after the large-workbook steps | 640.5 MiB | 568.5 MiB | met (−11%) |
| "Data" page (100 × 20), semantic request | 174.1 KiB | 186.7 KiB | met (+7%) |
| "Data" page (100 × 20), source request | — | 208.9 KiB | met (+20%) |
| "Wide" page, what the view requests | 1515.3 KiB (200 columns) | 483.0 KiB (one 64-column window) | met |
| Cached move + render, "Wide" 240×60 | 1.817 ms | 2.348 ms | met (1.3×, ≤ 8 ms) |
| Cached move + render, "Data" 240×60 | 0.238 ms | 0.349 ms | met (≤ 2 ms) |
| CSV, 1M rows: open / move / filter / sort | 52.0 / 0.293 / 110.9 / 69.7 ms | 55.5 / 0.274 / 118.2 / 78.1 ms | within noise* |

\* No CSV, tabular or sort code in the core changed on this branch. The CSV medians moved by
−7% to +12% with overlapping ranges (sort: 65.5–82.7 ms before, 68.2–102.1 ms after).

Unbudgeted costs of source view, all below 3 ms:

- cached move on the small "Sales" sheet: 0.167 → 0.399 ms at 80×24, 0.165 → 0.541 ms at
  240×60;
- jump to row 50,001 with its page fetch: 0.51 → 2.21 ms;
- cached move on "Merged" at 240×60: 0.862 → 2.019 ms;
- warm open of the small workbook: 2.1 → 5.2 ms, one more round trip for the sheet layout.

**Loaded-sheet cache.** specio-core kept every worksheet it loaded. Now the active sheet always
stays, at most 8 stay loaded, and the inactive ones together hold at most 2,000,000 cells (one
sheet's cap). The least recently selected go first; surplus sheets go before a new one loads.
A dropped sheet loads again when selected. Measured with `benchmarks/bench_sheet_memory.lua`
(RSS after each selection; workbook from `generate_large_xlsx.py --data-sheets 5`):

| Visits | Before | After |
|---|---|---|
| Data, Data2, Data3, Data4, Data5 (1M cells each) | 548 → 964 → 1251 → 1537 → 1823 MiB | 548 → 964 → 870 → 1251 → 1251 MiB |
| then Merged, Data, Data2 | 1825, 1825, 1825 MiB; 10–35 ms each | 609, 992, 1322 MiB; 0.68 s to reload a dropped sheet |

The bound has a cost when a workbook's large sheets together pass the budget by a little. With
Data (1M cells) and a 2M-cell Wide sheet, visiting Data, Wide, Merged, Data, Wide reloads Data
and Wide (0.9–1.35 s each). Peak RSS also went from 1,492 to 1,817 MiB: the same cells are held
at the peak, but the allocator keeps memory from the sheets it freed. Workbooks whose inactive
sheets fit the budget behave as before.

## 11. Security and Data Integrity

- The presentation pass runs only after `validate_xlsx_bytes`. Each decompressed part is wrapped
  in `Read::take(MAX_XLSX_UNCOMPRESSED_BYTES)`, independent of central-directory claims.
  `quick-xml` 0.42's reader reports `<!DOCTYPE>` as an event and expands entities only through an
  explicit resolver, which the pass does not install. A3 adds an entity-expansion
  ("billion laughs") fixture to prove it.
- Bounds:
  - ≤ 16,384 columns and ≤ 1,048,576 rows (Excel limits);
  - `<col>` ranges are clamped;
  - widths are clamped to [0, 255] characters and heights to [0, 409] pt;
  - pane splits are clamped to sheet bounds;
  - hidden-row runs are capped at 100,000 and merges at 1,000,000.

  Overflow of any cap produces a diagnostic and a safe default, not an error.
- Malformed references, out-of-range style ids, invalid merges such as overlaps or inverted
  ranges, and invalid panes are ignored with diagnostics.
- Only validated `#RRGGBB` strings and integer ids cross the protocol for styling. Highlight group
  names are generated from integers, never from file content. Font names and number format codes
  reach only the Inspector and the formula bar, sanitized.
- Multiline `text` uses the existing `sanitize_multiline` (ANSI, C0/C1 and BiDi stripping). Lua
  splits it on `\n` before calling `nvim_buf_set_lines`.
- The source file is opened read-only as today. Rendering never changes the data model: copy,
  export, search, Dataset Mode and inspection use stored values and absolute coordinates, never
  `formatted` text or screen output.

## 12. Testing Strategy

- **Fixtures.** `scripts/generate_xlsx_examples.py` gains deterministic, stdlib-only presentation
  fixtures under `tests/fixtures/xlsx/`:
  - plain;
  - gridlines off;
  - borders of each style and color;
  - fonts and fills (theme, indexed, tint);
  - custom widths and heights;
  - wrap with explicit newlines;
  - long text before blank cells, occupied cells, and `=""` cells;
  - frozen rows, frozen columns, and both;
  - a frozen origin other than A1;
  - a split pane;
  - hidden rows and columns, including inside a frozen band;
  - horizontal, vertical and rectangular merges, including merges crossing pane and viewport edges;
  - offset and sparse used ranges;
  - CJK and combining characters;
  - malformed metadata (bad style ids, inverted merges, absurd widths and heights, oversized
    `<cols>`).

  A few real Excel, LibreOffice or Google Sheets files are also wanted (§15, Q4).
- **Rust**:
  - presentation pass unit tests, covering every prelude element and the malformed cases;
  - palette deduplication;
  - automatic-color detection;
  - number-format subset;
  - merge index;
  - value and formula parity between `next_cell_with_formula` and today's readers;
  - DTO round-trips;
  - capability presence.
- **Lua, pure** (no buffers):
  - `axis`: hidden runs, frozen bands, ensure-visible with variable heights, narrow degradation;
  - overflow eligibility for every blocker listed in §7.3;
  - wrap with Unicode widths;
  - border edge resolution and glyph and underline mapping;
  - logical-to-physical mapping.
- **Rendering goldens.** Headless renders at fixed sizes are serialized as buffer text plus a
  normalized extmark list. Goldens of today's Workbook and Table views are captured **before** the
  refactor, so Delivery A can prove the `semantic` presentation unchanged.
- **Regression.**
  - The existing suites must stay green.
  - New explicit tests prove that an unformatted workbook gets no `SpecioSrc_*` groups, no borders
    and no colors, only default gridlines.
  - Copy, export and search are unchanged across modes.
- **Manual checklist** (Delivery D):
  - dark and light colorschemes;
  - `notermguicolors`;
  - wide, narrow, split and float layouts;
  - `ui.icons = false`;
  - `ambiwidth=double`;
  - terminals with and without extended underline.

## 13. Phased Implementation Plan

Each slice is one reviewable change with its own tests and leaves `main` working.

**Delivery A: grid foundation and metadata**

- **A0 (this change).** Assessment, baseline benchmark (`bench_xlsx`), this design, and ADR-009
  (Proposed).
- **A1.** Render goldens for the current Workbook and Table views.
- **A2.** Extract `axis.lua` and `pages.lua` and migrate both views to them with no visual change.
  Hidden tracks, the frozen band and pinned pages are added with the slices that need them
  (C1, C3), not in A2.
  F1 ships earlier as a standalone fix (§15, Q7), with a regression test on a 600-column sheet;
  A2 carries that test over to the generalized column windows.
- **A3 (Rust).**
  - the presentation pass and the switch to `next_cell_with_formula`;
  - the style registry;
  - `workbook.sheet_layout` and the extended viewport fields;
  - the merge index and the capability.

  Bench gate: open time and RSS budgets. *Done:* medians of 5 interleaved runs on the large
  workbook: open + load "Data" 887 → 759 ms, RSS 640 → 564 MiB, "Data" page 174.1 → 186.7 KiB
  (+7%), "Merged" page 219.0 → 235.8 KiB; navigation and render unchanged within noise.
- **A4 (Lua).**
  - the `presentation` option, with `semantic` equal to the A1 goldens;
  - source widths, defaults and hidden columns in `source` mode;
  - boundary-column compositor with gridlines and vertical borders;
  - active row and column header groups.

  Exit criteria: ADR-009 gates G1–G3 answered and benchmarks within budget.

  *Done:* `lua/specio/ui/grid/borders.lua` and `compose.lua` build each row as gutter, then
  cells separated by one boundary column each. Hidden and zero-width columns are size-0
  tracks that `axis` skips (`step`, `nearest_shown`). `semantic` keeps the old renderer and
  matches every A1 golden (G5). An older core without `presentation_version` falls back to
  `semantic`. G3, medians of 5 interleaved runs against `07925e9` on the large workbook:

  | Measure | Before | After |
  |---|---|---|
  | "Wide" move, 240×60 | 1.98 ms | 2.35 ms (1.19×) |
  | "Wide" horizontal page, 240×60 | 1.89 ms | 2.77 ms |
  | "Merged" move, 240×60 | 0.97 ms | 1.12 ms |
  | Small workbook move, 80×24 | 0.17 ms | 0.33 ms |
  | Jump to row 50001 + page, 80×24 | 0.59 ms | 1.41 ms |

  Open time, page sizes and RSS stayed within run-to-run noise. Every per-move cost is inside
  budget; the small-workbook move doubled but stays far under the 2 ms data-move budget.

**Delivery B: text rendering and source styles**

- **B1.** Alignment and overflow. *Done:* `compose.plan_overflow` and `fit`. General
  numbers show `###` when they do not fit; adapting General precision to the column width
  waits for B3's formatter.
- **B2.** Source colors and font attributes, the highlight namespace, contrast policy, cterm
  mapping, and the cap. *Done:* gate G2 met by an automated test (ADR-009, gate status).
  After B1 drew padding past the used range, the small sample sheet at 240×60 cost 2.8 ms per
  move; one shared gridline mark per blank run brought it to 0.56 ms (A4: 0.34 ms). Medians of
  5 interleaved runs against A4: "Merged" 1.21 → 1.48 ms, "Wide" 2.59 → 2.62 ms at 240×60.
- **B3.** *Done:* `core/src/models/numfmt.rs`, with a seeded fuzz test. Lua fits General
  numbers to the column like Excel (fewer decimals, then scientific, at most 11 characters,
  then `###`). Values that look like ISO dates but carry no date format were typed as text in
  the source, so source view treats them as text. Unsupported codes fall back to the stored
  value: conditions, elapsed time, fractions, system formats and `[ColorN]` palette colors
  (the text is kept, the color is not). Number-format subset in Rust: General, `0`, `0.00`, `#,##0[.00]`, percent, scientific,
  sections, `[Color]`, built-in date and time ids 14–22 and 45–47, `@`, quoted and escaped
  literals (`"R$" #,##0.00`), and custom date and time codes built from `d`, `dd`, `m`, `mm`,
  `mmm`, `yy`, `yyyy`, `h`, `hh`, `ss` and `AM/PM` (`dd/mm/yyyy`, `mmm/yy`). Month and day names
  follow the locale, as decided in §15 Q8; the resolved locale travels to `specio-core` with the
  session's presentation settings.
- **B4.** Wrap, row heights, wrap hints, and the line map. *Done* without wrap hints (§7.4,
  as built). Per-move times stayed within run-to-run noise on the benchmark workbook, which has
  no wrapped cells.
- **B5.** Horizontal borders as underlines. *Done:* `borders.horizontal_runs` joins
  neighbouring columns with the same border into one underline that spans the boundary
  columns between them, so ruled tables read as continuous lines. Borders are skipped on a row
  cut by the window bottom, since its last line is not on screen.
- **B6.** Formula bar and Inspector presentation section. *Done.* The section is built in the
  view from the style registry and sheet layout it already holds, with no protocol change. It
  also reports the locale used for number formats, colors lifted for contrast, patterned fills
  shown solid, and properties a terminal cannot show (typeface, size, rotation, shrink to fit,
  diagonal borders). `semantic` view keeps its old one-line formula bar.

Gate: render budgets.

**Delivery C: frozen panes and advanced geometry**

- **C1.** Pane parsing semantics, four-region composition, pinned pages, and narrow degradation.
  *Done* (§7.6, as built).
- **C2.** Merged-region layout. *Done* (§7.5, as built).
- **C3.** Hidden rows and columns, and reveal. *Done* (§7.7, as built).
- **C4.** Viewer overrides, commands, keymaps, and `reset-view`. *Done* (§8.3, as built).
- **C5.** Navigation, selection, copy and export across panes and hidden dimensions. *Done.*
  Absolute coordinates made most of this hold already; the tests now pin it down. Paging moves
  by the scrolling part of the screen, below the frozen rows.

**Delivery D: integration and stabilization**

- **D1.** Table view on the shared grid. *Done* (§9, as built).
- **D2.** Benchmarks and memory review, including a bounded loaded-sheet cache. *Done*
  (§10.1): every budget met; loaded sheets bounded; 64-column windows.
- **D3.** Manual verification across colorschemes and terminals. *Done* (headless sweep below
  plus real-file & real-terminal G4 verification recorded in ADR-009).
- **D4.** `doc/specio.txt`, `docs/architecture.md`, `docs/protocol.md`, and the unsupported-feature
  list. ADR-009 is moved to Accepted once its gates pass.
  *Done:* `:help specio-workbook` documents the presentations, conversions, overrides and the
  unsupported list; `:checkhealth specio` reports layout support and the date locale; ADR-009 is
  Accepted and ADR-003, ADR-004 and ADR-006 are amended.

### 13.1 D3 verification (headless)

A headless sweep rendered every presentation sheet of `tests/fixtures/xlsx/presentation.xlsx`
under 12 built-in colorschemes (`default` dark and light, `habamax`, `morning`, `quiet` dark and
light, `shine`, `sorbet`, `zellner`, `retrobox`, `lunaperche`, `peachpuff`), with
`termguicolors` on and off. It then rendered the freeze, merge, wrap, hidden and overflow
sheets at 40×12, 60×16, 120×30 and 200×50 in `tab`, `split`, `vsplit` and `float` layouts, with
icons on and off, moving the cursor, paging and returning.

Checked and passing:

- no render errors; the window is bound to the source-style namespace;
- source font colors on the terminal background keep at least 3:1 contrast (lowest 3.03);
  source fills keep the author's colors;
- every generated group has a 256-color fallback when `termguicolors` is off;
- the cursor stays on screen; grid and tab lines fit the window;
- with icons off, no box-drawing, arrow or ellipsis glyphs appear.

Fixed on the way:

- `quiet` and `sorbet` clear `Title`, and `lunaperche` clears `Identifier` and `Function`, which
  left the title, the active column header, keys and formulas without a highlight. Those
  groups now fall back to the next group the colorscheme defines, else to bold or italic.
- The worksheet tab bar ran off narrow windows and could hide the active tab. It now scrolls
  to keep the active tab in view and shows `◀`/`▶` where tabs are cut off. Two 40×16 goldens
  changed in that line only.
- Hidden worksheets were listed like visible ones (F6). They are now dimmed and marked
  `(hidden)` (§15, Q6).

Observed, left as is:

- In `shine`, `zellner` and `morning`, `PmenuSel` is black on yellow, so the active cell
  differs from the background in hue rather than luminance (ratio 1.06–1.18). The terminal
  cursor and the formula bar's cell reference mark it without color.
- The status and hint lines are clipped on narrow windows, as before this work.

Real-file and real-terminal verification (box-drawing/underline rendering, true-color contrast,
and Excel/LibreOffice/Google Sheets compatibility) was subsequently completed for gate G4; see
ADR-009's gate status.

## 14. Risks

| Risk | Mitigation |
|---|---|
| Width and height conversions depend on the workbook font; Calibri 11 is assumed | Documented formula; the Inspector shows source units; `compact` mode and `autofit` as escapes |
| Source colors unreadable on dark themes; calamine erases "automatic" color | Automatic-color heuristic plus contrast policy (Q3). If the heuristic misfires, parse `<fonts>` colors ourselves (small, isolated) |
| Lua render cost grows with overflow, wrap, borders and source styles | Per-row composition cache, column windows, budgets enforced in each delivery |
| Payload grows with `style_id`, `formatted` and `text` | Per-page style subsets, column windows, omitted defaults; a payload budget |
| Memory is already ≈600 MiB per 1M-cell sheet (F4) | Inline `u32` ids; runs only for blank styled cells; the streaming pass drops calamine's dense ranges; D2 cache bound |
| Excel number formats are a large surface | Explicit subset, raw fallback with an Inspector note, table-driven tests |
| Unknown heights of unloaded rows make scrolling jumpy | Wrap hints for whole rows, source `ht` known per page, pinned overscan |
| Window highlight namespace behaves unexpectedly with extmarks | ADR-009 gate G2; prefixed global groups as fallback |
| Extended underline and box-drawing support varies by terminal | Plain underline fallback; ASCII under `ui.icons = false` or `ambiwidth=double` |
| Synthetic fixtures miss real-world quirks (implicit `ht`, `x14ac`, column ranges, shared formulas) | Real-file corpus (Q4); the generator emulates known Excel output |
| Overlap with ADR-008 (Proposed), which also amends ADR-006 and the protocol | Disjoint code paths; ADR-009 sequences protocol edits after ADR-008's §2 if both are accepted |
| Coupling to calamine internals (palette via `worksheet_cells_reader`) and to the `zip`/`quick-xml` versions | Pinned versions; a duplicate-version test; the probe re-runs on each calamine bump |

## 15. Maintainer Decisions

Decided on 2026-12-08 (Q1–Q3, Q5–Q8) and closed on 2026-12-09 (Q4 / gate G4). All items below
are resolved.

1. **Grid origin in `source` mode: start at A1.** The initial scroll goes to the source
   `topLeftCell`, or to the used-range start when the sheet has none, as Excel does. Today's
   clipping to the used range remains in `compact` and `semantic`.
2. **Numbers that do not fit: Excel's `###` fill** for numeric and date cells in `source` mode.
   The value stays available in the formula bar and Inspector. A clipped number such as `12345…`
   for `1234567.89` misstates magnitude. `semantic` keeps today's ellipsis.
3. **Contrast policy: adjust.** When an explicit source font color on the terminal background
   would fall below 4.5:1 contrast (WCAG AA body text; adjusted from 3:1 after real dark-terminal
   review where lifted `#0000FF` at `#5252FF` proved too dim), its lightness is adjusted and its
   hue kept. Borders and underlines lift to 3:1. The exact color is always shown in the Inspector.
4. **Real-world fixtures: done (2026-12-09).** Verified on 25 public real-world workbooks
   (43 sheets) authored by Microsoft Excel, LibreOffice Calc and Google Sheets across dark and
   light colorschemes plus direct terminal inspection, closing gate G4 (see ADR-009). Synthetic
   committed fixtures under `tests/fixtures/xlsx/` remain deterministic and self-contained.
5. **Keymaps: accepted.** `=` autofits the column, `g=` autofits visible columns, `zf` / `zF`
   freeze and unfreeze, `zh` toggles hidden rows and columns, `zw` toggles wrap (§8.3).
6. **Hidden worksheets: listed, dimmed and marked `(hidden)`** in the tab bar, never removed.
   *As built (D3):* also marked in the sheet picker; the active tab keeps its own mark.
7. **F1 (columns beyond 500): ships now as a standalone fix**, on its own branch from `main`, ahead
   of A2.
8. **Month and day names in custom date formats: follow the locale.** Excel uses the viewer's
   system language for `mmm` and `ddd` when the code has no locale tag (`ago/26` in Portuguese,
   `Aug/26` in English); Specio does the same. Precedence, highest first: an explicit locale tag
   in the format code (`[$-416]`), the `workbook.locale` option, then Neovim's `v:lc_time`. Names
   come from a small built-in table (English, Portuguese, Spanish, French, German, Italian);
   any other locale falls back to English, and the Inspector shows the locale used. The option
   exists because the system locale is often English on machines whose documents are not
   (for example, `v:lc_time` set to `en_US.UTF-8` when viewing Portuguese or German workbooks).

   *Correction (B3):* this item originally said that separators and digit grouping come from
   the format code "as in Excel". That is wrong. Excel stores codes in en-US form and shows
   them with the system's separators, so pt-BR Excel shows `#,##0.00` as `1.234,50`. Following
   the locale therefore covers the decimal mark, digit grouping, and the short date used by
   built-in ids 14 and 22 (`m/d/yyyy` in en-US, `dd/mm/yyyy` in pt-BR, `dd.mm.yyyy` in German).
