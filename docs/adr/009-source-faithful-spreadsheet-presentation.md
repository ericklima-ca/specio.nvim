# ADR-009: Source-Faithful Spreadsheet Presentation and a Shared Grid Renderer

- **Status**: Accepted (2026-12-09). All gates G1–G5 are met.
- **Date**: 2026-12-08
- **Amends**: ADR-003 / `docs/protocol.md` (additive fields and one method),
  ADR-004 (workbook presentation metadata), ADR-006 (§4 wording; four-region composition)
- **Design**: [`docs/design/spreadsheet-presentation.md`](../design/spreadsheet-presentation.md)
- **Numbering**: ADR-008 (binary inspection) is reserved on branch `spike/adr-008-binary-poc`.

## Context

The Workbook view renders each cell independently. Widths come from content, a fixed two-space
gap separates columns, colors come from inferred value types, and long text is truncated. It
ignores everything the workbook says about its own appearance: styles, borders, gridline
visibility, column widths, row heights, wrapping, hidden dimensions and frozen panes. Users
therefore see Specio's interpretation of a spreadsheet rather than the spreadsheet itself.

Four facts constrain the solution:

1. calamine 0.39 resolves cell styles: fonts, fills, borders, alignment, number formats, and
   theme, indexed and tinted colors. It exposes no sheet layout: no `<cols>`, row heights, hidden
   flags, `<sheetViews>`, panes or gridline flag.
2. The current loader already makes three full passes over each worksheet's XML. Adding styles
   naively would add two more and about +45% open time on a 1M-cell sheet (design §4.4).
3. Terminal display widths depend on Neovim settings that only the frontend knows.
4. Both views re-render the visible window into one buffer on every move. This is the existing
   virtualization model (ADR-006), and frozen headers already work this way. ADR-006 §4's mention
   of "fixed windows" does not match the code.

Workbook and Table views also duplicate their viewport machinery, and both silently stop
fetching columns beyond 500 (design §2.4, F1).

## Decision

1. **Three presentation layers stay separate.**
   - *Source presentation* is what the document defines.
   - *Viewer presentation* is Specio's navigation and interaction chrome.
   - *User overrides* are reversible local preferences.

   Overrides never modify the workbook, and resetting them restores the source presentation.
   Specio never infers document formatting from cell contents.
2. **Rust reports facts in source units; Lua computes terminal geometry.** `specio-core` reports
   styles, widths (Excel characters), heights (points), hidden runs, pane metadata, merges and the
   gridline flag. The Lua grid converts them to terminal cells with documented rules.
3. **Metadata comes from one Specio-owned streaming pass per worksheet**, using `quick-xml` and
   `zip` at the versions calamine already locks. It collects the layout prelude, row attributes,
   cell style ids and merges. calamine's one-pass `next_cell_with_formula` provides values and
   formulas, and calamine's resolved `cellXfs` palette is the style registry. The registry is
   deduplicated by visual content and referenced by `u32` ids; it is never copied per cell.
   Package relationships locate parts.
4. **One virtualized buffer, four regions.** The frozen corner, frozen rows, frozen columns and
   the scrollable body are composed into the same buffer lines from one layout. No synchronized
   windows, and no duplicated logical rows or columns. Pages holding frozen rows and columns are
   pinned in the cache.
5. **One terminal column per column boundary; horizontal borders as underline attributes.** The
   boundary column carries, in priority order, viewer chrome, a source border, overflowing text,
   fill continuation, a gridline, or a space. Ordinary rows never grow extra separator lines.
6. **A shared grid infrastructure** under `lua/specio/ui/grid/`:
   - `axis` and `layout`: geometry;
   - `pages`: a 2-D page cache with column windows;
   - `compose`: the renderer;
   - `borders` and `styles`.

   Workbook and Table views stay providers and keep their own domain semantics.
7. **Protocol changes are additive within v1** and gated by the `workbook.presentation`
   capability and `presentation_version`. A frontend facing an older core renders the `semantic`
   presentation, which is today's look.
8. **Presentation modes** `source` (default), `compact` and `semantic` replace per-property
   toggles.
9. **Rendering never changes the data model.** Copy, export, search, Dataset Mode and inspection
   use stored values and absolute coordinates. Formatted display text and overflowed screen text
   never feed them.

## Gates (must be answered before this ADR is Accepted)

| Gate | Question | Evidence required |
|---|---|---|
| G1 | Does the consolidated extraction (Specio pass + `next_cell_with_formula`) keep open time within baseline + 10% and RSS within +10% on the benchmark workbook? Are values and formulas identical to today's readers on the fixture corpus? | `scripts/bench_xlsx.sh` before/after, compared on the median of ≥ 5 runs (open time ranges 764–2105 ms on the reference host), plus a parity test. The probe already suggests ≈ −20% open time |
| G2 | Do generated groups in a window-local highlight namespace (`nvim_win_set_hl_ns`) render correctly through extmarks, combine with overlays, and stay out of the global namespace? | A UI-attached test. A headless check confirmed combination with `Visual`, but single-group cells could not be read reliably through `nvim__inspect_cell`. Fallback: session-prefixed global groups cleared on close |
| G3 | Does the boundary-column compositor with source widths stay within the render budget (≤ 2× baseline and ≤ 8 ms per move at 240×60 on the 200-column sheet)? | `bench_xlsx` render and navigation numbers |
| G4 | Do the width, height and color conversions produce readable, recognizable output on real Excel, LibreOffice and Google Sheets files in dark and light colorschemes? | A manual checklist with screenshots on a real-file corpus |
| G5 | Is the `semantic` presentation byte-identical, in buffer text and extmarks, to today's Workbook view? | Render goldens captured before the refactor |

### Gate status (2026-12-09)

- **G1: met.** Medians of 5 interleaved runs: open + load "Data" 887 → 759 ms, RSS 640 → 564 MiB;
  the parity test passes on every fixture sheet (A3).
- **G2: met.** `screenattr()` does read a headless grid. In
  `tests/integration/test_workbook_source.lua`, a styled cell in the workspace window has exactly
  the attribute of a global group with the same definition. The group is absent from the global
  namespace, a selection overlay changes the attribute, and closing the last workbook clears the
  group. Dropping `nvim_win_set_hl_ns` fails the test. The fallback is not needed.
- **G3: met.** "Wide" move at 240×60: 1.98 → 2.35 ms (1.19×), median of 5 interleaved runs (A4).
- **G4: met.** Verified on 25 real-world workbooks (43 sheets) saved by Microsoft Excel (Windows,
  macOS, Online), LibreOffice Calc (5.1–25.8), and Google Sheets across 8 dark/light and
  `termguicolors`/`notermguicolors` combinations, narrow 80×24 ASCII mode, cursor scrolling, and
  live Inspector `WinResized` splits (0 failures, 0 layout diagnostics, 0 width overflows, 0
  contrast violations across 90 style checks and 1,464 highlight group checks), alongside direct
  terminal review against Excel in dark and light schemes. Review drove final refinements
  (4.5:1 WCAG AA text contrast lifting on terminal backgrounds, `round(width)` column sizing,
  unscrolled frozen-seam overflow, left-scroll `◀` indicator, `nvim_strwidth` resize safety) and
  caught backslash ZIP part paths from Windows exporters, fixed and regression-tested in
  `core/src/adapters/xlsx_layout.rs`.
- **G5: met.** Every A1 golden passes unchanged in `semantic`. D3 later changed one line on
  purpose in two 40×16 goldens: the worksheet tab bar now scrolls to keep the active tab in view
  (design §13.1). The rest of each golden is unchanged.

## Consequences

- Workbooks look like their source within documented terminal limits. The design doc (§4.6)
  lists unsupported features (rotation, gradients, diagonal borders, conditional formatting,
  rich-text runs, split panes); they are reported in the Inspector, never silently claimed.
- Open time is expected to fall because the redundant merge-only pass disappears. Per-page
  payload grows slightly for `style_id` but shrinks overall on wide sheets because pages become
  column windows.
- The grid modules give Table view frozen columns, gridlines, wrapping and bounded autofit with
  little extra code, and fix the 500-column limit in both views.
- `specio-core` takes direct dependencies on `zip` and `quick-xml`, which were previously only
  transitive. No new crate enters the lockfile, but version coupling with calamine must be watched.
- Default Workbook appearance changes. Users who prefer today's look set
  `workbook.presentation = "semantic"`.

## Considered Alternatives

- **Rust computes a render plan (pre-laid-out lines).** Rejected: Rust cannot know `ambiwidth`,
  emoji width or colorscheme contrast, and the plan would have to be recomputed for every resize
  and override.
- **calamine only (`worksheet_style` plus extra passes).** Rejected: it is still missing the
  layout prelude and row attributes, and it adds ≈445 ms of passes on a 1M-cell sheet.
- **Synchronized Neovim windows for frozen panes.** Rejected: cursor hand-off between windows,
  scroll synchronization, float and split interactions, and four windows per workspace add
  complexity. Specio already renders the visible window itself, so composition into one buffer
  costs nothing extra.
- **Separator lines for horizontal borders and gridlines.** Rejected as the default: it doubles
  row height on bordered tables. Underline attributes preserve explicit borders at no line cost.
- **Per-property configuration booleans.** Rejected in favor of three modes; they can be added
  later if users need finer control.
