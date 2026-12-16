# Specio Frontend–Backend Protocol Specification (v1)

## 1. Transport and Framing

- **Transport**: Binary standard input (`stdin`) and standard output (`stdout`) of the persistent
  `specio-core` child process, spawned directly by Neovim via `vim.uv.spawn` (no shell).
- **Diagnostics**: `stdout` is strictly reserved for MessagePack-RPC frames. All diagnostic logs
  must go to `stderr` or an explicitly configured local log file.
- **Wire Format**: Standard MessagePack-RPC frames concatenated on the byte stream:
  - Request: `[0, msgid, method, [params]]`
  - Response: `[1, msgid, error, result]`
  - Notification: `[2, method, [params]]`
- **Maps**: All parameter objects and result payloads are encoded as MessagePack maps with string
  keys (`rmp_serde::to_vec_named` on Rust; `vim.mpack.encode` with `vim.empty_dict()` for empty maps
  on Lua).
- **Maximum Message Size**: `16,777,216` bytes (16 MiB) per incoming or outgoing frame. Frames
  exceeding this limit are rejected with `RESOURCE_LIMIT`.

## 2. Versioning and Capability Negotiation

- `PROTOCOL_VERSION = 1`.
- Immediately after spawning `specio-core`, the client sends `core.handshake`:
  - Request params:
    ```json
    {
      "protocol_version": 1,
      "client_name": "specio.nvim",
      "client_version": "0.2.0"
    }
    ```
  - Response result:
    ```json
    {
      "protocol_version": 1,
      "min_supported_version": 1,
      "max_supported_version": 1,
      "core_version": "0.2.0",
      "capabilities": {
        "formats": ["csv", "tsv", "json", "jsonl", "ndjson", "xlsx", "log"],
        "views": ["table", "tree", "workbook", "events", "raw"],
        "operations": [
          "table.viewport",
          "table.inspect_cell",
          "table.set_filters",
          "table.set_sort",
          "table.search",
          "table.export",
          "tree.children",
          "tree.expand_recursive",
          "tree.inspect_node",
          "tree.search",
          "tree.select_record",
          "workbook.sheets",
          "workbook.select_sheet",
          "workbook.viewport",
          "workbook.inspect_cell",
          "workbook.search",
          "workbook.export",
          "workbook.project_dataset",
          "workbook.sheet_layout",
          "workbook.presentation",
          "events.viewport",
          "events.analytics",
          "events.inspect",
          "events.set_filter",
          "events.search",
          "events.jump_severity",
          "events.follow",
          "events.pause",
          "events.resume",
          "events.stop",
          "raw.viewport",
          "operation.cancel"
        ],
        "max_message_bytes": 16777216,
        "presentation_version": 1
      }
    }
    ```
- `workbook.presentation` in `operations` is a capability marker, not a method: together with
  `presentation_version >= 1` it says the core serves source workbook presentation (ADR-008). A
  client must not send the absolute-window parameters or `workbook.sheet_layout` to a core
  without it; Specio.nvim then shows the `semantic` presentation.
- If the requested `protocol_version` is outside `[min_supported_version, max_supported_version]`,
  `specio-core` returns a structured `PROTOCOL_MISMATCH` error without terminating unexpectedly.

## 3. Indexing, Revisions, and Stale Response Prevention

- **Indexing Convention**:
  - `row_index`, `col_index`, `row_offset`, `col_offset`, `byte_offset`: **0-based** integers.
  - `source_line`: **1-based** integer matching Neovim buffer line numbers.
- **Revisions**:
  - `session_id`: Unique string identifier assigned on `session.open`.
  - `source_revision`: Monotonic `u64` starting at `1`, incremented on `session.refresh`.
  - `view_revision`: Monotonic `u64` starting at `1`, incremented whenever active filters, sorts, or
    parsing options change.
- Every data response (`table.viewport`, `table.search`, `raw.viewport`, etc.) echoes `session_id`,
  `source_revision`, and `view_revision`. The Lua client drops any response whose revision is older
  than the session's current revision.

## 4. Structured Errors

Error field of a Response frame `[1, msgid, error, null]`:

```json
{
  "code": "INVALID_REGEX",
  "message": "Invalid regular expression: unclosed group",
  "details": { "pattern": "(abc" },
  "retryable": false
}
```

### Standard Error Codes

| Code | Meaning |
|---|---|
| `INVALID_REQUEST` | Malformed frame, missing required field, or invalid parameter type |
| `METHOD_NOT_FOUND` | Unknown RPC method |
| `PROTOCOL_MISMATCH` | Unsupported protocol version |
| `NOT_FOUND` | File or path does not exist |
| `PERMISSION_DENIED` | Insufficient OS permissions to read source |
| `UNSUPPORTED_FORMAT` | Format unrecognized or not supported by this build |
| `PARSE_ERROR` | Unrecoverable format error |
| `INVALID_FILTER` | Malformed filter tree or unsupported operator |
| `INVALID_REGEX` | Invalid or oversized regular expression |
| `OUT_OF_RANGE` | Requested row, column, or byte offset is out of bounds |
| `RESOURCE_LIMIT` | Exceeded safety bound (message size, nesting, column count, etc.) |
| `CANCELLED` | Operation cancelled via `operation.cancel` or session closure |
| `SESSION_NOT_FOUND` | Referenced `session_id` does not exist or was closed |
| `CAPABILITY_UNSUPPORTED` | Operation not supported by the session's logical model |
| `INTERNAL_ERROR` | Unexpected backend failure (never includes raw panic traces by default) |

## 5. Typed Cell Representation

```json
{
  "kind": "integer",
  "display": "10021",
  "raw": "10021",
  "truncated": false
}
```

Supported `kind` values:
`string`, `integer`, `float`, `boolean`, `date`, `datetime`, `null`, `empty`, `missing`, `blank`,
`invalid`, `json`.

Viewport cells include `kind`, `display` (truncated to `max_cell_chars`, sanitized for single-line
rendering metadata), and `truncated` (boolean). Full untruncated content, raw text, and source
coordinates are returned by `table.inspect_cell`.

## 6. RPC Methods

### Core Lifecycle

- `core.handshake`: Negotiate protocol version and return capabilities.
- `core.capabilities`: Query current backend capabilities and version info.
- `core.shutdown`: Flush diagnostics, release all sessions, reply `{ "ok": true }`, and exit cleanly.
- `operation.cancel`: Params `{ "request_id": u64 }`. Signals cancellation on an in-flight request.
  Returns `{ "cancelled": bool }`.

### Sessions

- `session.open`:
  - Params:
    ```json
    {
      "source": {
        "kind": "file",
        "path": "/abs/path/data.csv"
      },
      "format": "auto",
      "options": {
        "delimiter": null,
        "has_header": null
      }
    }
    ```
    (Also supports `"kind": "buffer"` with `{ "name": "...", "content": "...", "path": null }` for
    unnamed or unsaved Neovim buffers.)
  - Result: Session metadata snapshot (`session_id`, `name`, `format`, `default_view`,
    `available_views`, `capabilities`, `source_revision`, `view_revision`, `source_info`,
    `table_meta`, `diagnostics`).
- `session.metadata`: Params `{ "session_id": "..." }`. Returns current metadata plus `stale: bool`
  indicating whether the underlying file changed on disk since open/refresh.
- `session.refresh`: Params `{ "session_id": "...", "options": {} }`. Re-reads and re-indexes the
  source, increments `source_revision`, reapplies active filters/sorts if valid, and returns updated
  metadata.
- `session.close`: Params `{ "session_id": "..." }`. Cancels in-flight operations for the session
  and releases resources.

### Tabular Operations (`table.*`)

- `table.viewport`:
  - Params: `{ "session_id", "row_offset", "row_limit", "col_offset", "col_limit", "max_cell_chars" }`
  - Result: `{ "session_id", "source_revision", "view_revision", "total_rows", "filtered_rows", "total_cols", "row_offset", "col_offset", "columns": [...], "rows": [{ "view_index", "record_index", "source_line", "cells": [...] }] }`
- `table.inspect_cell`:
  - Params: `{ "session_id", "view_row", "col_index" }`
  - Result: `{ "session_id", "source_revision", "view_revision", "view_row", "record_index", "col_index", "column_name", "column_type", "cell": { "kind", "display", "raw", "truncated", "byte_len", "diagnostic" }, "source": { "path", "line", "byte_offset" } }`
- `table.set_filters`:
  - Params: `{ "session_id", "combinator": "and" | "or", "filters": [{ "column": col_idx, "op": "...", "value": "...", "case_sensitive": false }] }`
  - Operators: `eq`, `neq`, `contains`, `not_contains`, `starts_with`, `ends_with`, `gt`, `gte`,
    `lt`, `lte`, `is_null`, `is_not_null`, `regex`.
  - Result: `{ "session_id", "source_revision", "view_revision", "total_rows", "filtered_rows", "active_filters": [...] }`
- `table.set_sort`:
  - Params: `{ "session_id", "sort": [{ "column": col_idx, "direction": "asc" | "desc", "nulls": "last" | "first" }] }`
  - Result: `{ "session_id", "source_revision", "view_revision", "active_sort": [...] }`
- `table.search`:
  - Params: `{ "session_id", "query", "mode": "plain" | "regex", "case_sensitive": false, "column": null | col_idx, "max_matches": 10000 }`
  - Result: `{ "session_id", "source_revision", "view_revision", "total_matches", "truncated", "matches": [{ "view_row", "col_index" }] }`
- `table.export`:
  - Params: `{ "session_id", "format": "csv" | "tsv" | "json", "row_start", "row_end", "cols": [col_idx...], "include_header": true, "destination": null | "/path/to/out" }`
  - If `destination` is `null`, returns `{ "content": "...", "row_count", "byte_len" }` (capped by
    `max_message_bytes`). If `destination` is provided, writes explicitly requested export file
    (refusing to overwrite the source file itself).

### Tree Operations (`tree.*`)

- `tree.children`: Params `{ "session_id", "node_id", "offset", "limit", "max_preview_chars" }`.
  Returns paginated `TreeNodeDto` children for lazy expansion.
- `tree.expand_recursive`: Params `{ "session_id", "node_id", "max_depth", "max_nodes", "max_preview_chars" }`.
  Returns safety-bounded child batches across up to `max_depth` levels and `max_nodes` nodes.
- `tree.inspect_node`: Params `{ "session_id", "node_id" }`. Returns full node metadata, canonical
  RFC 6901 JSON Pointer, JSONPath, source line/byte coordinates, safely sanitized value, and
  pretty-printed JSON subtree.
- `tree.search`: Params `{ "session_id", "query", "mode": "plain" | "regex", "target": "both" | "keys" | "values", "case_sensitive": false, "max_matches": 5000 }`.
  Returns matching `node_id`s in visual pre-order alongside `ancestor_ids` for automatic expansion.
- `tree.select_record`: Params `{ "session_id", "view_row" | "record_index" }` (JSONL sessions).
  Parses the targeted JSONL record into the active Tree document (isolating malformed lines as an
  `invalid` root node with parse diagnostics).

### Workbook Operations (`workbook.*`)

- `workbook.sheets`: Params `{ "session_id" }`. Enumerates worksheets in exact workbook order with
  lazy-load status and original range bounds. A sheet summary adds `visibility`
  (`"hidden"` or `"very_hidden"`) for a tab the workbook hides; it is omitted for visible tabs.
- `workbook.select_sheet`: Params `{ "session_id", "sheet_index" | "sheet_name" }`. Loads worksheet
  lazily on demand and returns updated session snapshot.
  - Loaded sheets are bounded: the active sheet always stays loaded, at most 8 sheets stay
    loaded, and the inactive ones together hold at most 2,000,000 populated cells. The least
    recently selected are dropped first, so a sheet's `loaded` can turn `false` again; selecting
    it loads it again.
- `workbook.viewport`: Params `{ "session_id", "row_offset", "row_limit", "col_offset", "col_limit", "max_cell_chars" }`.
  Returns virtualized rows/columns carrying true original Excel coordinates (`abs_row`, `excel_row`,
  `abs_col`, `letters`, `cell_ref`), cached `ViewportCell`, and formula preview metadata.
  - Absolute windows (ADR-008, when `capabilities.presentation_version >= 1`): pass `abs_row_offset` and `abs_col_offset` to address the sheet from `A1`. The legacy offsets are then ignored. An optional `locale` (`"pt_BR.UTF-8"`, `"de-DE"`; at most 64 bytes) turns on number formatting.
  - Results of absolute windows add `abs_row_offset`, `abs_col_offset`, `extent_rows`, `extent_cols`, `styles` (only the styles this page references, by id) and `merges`.
  - Rows add `height_pt?`, `custom_height?` and `hidden?`.
  - Cells add `style_id?`, `formatted?` (the value in its number format, display only) and `formatted_color?` (`#RRGGBB` from a `[Color]` section), plus `text?` (newlines kept) for wrap-enabled text cells.
- `workbook.sheet_layout`: Params `{ "session_id", "sheet_index"? }` (default: the active sheet).
  Returns a loaded sheet's source layout: `layout` (`show_grid_lines`, `right_to_left`, default
  widths and heights, `columns`, `pane`, diagnostics), `hidden_rows` (`[[first, last], ...]`),
  `extent_rows`, `extent_cols`, default font, and style and merge counts. It is synchronous and
  fails if the sheet is not loaded.
- `workbook.inspect_cell`: Params `{ "session_id", "abs_row", "abs_col" }`. Returns full coordinate
  (`Sheet!D5`), stored formula expression, cached value (explicitly distinguished from live
  recalculation), and error diagnostics.
- `workbook.search`: Params `{ "session_id", "query", "mode", "case_sensitive", "include_formulas", "max_matches" }`.
- `workbook.export`: Params `{ "session_id", "format", "start_row", "start_col", "end_row", "end_col", "include_header", "destination" }`.
  Refuses to overwrite the active workbook file.
- `workbook.project_dataset`: Params `{ "session_id", "range_ref" | "start_row".."end_col", "has_header" }`.
  Derives a read-only `table.*` Dataset Mode projection without mutating the workbook or shifting
  original coordinates.

### Event Stream Operations (`events.*`)

- `events.viewport`: Params `{ "session_id", "offset", "limit", "max_message_chars" }`.
  Returns paginated `EventDto` entries (`view_index`, `event_index`, `start_line`, `line_count`,
  `timestamp`, `severity`, `severity_label`, `message_preview`, `truncated`, `has_fields`) plus
  current `events_meta` and `active_event_filter`. Lazily indexes `.jsonl` sessions on first use.
- `events.inspect`: Params `{ "session_id", "view_index" }`. Returns complete safely sanitized
  multiline event / stack trace, parsed structured `fields`, raw event bytes, and 1-based source
  coordinates.
- `events.set_filter`: Params `{ "session_id", "severities": [...], "query", "mode": "plain" | "regex", "case_sensitive": false }`.
  Optional chart predicates intersect these filters. Pass `time_range` as `{basis, start, end}` with
  seconds and an exclusive end, `hour` as `{basis, weekday?, hour}` with Monday as zero, `facets`
  as `[{field?, value, pattern?}]` (omit field for error messages), or `numeric` as
  `[{field, min, max, inclusive?}]`. Time basis is `utc` or `clock`. Indexed time and severity
  predicates use no disk reads.
- `events.analytics`: Params `{session_id, options?: {buckets?, interval?, field?, metric?, patterns?}}`.
  `interval` is the minimum bucket size in seconds. The cancellable request returns
  `{source_revision, view_revision, events_meta, chart}` for the active event filters.
  `chart` includes severity counts, comparable timestamp bounds and basis, time buckets (each
  with up to three `preview_rows` indices in the filtered Event Stream), a heatmap,
  structured field discovery, error and field rankings, metric statistics, and histogram sample counts.
  The cache extends from newly indexed matching events during append and resets on source rotation,
  filter changes, or different aggregation options.
- `events.search`: Params `{ "session_id", "query", "mode", "case_sensitive", "max_matches" }`.
- `events.jump_severity`: Params `{ "session_id", "from_view_index", "forward": true, "severities": ["error", "fatal"] }`.
  Locates next/previous matching severity index directly from the in-memory event index.
- `events.follow` / `events.resume`: Params `{ "session_id", "poll_interval_ms": 150 }`.
  Starts or resumes non-blocking incremental tailing on file-backed logs, deferring incomplete lines
  until `\n` is flushed and detecting truncation or Unix inode rotation automatically.
- `events.pause` / `events.stop`: Params `{ "session_id" }`. Pauses or stops background tailing.

### Raw View (`raw.*`)

- `raw.viewport`:
  - Params: `{ "session_id", "line_offset", "line_limit", "max_line_chars" }`
  - Result: `{ "session_id", "source_revision", "total_lines", "line_offset", "lines": [{ "line_number", "text", "truncated" }] }`

## 7. Notifications (Server -> Client)

- `operation.progress`: `{ "request_id", "session_id", "stage", "current", "total", "message" }`
- `operation.completed`: `{ "request_id", "session_id", "elapsed_ms" }`
- `operation.failed`: `{ "request_id", "session_id", "error": { ... } }`
- `events.appended`: `{ "session_id", "source_revision", "view_revision", "new_events", "updated_last_event", "total_events", "filtered_events", "rotated_or_truncated", "notice", "counts" }`
- `session.changed`: `{ "session_id", "stale": true, "reason": "modified" | "deleted" }`
- `core.diagnostic`: `{ "level": "info" | "warn" | "error", "message" }`

## 8. Reserved Namespaces (Planned)

- Planned: `profile.column`, in-memory `session.open` for `specio.inspect()`
