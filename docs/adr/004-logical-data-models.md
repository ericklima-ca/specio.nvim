# ADR-004: Logical Data Models

- **Status**: Accepted
- **Date**: 2026-12-04
- **Amended by**: [ADR-008](008-source-faithful-spreadsheet-presentation.md) (2026-12-09) — workbook source presentation metadata alongside stored values

## Context

Specio targets fundamentally different data shapes: rectangular tables (CSV/TSV), hierarchical trees
(JSON), multi-sheet coordinate grids with formulas (XLSX), and append-only event streams (logs).
Forcing all formats into a single flat table loses critical semantics such as spreadsheet coordinates
or tree hierarchy.

## Decision

1. Separate **Format Adapters** from **Logical Data Models** and **Visualization Providers**.
2. Define distinct capability-oriented logical models (`Tabular`, and planned `Hierarchical`,
   `Workbook`, `EventStream`) rather than forcing every format into one rectangular schema.
3. Preserve explicit semantic cell kinds (`String`, `Integer`, `Float`, `Boolean`, `Date`,
   `DateTime`, `Null`, `Empty`, `Missing`, `Blank`, `Invalid`, `Json`) alongside raw source text so
   empty strings, nulls, missing fields, numeric zero, and boolean false are never conflated.
4. Support projections between models where meaningful (e.g., homogeneous JSON arrays or XLSX cell
   ranges projected into a read-only Tabular view).
5. *(Amended by ADR-008)* Attach source presentation metadata to the `Workbook` model (a
   workbook-wide deduplicated style registry referenced by `u32` ids, plus per-sheet column
   widths, row heights, hidden runs, frozen panes, merged regions, and gridline visibility) in
   source units, strictly separate from stored cell values so display formatting never alters copy,
   search, export, inspection, or Dataset Mode projections.

## Consequences

- Each view renders data naturally without awkward schema hacks.
- Operations declare required capabilities; unsupported commands return clear user explanations.
- Adding new formats (or new views) requires implementing only the adapter or view, not rewriting
  core infrastructure.
