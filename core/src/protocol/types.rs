use serde::{Deserialize, Serialize};
use serde_json::Value as JsonValue;

use crate::adapters::delimited::DelimitedOptions;
use crate::models::events::{
    EventDto, EventFilterSpec, EventInspection, EventSearchMatch, EventSearchMode, EventsMetadata,
    LogSeverity, SeverityCounts,
};
use crate::models::presentation::SheetLayout;
use crate::models::tree::{
    TreeChildrenPage, TreeMetadata, TreeNodeDto, TreeNodeInspection, TreeSearchMatch,
    TreeSearchMode, TreeSearchTarget,
};
use crate::models::workbook::{
    WorkbookCellInspection, WorkbookMetadata, WorkbookSearchMatch, WorkbookSearchMode,
    WorkbookViewportData,
};
use crate::models::{ColumnSchema, InspectedCell, SourceLocation, ViewportCell};
use crate::operations::analytics::{AnalyticsOptions, AnalyticsResult};
use crate::operations::export::ExportFormat;
use crate::operations::filter::{FilterCondition, FilterSpec, LogicalCombinator};
use crate::operations::search::{SearchMatch, SearchMode};
use crate::operations::sort::SortKey;
use crate::sources::{RawLine, SourceSpec};

pub const PROTOCOL_VERSION: u32 = 1;
pub const MIN_SUPPORTED_VERSION: u32 = 1;
pub const MAX_SUPPORTED_VERSION: u32 = 1;
pub const MAX_MESSAGE_BYTES: usize = 16 * 1024 * 1024; // 16 MiB
pub const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandshakeParams {
    pub protocol_version: u32,
    #[serde(default)]
    pub client_name: Option<String>,
    #[serde(default)]
    pub client_version: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Capabilities {
    pub formats: Vec<String>,
    pub views: Vec<String>,
    pub operations: Vec<String>,
    pub max_message_bytes: usize,
    /// Version of the workbook source-presentation fields (ADR-008); absent in older cores.
    #[serde(default)]
    pub presentation_version: u32,
}

/// Current workbook source-presentation version (ADR-008 §5.1).
pub const PRESENTATION_VERSION: u32 = 1;

impl Capabilities {
    pub fn current() -> Self {
        Self {
            formats: vec![
                "csv".to_string(),
                "tsv".to_string(),
                "json".to_string(),
                "jsonl".to_string(),
                "ndjson".to_string(),
                "xlsx".to_string(),
                "log".to_string(),
            ],
            views: vec![
                "table".to_string(),
                "tree".to_string(),
                "workbook".to_string(),
                "events".to_string(),
                "raw".to_string(),
            ],
            operations: vec![
                "core.handshake".to_string(),
                "core.capabilities".to_string(),
                "core.shutdown".to_string(),
                "operation.cancel".to_string(),
                "session.open".to_string(),
                "session.close".to_string(),
                "session.refresh".to_string(),
                "session.metadata".to_string(),
                "table.viewport".to_string(),
                "table.inspect_cell".to_string(),
                "table.set_filters".to_string(),
                "table.set_sort".to_string(),
                "table.search".to_string(),
                "table.export".to_string(),
                "tree.children".to_string(),
                "tree.expand_recursive".to_string(),
                "tree.inspect_node".to_string(),
                "tree.search".to_string(),
                "tree.select_record".to_string(),
                "workbook.sheets".to_string(),
                "workbook.select_sheet".to_string(),
                "workbook.viewport".to_string(),
                "workbook.inspect_cell".to_string(),
                "workbook.search".to_string(),
                "workbook.export".to_string(),
                "workbook.project_dataset".to_string(),
                "workbook.sheet_layout".to_string(),
                "workbook.presentation".to_string(),
                "events.viewport".to_string(),
                "events.analytics".to_string(),
                "events.inspect".to_string(),
                "events.set_filter".to_string(),
                "events.search".to_string(),
                "events.jump_severity".to_string(),
                "events.follow".to_string(),
                "events.pause".to_string(),
                "events.resume".to_string(),
                "events.stop".to_string(),
                "raw.viewport".to_string(),
            ],
            max_message_bytes: MAX_MESSAGE_BYTES,
            presentation_version: PRESENTATION_VERSION,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct HandshakeResult {
    pub protocol_version: u32,
    pub min_supported_version: u32,
    pub max_supported_version: u32,
    pub core_version: String,
    pub capabilities: Capabilities,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CapabilitiesResult {
    pub protocol_version: u32,
    pub core_version: String,
    pub capabilities: Capabilities,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct OkResult {
    pub ok: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CancelParams {
    pub request_id: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CancelResult {
    pub cancelled: bool,
}

// --- Session RPC DTOs ---

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionOpenParams {
    pub source: SourceSpec,
    #[serde(default)]
    pub format: Option<String>,
    #[serde(default)]
    pub options: DelimitedOptions,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionIdParams {
    pub session_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionRefreshParams {
    pub session_id: String,
    #[serde(default)]
    pub options: Option<DelimitedOptions>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SessionCloseResult {
    pub closed: bool,
}

// --- Table RPC DTOs ---

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableViewportParams {
    pub session_id: String,
    #[serde(default)]
    pub row_offset: usize,
    #[serde(default = "default_row_limit")]
    pub row_limit: usize,
    #[serde(default)]
    pub col_offset: usize,
    #[serde(default = "default_col_limit")]
    pub col_limit: usize,
    #[serde(default = "default_max_cell_chars")]
    pub max_cell_chars: usize,
}

fn default_row_limit() -> usize {
    100
}
fn default_col_limit() -> usize {
    50
}
fn default_max_cell_chars() -> usize {
    256
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ViewportRow {
    pub view_index: usize,
    pub record_index: u64,
    pub source_line: u64,
    pub cells: Vec<ViewportCell>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TableViewportResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub total_rows: usize,
    pub filtered_rows: usize,
    pub total_cols: usize,
    pub row_offset: usize,
    pub col_offset: usize,
    pub stale: bool,
    pub columns: Vec<ColumnSchema>,
    pub rows: Vec<ViewportRow>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableInspectCellParams {
    pub session_id: String,
    pub view_row: usize,
    pub col_index: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TableInspectCellResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub view_row: usize,
    pub record_index: u64,
    pub col_index: usize,
    pub column_name: String,
    pub column_type: crate::models::InferredType,
    pub cell: InspectedCell,
    pub source: SourceLocation,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableSetFiltersParams {
    pub session_id: String,
    #[serde(default)]
    pub combinator: LogicalCombinator,
    #[serde(default)]
    pub filters: Vec<FilterCondition>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TableSetFiltersResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub total_rows: usize,
    pub filtered_rows: usize,
    pub active_filters: FilterSpec,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableSetSortParams {
    pub session_id: String,
    #[serde(default)]
    pub sort: Vec<SortKey>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TableSetSortResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub active_sort: Vec<SortKey>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableSearchParams {
    pub session_id: String,
    pub query: String,
    #[serde(default)]
    pub mode: SearchMode,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default)]
    pub column: Option<usize>,
    #[serde(default)]
    pub max_matches: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TableSearchResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub total_matches: usize,
    pub truncated: bool,
    pub matches: Vec<SearchMatch>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableExportParams {
    pub session_id: String,
    pub format: ExportFormat,
    pub row_start: usize,
    pub row_end: usize,
    #[serde(default)]
    pub cols: Option<Vec<usize>>,
    #[serde(default = "default_true")]
    pub include_header: bool,
    #[serde(default)]
    pub destination: Option<String>,
}

fn default_true() -> bool {
    true
}

// --- Tree RPC DTOs (Phase 2: JSON / JSONL) ---

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TreeChildrenParams {
    pub session_id: String,
    #[serde(default)]
    pub node_id: usize,
    #[serde(default)]
    pub offset: usize,
    #[serde(default = "default_tree_limit")]
    pub limit: usize,
    #[serde(default = "default_max_cell_chars")]
    pub max_preview_chars: usize,
}

fn default_tree_limit() -> usize {
    200
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeChildrenResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub stale: bool,
    pub page: TreeChildrenPage,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TreeExpandRecursiveParams {
    pub session_id: String,
    #[serde(default)]
    pub node_id: usize,
    #[serde(default = "default_expand_depth")]
    pub max_depth: usize,
    #[serde(default = "default_expand_nodes")]
    pub max_nodes: usize,
    #[serde(default = "default_max_cell_chars")]
    pub max_preview_chars: usize,
}

fn default_expand_depth() -> usize {
    4
}
fn default_expand_nodes() -> usize {
    500
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeExpandRecursiveResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub root_id: usize,
    pub truncated: bool,
    pub groups: Vec<TreeChildrenPage>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TreeInspectNodeParams {
    pub session_id: String,
    pub node_id: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeInspectNodeResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub inspection: TreeNodeInspection,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TreeSearchParams {
    pub session_id: String,
    pub query: String,
    #[serde(default)]
    pub mode: TreeSearchMode,
    #[serde(default)]
    pub target: TreeSearchTarget,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default)]
    pub max_matches: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeSearchResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub total_matches: usize,
    pub truncated: bool,
    pub matches: Vec<TreeSearchMatch>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TreeSelectRecordParams {
    pub session_id: String,
    /// Optional 0-based `view_row` (resolved through active filter/sort) OR direct `record_index`.
    #[serde(default)]
    pub view_row: Option<usize>,
    #[serde(default)]
    pub record_index: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TreeSelectRecordResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub jsonl_record_index: usize,
    pub jsonl_total_records: usize,
    pub tree_meta: TreeMetadata,
    pub tree_root: TreeNodeDto,
}

// --- Workbook RPC DTOs (Phase 3: XLSX) ---

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookSheetsResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub workbook_meta: WorkbookMetadata,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkbookSelectSheetParams {
    pub session_id: String,
    #[serde(default)]
    pub sheet_index: Option<usize>,
    #[serde(default)]
    pub sheet_name: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkbookViewportParams {
    pub session_id: String,
    #[serde(default)]
    pub row_offset: usize,
    #[serde(default = "default_row_limit")]
    pub row_limit: usize,
    #[serde(default)]
    pub col_offset: usize,
    #[serde(default = "default_col_limit")]
    pub col_limit: usize,
    #[serde(default = "default_max_cell_chars")]
    pub max_cell_chars: usize,
    /// Locale for number formats in absolute windows (`pt_BR.UTF-8`, `de-DE`; B3). When given,
    /// cells with a supported number format carry `formatted` text.
    #[serde(default)]
    pub locale: Option<String>,
    /// Absolute window origin (ADR-008). When either is present the window is addressed from
    /// `A1` instead of from the used range, and `row_offset`/`col_offset` are ignored.
    #[serde(default)]
    pub abs_row_offset: Option<usize>,
    #[serde(default)]
    pub abs_col_offset: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkbookSheetLayoutParams {
    pub session_id: String,
    /// A loaded sheet; defaults to the active sheet.
    #[serde(default)]
    pub sheet_index: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookSheetLayoutResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub sheet_index: usize,
    pub sheet_name: String,
    /// Source facts: gridlines, default dimensions, column ranges, pane, diagnostics.
    pub layout: SheetLayout,
    /// Hidden rows as inclusive 0-based runs.
    pub hidden_rows: Vec<[usize; 2]>,
    pub hidden_rows_truncated: bool,
    /// Rows and columns from `A1` to the last cell with content, style, merge or layout.
    pub extent_rows: usize,
    pub extent_cols: usize,
    /// The Normal style's font, for the Inspector and for automatic text color.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_font_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_font_size: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_fg: Option<String>,
    pub style_count: usize,
    pub merge_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookViewportResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub stale: bool,
    pub viewport: WorkbookViewportData,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkbookInspectCellParams {
    pub session_id: String,
    pub abs_row: usize,
    pub abs_col: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookInspectCellResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub inspection: WorkbookCellInspection,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkbookSearchParams {
    pub session_id: String,
    pub query: String,
    #[serde(default)]
    pub mode: WorkbookSearchMode,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default = "default_true")]
    pub include_formulas: bool,
    #[serde(default)]
    pub max_matches: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookSearchResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub total_matches: usize,
    pub truncated: bool,
    pub matches: Vec<WorkbookSearchMatch>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkbookExportParams {
    pub session_id: String,
    pub format: ExportFormat,
    pub start_row: usize,
    pub start_col: usize,
    pub end_row: usize,
    pub end_col: usize,
    #[serde(default = "default_true")]
    pub include_header: bool,
    #[serde(default)]
    pub destination: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkbookProjectDatasetParams {
    pub session_id: String,
    #[serde(default)]
    pub range_ref: Option<String>,
    #[serde(default)]
    pub start_row: Option<usize>,
    #[serde(default)]
    pub start_col: Option<usize>,
    #[serde(default)]
    pub end_row: Option<usize>,
    #[serde(default)]
    pub end_col: Option<usize>,
    #[serde(default)]
    pub has_header: Option<bool>,
}

// --- Event Stream RPC DTOs (Phase 4: Logs & Live Follow) ---

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventsViewportParams {
    pub session_id: String,
    #[serde(default)]
    pub offset: usize,
    #[serde(default = "default_row_limit")]
    pub limit: usize,
    #[serde(default = "default_max_cell_chars")]
    pub max_message_chars: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventsViewportResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub offset: usize,
    pub stale: bool,
    pub events_meta: EventsMetadata,
    pub active_event_filter: EventFilterSpec,
    pub events: Vec<EventDto>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventsInspectParams {
    pub session_id: String,
    pub view_index: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventsInspectResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub inspection: EventInspection,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventsSetFilterParams {
    pub session_id: String,
    #[serde(flatten)]
    pub filter: EventFilterSpec,
}

#[derive(Debug, Deserialize)]
pub struct EventsAnalyticsParams {
    pub session_id: String,
    #[serde(default)]
    pub options: AnalyticsOptions,
}

#[derive(Debug, Serialize)]
pub struct EventsAnalyticsResult {
    pub source_revision: u64,
    pub view_revision: u64,
    pub events_meta: EventsMetadata,
    pub chart: AnalyticsResult,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventsSetFilterResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub events_meta: EventsMetadata,
    pub active_event_filter: EventFilterSpec,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventsSearchParams {
    pub session_id: String,
    pub query: String,
    #[serde(default)]
    pub mode: EventSearchMode,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default)]
    pub max_matches: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventsSearchResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub total_matches: usize,
    pub truncated: bool,
    pub matches: Vec<EventSearchMatch>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventsJumpSeverityParams {
    pub session_id: String,
    #[serde(default)]
    pub from_view_index: usize,
    #[serde(default = "default_true")]
    pub forward: bool,
    pub severities: Vec<LogSeverity>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventsJumpSeverityResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub found: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub view_index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event_index: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_line: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventsFollowParams {
    pub session_id: String,
    #[serde(default)]
    pub poll_interval_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventsFollowResult {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub events_meta: EventsMetadata,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventsAppendedNotification {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub new_events: usize,
    pub updated_last_event: bool,
    pub total_events: usize,
    pub filtered_events: usize,
    pub rotated_or_truncated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<String>,
    pub counts: SeverityCounts,
}

// --- Raw View RPC DTOs ---

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RawViewportParams {
    pub session_id: String,
    #[serde(default)]
    pub line_offset: usize,
    #[serde(default = "default_row_limit")]
    pub line_limit: usize,
    #[serde(default = "default_max_line_chars")]
    pub max_line_chars: usize,
}

fn default_max_line_chars() -> usize {
    4096
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RawViewportResult {
    pub session_id: String,
    pub source_revision: u64,
    pub total_lines: usize,
    pub line_offset: usize,
    pub stale: bool,
    pub lines: Vec<RawLine>,
}

// --- Notifications ---

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProgressNotification {
    pub request_id: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub stage: String,
    pub current: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiagnosticNotification {
    pub level: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<JsonValue>,
}
