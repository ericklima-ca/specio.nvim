use std::sync::Arc;
use std::time::Duration;

use rmpv::Value;
use tracing::{debug, info, warn};

use crate::errors::{Result, SpecioError};
use crate::models::tree::TreeSearchQuery;
use crate::models::workbook::WorkbookSearchQuery;
use crate::models::{sanitize_multiline, InspectedCell};
use crate::operations::export::{export_selection, ExportRequest};
use crate::operations::filter::FilterSpec;
use crate::operations::search::{search_table, SearchQuery};
use crate::protocol::types::{
    CancelParams, CancelResult, Capabilities, CapabilitiesResult, EventsAnalyticsParams,
    EventsAnalyticsResult, EventsAppendedNotification, EventsFollowParams, EventsFollowResult,
    EventsInspectParams, EventsInspectResult, EventsJumpSeverityParams, EventsJumpSeverityResult,
    EventsSearchParams, EventsSearchResult, EventsSetFilterParams, EventsSetFilterResult,
    EventsViewportParams, EventsViewportResult, HandshakeParams, HandshakeResult, OkResult,
    ProgressNotification, RawViewportParams, RawViewportResult, SessionCloseResult,
    SessionIdParams, SessionOpenParams, SessionRefreshParams, TableExportParams,
    TableInspectCellParams, TableInspectCellResult, TableSearchParams, TableSearchResult,
    TableSetFiltersParams, TableSetFiltersResult, TableSetSortParams, TableSetSortResult,
    TableViewportParams, TableViewportResult, TreeChildrenParams, TreeChildrenResult,
    TreeExpandRecursiveParams, TreeExpandRecursiveResult, TreeInspectNodeParams,
    TreeInspectNodeResult, TreeSearchParams, TreeSearchResult, TreeSelectRecordParams,
    TreeSelectRecordResult, ViewportRow, WorkbookExportParams, WorkbookInspectCellParams,
    WorkbookInspectCellResult, WorkbookProjectDatasetParams, WorkbookSearchParams,
    WorkbookSearchResult, WorkbookSelectSheetParams, WorkbookSheetLayoutParams,
    WorkbookSheetLayoutResult, WorkbookSheetsResult, WorkbookViewportParams,
    WorkbookViewportResult, CORE_VERSION, MAX_SUPPORTED_VERSION, MIN_SUPPORTED_VERSION,
    PROTOCOL_VERSION,
};
use crate::protocol::{decode_params, encode_response_ok, NotificationSender};
use crate::sessions::cancel::CancelToken;
use crate::sessions::SessionManager;

const MAX_INSPECT_BYTES: usize = 512 * 1024; // 512 KiB per inspected cell display
const MAX_VIEWPORT_ROWS: usize = 2_000;
const MAX_VIEWPORT_COLS: usize = 500;
const MAX_TREE_CHILDREN_LIMIT: usize = 1_000;

pub struct Dispatcher {
    sessions: Arc<SessionManager>,
    notifier: NotificationSender,
}

impl Dispatcher {
    pub fn new(sessions: Arc<SessionManager>, notifier: NotificationSender) -> Self {
        Self { sessions, notifier }
    }

    pub async fn handle_request(
        &self,
        request_id: u64,
        method: &str,
        params: Value,
    ) -> Result<Vec<u8>> {
        debug!(request_id, %method, "dispatching RPC request");

        match method {
            "core.handshake" => {
                let p: HandshakeParams = decode_params(params)?;
                if p.protocol_version < MIN_SUPPORTED_VERSION
                    || p.protocol_version > MAX_SUPPORTED_VERSION
                {
                    return Err(SpecioError::ProtocolMismatch {
                        client: p.protocol_version,
                        min: MIN_SUPPORTED_VERSION,
                        max: MAX_SUPPORTED_VERSION,
                    });
                }
                info!(
                    client = p.client_name.as_deref().unwrap_or("unknown"),
                    client_version = p.client_version.as_deref().unwrap_or("unknown"),
                    protocol_version = p.protocol_version,
                    "handshake accepted"
                );
                let res = HandshakeResult {
                    protocol_version: PROTOCOL_VERSION,
                    min_supported_version: MIN_SUPPORTED_VERSION,
                    max_supported_version: MAX_SUPPORTED_VERSION,
                    core_version: CORE_VERSION.to_string(),
                    capabilities: Capabilities::current(),
                };
                encode_response_ok(request_id, &res)
            }
            "core.capabilities" => {
                let res = CapabilitiesResult {
                    protocol_version: PROTOCOL_VERSION,
                    core_version: CORE_VERSION.to_string(),
                    capabilities: Capabilities::current(),
                };
                encode_response_ok(request_id, &res)
            }
            "core.shutdown" => {
                info!("core.shutdown requested");
                self.sessions.close_all();
                encode_response_ok(request_id, &OkResult { ok: true })
            }
            "operation.cancel" => {
                let p: CancelParams = decode_params(params)?;
                let cancelled = self.sessions.cancel_request(p.request_id);
                encode_response_ok(request_id, &CancelResult { cancelled })
            }
            "session.open" => {
                let p: SessionOpenParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let notifier = self.notifier.clone();
                let cancel = sessions.register_cancel(request_id, None);
                let result = tokio::task::spawn_blocking(move || {
                    let res = sessions.open_session(
                        p.source,
                        p.format,
                        p.options,
                        &cancel,
                        |current, total, stage| {
                            notifier.notify(
                                "operation.progress",
                                &ProgressNotification {
                                    request_id,
                                    session_id: None,
                                    stage: stage.to_string(),
                                    current,
                                    total,
                                    message: None,
                                },
                            );
                        },
                    );
                    sessions.unregister_cancel(request_id);
                    res
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;

                encode_response_ok(request_id, &result)
            }
            "session.metadata" => {
                let p: SessionIdParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let snapshot = state.snapshot();
                encode_response_ok(request_id, &snapshot)
            }
            "session.refresh" => {
                let p: SessionRefreshParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let notifier = self.notifier.clone();
                let sid = p.session_id.clone();
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let result = tokio::task::spawn_blocking(move || {
                    let res = sessions.refresh_session(
                        &sid,
                        p.options,
                        &cancel,
                        |current, total, stage| {
                            notifier.notify(
                                "operation.progress",
                                &ProgressNotification {
                                    request_id,
                                    session_id: Some(sid.clone()),
                                    stage: stage.to_string(),
                                    current,
                                    total,
                                    message: None,
                                },
                            );
                        },
                    );
                    sessions.unregister_cancel(request_id);
                    res
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;

                encode_response_ok(request_id, &result)
            }
            "session.close" => {
                let p: SessionIdParams = decode_params(params)?;
                let closed = self.sessions.close_session(&p.session_id);
                encode_response_ok(request_id, &SessionCloseResult { closed })
            }
            "table.viewport" => {
                let p: TableViewportParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let res = tokio::task::spawn_blocking(move || build_table_viewport(&state, &p))
                    .await
                    .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "table.inspect_cell" => {
                let p: TableInspectCellParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let res = tokio::task::spawn_blocking(move || build_inspect_cell(&state, &p))
                    .await
                    .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "table.set_filters" => {
                let p: TableSetFiltersParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let spec = FilterSpec {
                    combinator: p.combinator,
                    filters: p.filters,
                };
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let snapshot = tokio::task::spawn_blocking(move || {
                    let res = sessions.update_filters(&sid, spec, &cancel);
                    sessions.unregister_cancel(request_id);
                    res
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;

                let table_meta = snapshot
                    .table_meta
                    .ok_or_else(|| SpecioError::CapabilityUnsupported("no table model".into()))?;
                let res = TableSetFiltersResult {
                    session_id: snapshot.session_id,
                    source_revision: snapshot.source_revision,
                    view_revision: snapshot.view_revision,
                    total_rows: table_meta.total_rows,
                    filtered_rows: table_meta.filtered_rows,
                    active_filters: snapshot.active_filters,
                };
                encode_response_ok(request_id, &res)
            }
            "table.set_sort" => {
                let p: TableSetSortParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let sort = p.sort;
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let snapshot = tokio::task::spawn_blocking(move || {
                    let res = sessions.update_sort(&sid, sort, &cancel);
                    sessions.unregister_cancel(request_id);
                    res
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;

                let res = TableSetSortResult {
                    session_id: snapshot.session_id,
                    source_revision: snapshot.source_revision,
                    view_revision: snapshot.view_revision,
                    active_sort: snapshot.active_sort,
                };
                encode_response_ok(request_id, &res)
            }
            "table.search" => {
                let p: TableSearchParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let state = sessions.get_clone(&p.session_id)?;
                let cancel = sessions.register_cancel(request_id, Some(p.session_id.clone()));
                let query = SearchQuery {
                    query: p.query,
                    mode: p.mode,
                    case_sensitive: p.case_sensitive,
                    column: p.column,
                    max_matches: p.max_matches,
                };
                let outcome = tokio::task::spawn_blocking(move || {
                    let table = state.require_table()?;
                    let view_rows = state.all_view_rows();
                    let res = search_table(table, &view_rows, &query, &cancel);
                    sessions.unregister_cancel(request_id);
                    res.map(|o| TableSearchResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        total_matches: o.total_matches,
                        truncated: o.truncated,
                        matches: o.matches,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &outcome)
            }
            "table.export" => {
                let p: TableExportParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let req = ExportRequest {
                    format: p.format,
                    row_start: p.row_start,
                    row_end: p.row_end,
                    cols: p.cols,
                    include_header: p.include_header,
                    destination: p.destination,
                };
                let outcome = tokio::task::spawn_blocking(move || {
                    let table = state.require_table()?;
                    let view_rows = state.all_view_rows();
                    export_selection(table, &view_rows, &req)
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &outcome)
            }
            "tree.children" => {
                let p: TreeChildrenParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let res = tokio::task::spawn_blocking(move || {
                    let tree = state.require_tree()?;
                    let limit = p.limit.clamp(1, MAX_TREE_CHILDREN_LIMIT);
                    let max_chars = p.max_preview_chars.clamp(16, 4096);
                    let page = tree.children_page(p.node_id, p.offset, limit, max_chars)?;
                    let (stale, _) = state.source.check_stale();
                    Ok::<_, SpecioError>(TreeChildrenResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        stale,
                        page,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "tree.expand_recursive" => {
                let p: TreeExpandRecursiveParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let res = tokio::task::spawn_blocking(move || {
                    let tree = state.require_tree()?;
                    let max_chars = p.max_preview_chars.clamp(16, 4096);
                    let batch =
                        tree.expand_recursive(p.node_id, p.max_depth, p.max_nodes, max_chars)?;
                    Ok::<_, SpecioError>(TreeExpandRecursiveResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        root_id: batch.root_id,
                        truncated: batch.truncated,
                        groups: batch.groups,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "tree.inspect_node" => {
                let p: TreeInspectNodeParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let res = tokio::task::spawn_blocking(move || {
                    let tree = state.require_tree()?;
                    let inspection = tree.inspect_node(p.node_id)?;
                    Ok::<_, SpecioError>(TreeInspectNodeResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        inspection,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "tree.search" => {
                let p: TreeSearchParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let state = sessions.get_clone(&p.session_id)?;
                let cancel = sessions.register_cancel(request_id, Some(p.session_id.clone()));
                let query = TreeSearchQuery {
                    query: p.query,
                    mode: p.mode,
                    target: p.target,
                    case_sensitive: p.case_sensitive,
                    max_matches: p.max_matches,
                };
                let res = tokio::task::spawn_blocking(move || {
                    let tree = state.require_tree()?;
                    let outcome = tree.search(&query, &cancel);
                    sessions.unregister_cancel(request_id);
                    outcome.map(|o| TreeSearchResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        total_matches: o.total_matches,
                        truncated: o.truncated,
                        matches: o.matches,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "tree.select_record" => {
                let p: TreeSelectRecordParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let current = sessions.get_clone(&sid)?;
                let target_rec = if let Some(vr) = p.view_row {
                    current.view_row_to_record(vr).ok_or_else(|| {
                        SpecioError::OutOfRange(format!("view row {vr} out of range"))
                    })?
                } else {
                    p.record_index.unwrap_or_default()
                };
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let snap = tokio::task::spawn_blocking(move || {
                    let res = sessions.select_jsonl_record(&sid, target_rec, &cancel);
                    sessions.unregister_cancel(request_id);
                    res
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;

                let res = TreeSelectRecordResult {
                    session_id: snap.session_id,
                    source_revision: snap.source_revision,
                    view_revision: snap.view_revision,
                    jsonl_record_index: snap.jsonl_record_index.unwrap_or(0),
                    jsonl_total_records: snap.jsonl_total_records.unwrap_or(0),
                    tree_meta: snap
                        .tree_meta
                        .ok_or_else(|| SpecioError::Internal("missing tree_meta".into()))?,
                    tree_root: snap
                        .tree_root
                        .ok_or_else(|| SpecioError::Internal("missing tree_root".into()))?,
                };
                encode_response_ok(request_id, &res)
            }
            "workbook.sheets" => {
                let p: SessionIdParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let wb = state.require_workbook()?;
                let res = WorkbookSheetsResult {
                    session_id: state.session_id.clone(),
                    source_revision: state.source_revision,
                    view_revision: state.view_revision,
                    workbook_meta: wb.metadata(),
                };
                encode_response_ok(request_id, &res)
            }
            "workbook.select_sheet" => {
                let p: WorkbookSelectSheetParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let snap = tokio::task::spawn_blocking(move || {
                    let res = sessions.select_workbook_sheet(
                        &sid,
                        p.sheet_index,
                        p.sheet_name.as_deref(),
                        &cancel,
                    );
                    sessions.unregister_cancel(request_id);
                    res
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &snap)
            }
            "workbook.viewport" => {
                let p: WorkbookViewportParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let res = tokio::task::spawn_blocking(move || {
                    let ws = state.require_active_worksheet()?;
                    let row_limit = p.row_limit.min(MAX_VIEWPORT_ROWS);
                    let col_limit = p.col_limit.min(MAX_VIEWPORT_COLS);
                    let max_chars = p.max_cell_chars.clamp(8, 4096);
                    let viewport = if p.abs_row_offset.is_some() || p.abs_col_offset.is_some() {
                        // Tags are short (`pt_BR.UTF-8`); a longer one is ignored.
                        let locale = p
                            .locale
                            .as_deref()
                            .filter(|t| t.len() <= 64)
                            .map(crate::models::numfmt::Locale::parse);
                        ws.viewport_abs(
                            p.abs_row_offset.unwrap_or(0),
                            row_limit,
                            p.abs_col_offset.unwrap_or(0),
                            col_limit,
                            max_chars,
                            locale.as_ref(),
                        )
                    } else {
                        ws.viewport(p.row_offset, row_limit, p.col_offset, col_limit, max_chars)
                    };
                    let (stale, _) = state.source.check_stale();
                    Ok::<_, SpecioError>(WorkbookViewportResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        stale,
                        viewport,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "workbook.sheet_layout" => {
                let p: WorkbookSheetLayoutParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let wb = state.require_workbook()?;
                let index = p.sheet_index.unwrap_or(wb.active_sheet);
                let ws = wb.loaded_sheets.get(&index).cloned().ok_or_else(|| {
                    SpecioError::InvalidRequest(format!(
                        "worksheet {index} is not loaded; select it first"
                    ))
                })?;
                let (hidden_rows, hidden_rows_truncated) = ws.layout.hidden_row_runs();
                let (last_row, last_col) = ws.sheet_extent();
                let res = WorkbookSheetLayoutResult {
                    session_id: state.session_id.clone(),
                    source_revision: state.source_revision,
                    view_revision: state.view_revision,
                    sheet_index: index,
                    sheet_name: ws.name.clone(),
                    layout: ws.layout.clone(),
                    hidden_rows,
                    hidden_rows_truncated,
                    extent_rows: last_row + 1,
                    extent_cols: last_col + 1,
                    default_font_name: ws.styles.default_font_name.clone(),
                    default_font_size: ws.styles.default_font_size,
                    default_fg: ws.styles.default_fg.clone(),
                    style_count: ws.styles.len(),
                    merge_count: ws.merged_regions.len(),
                };
                encode_response_ok(request_id, &res)
            }
            "workbook.inspect_cell" => {
                let p: WorkbookInspectCellParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let res = tokio::task::spawn_blocking(move || {
                    let ws = state.require_active_worksheet()?;
                    let source_path = state.source.path().map(|p| p.to_string_lossy().to_string());
                    let inspection = ws.inspect_cell(p.abs_row, p.abs_col, source_path);
                    Ok::<_, SpecioError>(WorkbookInspectCellResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        inspection,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "workbook.search" => {
                let p: WorkbookSearchParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let state = sessions.get_clone(&p.session_id)?;
                let cancel = sessions.register_cancel(request_id, Some(p.session_id.clone()));
                let query = WorkbookSearchQuery {
                    query: p.query,
                    mode: p.mode,
                    case_sensitive: p.case_sensitive,
                    include_formulas: p.include_formulas,
                    max_matches: p.max_matches,
                };
                let res = tokio::task::spawn_blocking(move || {
                    let ws = state.require_active_worksheet()?;
                    let outcome = ws.search(&query, &cancel);
                    sessions.unregister_cancel(request_id);
                    outcome.map(|o| WorkbookSearchResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        total_matches: o.total_matches,
                        truncated: o.truncated,
                        matches: o.matches,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "workbook.export" => {
                let p: WorkbookExportParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let outcome = tokio::task::spawn_blocking(move || {
                    let ws = state.require_active_worksheet()?;
                    ws.export_range(
                        &state.source,
                        p.format,
                        (p.start_row, p.start_col, p.end_row, p.end_col),
                        p.include_header,
                        p.destination.as_deref(),
                    )
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &outcome)
            }
            "workbook.project_dataset" => {
                let p: WorkbookProjectDatasetParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let snap = tokio::task::spawn_blocking(move || {
                    sessions.project_workbook_dataset(
                        &p.session_id,
                        p.range_ref.as_deref(),
                        p.start_row,
                        p.start_col,
                        p.end_row,
                        p.end_col,
                        p.has_header,
                    )
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &snap)
            }
            "events.viewport" => {
                let p: EventsViewportParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let res = tokio::task::spawn_blocking(move || {
                    let state = sessions.ensure_events(&sid, &cancel);
                    sessions.unregister_cancel(request_id);
                    let state = state?;
                    let ev_arc = state.require_events()?.clone();
                    let stream = ev_arc.read().expect("events read lock poisoned");
                    let limit = p.limit.min(MAX_VIEWPORT_ROWS);
                    let max_chars = p.max_message_chars.clamp(16, 4096);
                    let view_slice = state.event_view_rows.as_deref().map(|v| v.as_slice());
                    let events = stream.viewport(view_slice, p.offset, limit, max_chars)?;
                    let (stale, _) = state.source.check_stale();
                    let events_meta = stream.metadata(
                        state.filtered_event_count(&stream),
                        state.events_following,
                        state.events_paused,
                    );
                    drop(stream);
                    Ok::<_, SpecioError>(EventsViewportResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        offset: p.offset,
                        stale: stale && !state.events_following,
                        events_meta,
                        active_event_filter: state.active_event_filter,
                        events,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "events.analytics" => {
                let p: EventsAnalyticsParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id;
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let res = tokio::task::spawn_blocking(move || {
                    let res = (|| {
                        let state = sessions.ensure_events(&sid, &cancel)?;
                        let stream = state
                            .require_events()?
                            .read()
                            .expect("events read lock poisoned");
                        let indices = state.event_view_rows.as_deref().map(Vec::as_slice);
                        let chart = stream.analytics(
                            p.options,
                            &state.active_event_filter,
                            indices,
                            &cancel,
                        )?;
                        Ok::<_, SpecioError>(EventsAnalyticsResult {
                            source_revision: state.source_revision,
                            view_revision: state.view_revision,
                            events_meta: stream.metadata(
                                state.filtered_event_count(&stream),
                                state.events_following,
                                state.events_paused,
                            ),
                            chart,
                        })
                    })();
                    sessions.unregister_cancel(request_id);
                    res
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "events.inspect" => {
                let p: EventsInspectParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let res = tokio::task::spawn_blocking(move || {
                    let state = sessions.ensure_events(&sid, &cancel);
                    sessions.unregister_cancel(request_id);
                    let state = state?;
                    let ev_arc = state.require_events()?.clone();
                    let stream = ev_arc.read().expect("events read lock poisoned");
                    let event_idx = state
                        .event_view_to_index(&stream, p.view_index)
                        .ok_or_else(|| {
                            SpecioError::OutOfRange(format!(
                                "event view index {} out of range",
                                p.view_index
                            ))
                        })?;
                    let inspection = stream.inspect_event(p.view_index, event_idx)?;
                    drop(stream);
                    Ok::<_, SpecioError>(EventsInspectResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        inspection,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "events.set_filter" => {
                let p: EventsSetFilterParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let spec = p.filter;
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let snap = tokio::task::spawn_blocking(move || {
                    let res = sessions.update_event_filter(&sid, spec, &cancel);
                    sessions.unregister_cancel(request_id);
                    res
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;

                let events_meta = snap
                    .events_meta
                    .ok_or_else(|| SpecioError::Internal("missing events_meta".into()))?;
                let res = EventsSetFilterResult {
                    session_id: snap.session_id,
                    source_revision: snap.source_revision,
                    view_revision: snap.view_revision,
                    events_meta,
                    active_event_filter: snap.active_event_filter,
                };
                encode_response_ok(request_id, &res)
            }
            "events.search" => {
                let p: EventsSearchParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let res = tokio::task::spawn_blocking(move || {
                    let ensured = sessions.ensure_events(&sid, &cancel);
                    let state = match ensured {
                        Ok(s) => s,
                        Err(e) => {
                            sessions.unregister_cancel(request_id);
                            return Err(e);
                        }
                    };
                    let ev_arc = state.require_events()?.clone();
                    let stream = ev_arc.read().expect("events read lock poisoned");
                    let view_slice = state.event_view_rows.as_deref().map(|v| v.as_slice());
                    let outcome = stream.search(
                        view_slice,
                        &p.query,
                        p.mode,
                        p.case_sensitive,
                        p.max_matches,
                        &cancel,
                    );
                    drop(stream);
                    sessions.unregister_cancel(request_id);
                    outcome.map(|o| EventsSearchResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        total_matches: o.total_matches,
                        truncated: o.truncated,
                        matches: o.matches,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "events.jump_severity" => {
                let p: EventsJumpSeverityParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let res = tokio::task::spawn_blocking(move || {
                    let state = sessions.ensure_events(&sid, &cancel);
                    sessions.unregister_cancel(request_id);
                    let state = state?;
                    let ev_arc = state.require_events()?.clone();
                    let stream = ev_arc.read().expect("events read lock poisoned");
                    let view_slice = state.event_view_rows.as_deref().map(|v| v.as_slice());
                    let found_view = stream.find_severity(
                        view_slice,
                        p.from_view_index,
                        p.forward,
                        &p.severities,
                    );
                    let (event_index, start_line) = if let Some(vi) = found_view {
                        let ei = state.event_view_to_index(&stream, vi);
                        let entry = ei.and_then(|i| stream.entries.get(i));
                        (entry.map(|e| e.event_index), entry.map(|e| e.start_line))
                    } else {
                        (None, None)
                    };
                    drop(stream);
                    Ok::<_, SpecioError>(EventsJumpSeverityResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        view_revision: state.view_revision,
                        found: found_view.is_some(),
                        view_index: found_view,
                        event_index,
                        start_line,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            "events.follow" | "events.resume" => {
                let is_resume = method == "events.resume";
                let p: EventsFollowParams = decode_params(params)?;
                let sessions = self.sessions.clone();
                let sid = p.session_id.clone();
                let poll_ms = p.poll_interval_ms.unwrap_or(150).clamp(50, 5_000);
                let cancel = sessions.register_cancel(request_id, Some(sid.clone()));
                let (snap, follow_token) = tokio::task::spawn_blocking(move || {
                    let started = sessions.start_events_follow(&sid, &cancel);
                    sessions.unregister_cancel(request_id);
                    let (mut snap, token) = started?;
                    if is_resume {
                        // Ingest any events appended while paused before returning.
                        if let Ok(Some(_)) = sessions.poll_events_tick(&sid, &token) {
                            if let Ok(fresh) = sessions.get_clone(&sid) {
                                snap = fresh.snapshot();
                            }
                        }
                    }
                    Ok::<_, SpecioError>((snap, token))
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;

                spawn_follow_poller(
                    self.sessions.clone(),
                    self.notifier.clone(),
                    snap.session_id.clone(),
                    follow_token,
                    Duration::from_millis(poll_ms),
                );

                let events_meta = snap
                    .events_meta
                    .ok_or_else(|| SpecioError::Internal("missing events_meta".into()))?;
                let res = EventsFollowResult {
                    session_id: snap.session_id,
                    source_revision: snap.source_revision,
                    view_revision: snap.view_revision,
                    events_meta,
                };
                encode_response_ok(request_id, &res)
            }
            "events.pause" => {
                let p: SessionIdParams = decode_params(params)?;
                let snap = self.sessions.pause_events_follow(&p.session_id)?;
                let events_meta = snap
                    .events_meta
                    .ok_or_else(|| SpecioError::CapabilityUnsupported("no event stream".into()))?;
                let res = EventsFollowResult {
                    session_id: snap.session_id,
                    source_revision: snap.source_revision,
                    view_revision: snap.view_revision,
                    events_meta,
                };
                encode_response_ok(request_id, &res)
            }
            "events.stop" => {
                let p: SessionIdParams = decode_params(params)?;
                let snap = self.sessions.stop_events_follow(&p.session_id)?;
                let events_meta = snap
                    .events_meta
                    .ok_or_else(|| SpecioError::CapabilityUnsupported("no event stream".into()))?;
                let res = EventsFollowResult {
                    session_id: snap.session_id,
                    source_revision: snap.source_revision,
                    view_revision: snap.view_revision,
                    events_meta,
                };
                encode_response_ok(request_id, &res)
            }
            "raw.viewport" => {
                let p: RawViewportParams = decode_params(params)?;
                let state = self.sessions.get_clone(&p.session_id)?;
                let res = tokio::task::spawn_blocking(move || {
                    let limit = p.line_limit.min(MAX_VIEWPORT_ROWS);
                    let max_chars = p.max_line_chars.clamp(32, 32_768);
                    let (total_lines, lines) =
                        state
                            .source
                            .read_raw_lines(p.line_offset, limit, max_chars)?;
                    let (stale, _) = state.source.check_stale();
                    Ok::<_, SpecioError>(RawViewportResult {
                        session_id: state.session_id,
                        source_revision: state.source_revision,
                        total_lines,
                        line_offset: p.line_offset,
                        stale,
                        lines,
                    })
                })
                .await
                .map_err(|e| SpecioError::Internal(format!("worker join error: {e}")))??;
                encode_response_ok(request_id, &res)
            }
            _ => Err(SpecioError::MethodNotFound(method.to_string())),
        }
    }

    pub async fn handle_notification(&self, method: &str, params: Value) {
        debug!(%method, "received RPC notification");
        if method == "operation.cancel" {
            match decode_params::<CancelParams>(params) {
                Ok(p) => {
                    self.sessions.cancel_request(p.request_id);
                }
                Err(err) => {
                    warn!(error = %err, "invalid operation.cancel notification");
                }
            }
        }
    }
}

fn build_table_viewport(
    state: &crate::sessions::SessionState,
    params: &TableViewportParams,
) -> Result<TableViewportResult> {
    let table = state.require_table()?;
    let row_limit = params.row_limit.min(MAX_VIEWPORT_ROWS);
    let col_limit = params.col_limit.min(MAX_VIEWPORT_COLS);
    let max_cell_chars = params.max_cell_chars.clamp(8, 4096);

    let total_cols = table.col_count();
    let col_offset = params.col_offset.min(total_cols);
    let col_end = col_offset.saturating_add(col_limit).min(total_cols);

    let columns = table.columns()[col_offset..col_end].to_vec();
    let record_indices = state.record_slice(params.row_offset, row_limit);
    let fetched = table.read_rows(&record_indices)?;

    let mut rows = Vec::with_capacity(fetched.len());
    for (idx, (loc, full_cells)) in fetched.into_iter().enumerate() {
        let slice_cells = full_cells[col_offset..col_end]
            .iter()
            .map(|c| c.to_viewport_cell(max_cell_chars))
            .collect();
        rows.push(ViewportRow {
            view_index: params.row_offset + idx,
            record_index: loc.record_index,
            source_line: loc.line,
            cells: slice_cells,
        });
    }

    let (stale, _) = state.source.check_stale();

    Ok(TableViewportResult {
        session_id: state.session_id.clone(),
        source_revision: state.source_revision,
        view_revision: state.view_revision,
        total_rows: table.row_count(),
        filtered_rows: state.filtered_row_count(),
        total_cols,
        row_offset: params.row_offset,
        col_offset,
        stale,
        columns,
        rows,
    })
}

fn build_inspect_cell(
    state: &crate::sessions::SessionState,
    params: &TableInspectCellParams,
) -> Result<TableInspectCellResult> {
    let table = state.require_table()?;
    if params.col_index >= table.col_count() {
        return Err(SpecioError::OutOfRange(format!(
            "column index {} out of range",
            params.col_index
        )));
    }
    let rec_idx = state.view_row_to_record(params.view_row).ok_or_else(|| {
        SpecioError::OutOfRange(format!("view row {} out of range", params.view_row))
    })?;
    let row = table.read_row(rec_idx)?;
    let cell = row
        .get(params.col_index)
        .ok_or_else(|| SpecioError::OutOfRange("column cell missing".into()))?;
    let col_schema = &table.columns()[params.col_index];
    let source = table
        .source_location(rec_idx)
        .ok_or_else(|| SpecioError::Internal("source location missing".into()))?;

    let byte_len = cell.raw.len();
    let (display, truncated) = sanitize_multiline(&cell.raw, MAX_INSPECT_BYTES);
    let raw_bounded = if byte_len <= MAX_INSPECT_BYTES {
        cell.raw.clone()
    } else {
        let mut cut = MAX_INSPECT_BYTES;
        while cut > 0 && !cell.raw.is_char_boundary(cut) {
            cut -= 1;
        }
        cell.raw[..cut].to_string()
    };

    Ok(TableInspectCellResult {
        session_id: state.session_id.clone(),
        source_revision: state.source_revision,
        view_revision: state.view_revision,
        view_row: params.view_row,
        record_index: rec_idx as u64,
        col_index: params.col_index,
        column_name: col_schema.name.clone(),
        column_type: col_schema.inferred_type,
        cell: InspectedCell {
            kind: cell.kind,
            display,
            raw: raw_bounded,
            truncated,
            byte_len,
            diagnostic: cell.diagnostic.clone(),
        },
        source,
    })
}

fn spawn_follow_poller(
    sessions: Arc<SessionManager>,
    notifier: NotificationSender,
    session_id: String,
    token: CancelToken,
    period: Duration,
) {
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(period);
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        // Consume immediate tick 0 so the first poll happens after `period`.
        interval.tick().await;

        loop {
            interval.tick().await;
            if token.is_cancelled() {
                break;
            }
            let s = sessions.clone();
            let sid = session_id.clone();
            let tok = token.clone();
            let outcome = tokio::task::spawn_blocking(move || s.poll_events_tick(&sid, &tok)).await;
            if token.is_cancelled() {
                break;
            }
            match outcome {
                Ok(Ok(Some(tick))) => {
                    notifier.notify(
                        "events.appended",
                        &EventsAppendedNotification {
                            session_id: tick.session_id,
                            source_revision: tick.source_revision,
                            view_revision: tick.view_revision,
                            new_events: tick.new_events,
                            updated_last_event: tick.updated_last_event,
                            total_events: tick.total_events,
                            filtered_events: tick.filtered_events,
                            rotated_or_truncated: tick.rotated_or_truncated,
                            notice: tick.notice,
                            counts: tick.counts,
                        },
                    );
                }
                Ok(Ok(None)) => {}
                Ok(Err(SpecioError::Cancelled)) => break,
                Ok(Err(err)) => {
                    warn!(session = %session_id, error = %err, "events follow poll error");
                }
                Err(err) => {
                    warn!(session = %session_id, error = %err, "events follow join error");
                    break;
                }
            }
        }
        debug!(session = %session_id, "events follow poller stopped");
    });
}
