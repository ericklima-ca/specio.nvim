# ADR-006: Virtualized Rendering and Byte-Offset Indexing

- **Status**: Accepted
- **Date**: 2026-12-04
- **Amended by**: [ADR-009](009-source-faithful-spreadsheet-presentation.md) (2026-12-09) — §4 clarified to single-buffer virtualization and four-region composition

## Context

Materializing 1,000,000 CSV rows into a Neovim buffer or sending full datasets over RPC freezes the
editor and wastes memory. Conversely, hitting the backend synchronously on every single `j`/`k`
keypress introduces noticeable cursor latency.

## Decision

1. **Backend byte-offset indexing**: When opening a CSV/TSV file, `specio-core` scans raw byte
   records with `csv::Reader` (handling multiline quoted fields, CRLF/LF, and UTF-8 BOM accurately)
   and stores only compact `RowLocation { byte_offset, line, record_index }` entries (~24 bytes per
   row). Schema and column widths are inferred using bounded sampling (default 1,000 rows).
2. **On-demand viewport materialization**: `table.viewport` seeks directly to the requested logical
   rows and parses only that visible window. Filtering and sorting store compact `Vec<u32>` logical
   row indices rather than cloning full cell matrices.
3. **Frontend window virtualization + LRU page cache**: The Neovim body buffer renders only the
   visible viewport rows, backed by a bounded LRU page cache with configurable overscan (default 20
   rows). Moving within cached pages re-renders locally in single-digit milliseconds; crossing page
   boundaries triggers async prefetching guarded by `(source_revision, view_revision)`.
4. **Single-buffer virtualization and four-region composition** *(amended by ADR-009)*: Header,
   footer, frozen rows, frozen columns, frozen corner, and the scrollable body are composed into
   one virtualized workspace buffer from a single layout rather than synchronized fixed Neovim
   windows. The shared 2-D page cache (`lua/specio/ui/grid/pages.lua`) fetches column windows
   on demand and pins pages containing frozen rows and columns so frozen panes stay in lockstep
   with horizontal and vertical scrolling.

## Consequences

- Constant-size Neovim buffers regardless of file size (10 rows or 1,000,000 rows).
- Immediate cursor responsiveness during normal scrolling and navigation.
- Exact 1-based line numbers and byte offsets remain available for every row (`gd` Jump to Source).
- Sorting very large datasets still reads the sort column(s) across all rows, mitigated by periodic
  cancellation checks and progress notifications.
