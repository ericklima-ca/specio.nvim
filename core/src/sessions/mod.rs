pub mod cancel;

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};

use serde::{Deserialize, Serialize};

use crate::adapters::delimited::{DelimitedOptions, DelimitedTable};
use crate::adapters::json_parser::parse_json_document;
use crate::adapters::json_tabular::{JsonArrayTable, JsonlTable};
use crate::adapters::logs::EventStream;
use crate::adapters::resolve_format;
use crate::adapters::xlsx::{load_xlsx_worksheet, open_xlsx_workbook};
use crate::errors::{Result, SpecioError};
use crate::models::events::{EventFilterSpec, EventsMetadata, SeverityCounts};
use crate::models::tabular::TabularData;
use crate::models::tree::{TreeDocument, TreeMetadata, TreeNodeDto};
use crate::models::workbook::{
    parse_range_ref, WorkbookDocument, WorkbookMetadata, WorksheetData, WorksheetTable,
};
use crate::models::{Diagnostic, TableMetadata};
use crate::operations::filter::{apply_filters, FilterSpec};
use crate::operations::sort::{apply_sort, SortKey};
use crate::sessions::cancel::{CancelRegistry, CancelToken};
use crate::sources::{DataSource, SourceInfo, SourceSpec};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SessionSnapshot {
    pub session_id: String,
    pub name: String,
    pub format: String,
    pub default_view: String,
    pub available_views: Vec<String>,
    pub capabilities: Vec<String>,
    pub source_revision: u64,
    pub view_revision: u64,
    pub source_info: SourceInfo,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub table_meta: Option<TableMetadata>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_meta: Option<TreeMetadata>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_root: Option<TreeNodeDto>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workbook_meta: Option<WorkbookMetadata>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub events_meta: Option<EventsMetadata>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub jsonl_record_index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub jsonl_total_records: Option<usize>,
    pub active_filters: FilterSpec,
    pub active_sort: Vec<SortKey>,
    #[serde(default)]
    pub active_event_filter: EventFilterSpec,
    pub diagnostics: Vec<Diagnostic>,
}

/// Summary returned by a single live-follow tick when new events or rotation occur.
#[derive(Debug, Clone)]
pub struct EventsTickOutcome {
    pub session_id: String,
    pub source_revision: u64,
    pub view_revision: u64,
    pub new_events: usize,
    pub updated_last_event: bool,
    pub total_events: usize,
    pub filtered_events: usize,
    pub rotated_or_truncated: bool,
    pub notice: Option<String>,
    pub counts: SeverityCounts,
}

#[derive(Debug, Clone)]
pub struct SessionState {
    pub session_id: String,
    pub format: String,
    pub options: DelimitedOptions,
    pub source: DataSource,
    pub source_revision: u64,
    pub view_revision: u64,
    pub table: Option<Arc<TabularData>>,
    pub tree: Option<Arc<TreeDocument>>,
    pub workbook: Option<WorkbookDocument>,
    pub events: Option<Arc<RwLock<EventStream>>>,
    event_mutation: Arc<Mutex<()>>,
    pub jsonl_record_index: Option<usize>,
    pub active_filters: FilterSpec,
    pub active_sort: Vec<SortKey>,
    /// `None` means identity order `0..table.row_count()` (zero extra RAM).
    pub view_rows: Option<Arc<Vec<usize>>>,
    pub active_event_filter: EventFilterSpec,
    /// `None` means identity order `0..events.event_count()`.
    pub event_view_rows: Option<Arc<Vec<usize>>>,
    pub events_following: bool,
    pub events_paused: bool,
    pub follow_cancel: Option<CancelToken>,
}

impl SessionState {
    pub fn require_table(&self) -> Result<&Arc<TabularData>> {
        self.table.as_ref().ok_or_else(|| {
            SpecioError::CapabilityUnsupported(format!(
                "format '{}' does not have an active table projection (for workbooks, enter Dataset mode with `d`)",
                self.format
            ))
        })
    }

    pub fn require_tree(&self) -> Result<&Arc<TreeDocument>> {
        self.tree.as_ref().ok_or_else(|| {
            SpecioError::CapabilityUnsupported(format!(
                "format '{}' does not support tree visualization",
                self.format
            ))
        })
    }

    pub fn require_workbook(&self) -> Result<&WorkbookDocument> {
        self.workbook.as_ref().ok_or_else(|| {
            SpecioError::CapabilityUnsupported(format!(
                "format '{}' does not support workbook visualization",
                self.format
            ))
        })
    }

    pub fn require_active_worksheet(&self) -> Result<Arc<WorksheetData>> {
        let wb = self.require_workbook()?;
        wb.active_worksheet().ok_or_else(|| {
            SpecioError::Internal("active worksheet is not loaded in workbook session".into())
        })
    }

    pub fn require_events(&self) -> Result<&Arc<RwLock<EventStream>>> {
        self.events.as_ref().ok_or_else(|| {
            SpecioError::CapabilityUnsupported(format!(
                "format '{}' does not support event stream visualization",
                self.format
            ))
        })
    }

    pub fn filtered_event_count(&self, stream: &EventStream) -> usize {
        match &self.event_view_rows {
            Some(rows) => rows.len(),
            None => stream.event_count(),
        }
    }

    pub fn event_view_to_index(&self, stream: &EventStream, view_index: usize) -> Option<usize> {
        match &self.event_view_rows {
            Some(rows) => rows.get(view_index).copied(),
            None => {
                if view_index < stream.event_count() {
                    Some(view_index)
                } else {
                    None
                }
            }
        }
    }

    pub fn events_metadata(&self) -> Option<EventsMetadata> {
        let lock = self.events.as_ref()?;
        let stream = lock.read().expect("events read lock poisoned");
        Some(stream.metadata(
            self.filtered_event_count(&stream),
            self.events_following,
            self.events_paused,
        ))
    }

    pub fn filtered_row_count(&self) -> usize {
        let Some(ref table) = self.table else {
            return 0;
        };
        match &self.view_rows {
            Some(rows) => rows.len(),
            None => table.row_count(),
        }
    }

    pub fn view_row_to_record(&self, view_row: usize) -> Option<usize> {
        let table = self.table.as_ref()?;
        match &self.view_rows {
            Some(rows) => rows.get(view_row).copied(),
            None => {
                if view_row < table.row_count() {
                    Some(view_row)
                } else {
                    None
                }
            }
        }
    }

    pub fn record_slice(&self, start: usize, limit: usize) -> Vec<usize> {
        let total = self.filtered_row_count();
        if start >= total || limit == 0 {
            return Vec::new();
        }
        let end = start.saturating_add(limit).min(total);
        match &self.view_rows {
            Some(rows) => rows[start..end].to_vec(),
            None => (start..end).collect(),
        }
    }

    pub fn all_view_rows(&self) -> Vec<usize> {
        let Some(ref table) = self.table else {
            return Vec::new();
        };
        match &self.view_rows {
            Some(rows) => (**rows).clone(),
            None => (0..table.row_count()).collect(),
        }
    }

    pub fn snapshot(&self) -> SessionSnapshot {
        let mut available_views = Vec::new();
        let mut capabilities = Vec::new();

        let default_view = match self.format.as_str() {
            "json" => "tree",
            "xlsx" => "workbook",
            "log" => "events",
            _ => "table",
        };

        if self.format == "log" {
            available_views.extend([
                "events".to_string(),
                "analytics".to_string(),
                "raw".to_string(),
            ]);
            capabilities.extend([
                "events".to_string(),
                "analytics".to_string(),
                "filter".to_string(),
                "search".to_string(),
                "raw".to_string(),
                "source_location".to_string(),
            ]);
            if matches!(self.source, DataSource::File { .. }) {
                capabilities.push("follow".to_string());
            }
        } else if self.format == "xlsx" {
            if self.workbook.is_some() {
                available_views.push("workbook".to_string());
                capabilities.extend([
                    "workbook".to_string(),
                    "search".to_string(),
                    "export".to_string(),
                    "dataset_mode".to_string(),
                ]);
            }
            if self.table.is_some() {
                available_views.push("table".to_string());
                capabilities.extend([
                    "table".to_string(),
                    "filter".to_string(),
                    "sort".to_string(),
                ]);
            }
        } else if self.format == "json" {
            capabilities.extend(["raw".to_string(), "source_location".to_string()]);
            if self.tree.is_some() {
                available_views.push("tree".to_string());
                capabilities.push("tree".to_string());
            }
            if self.table.is_some() {
                available_views.push("table".to_string());
                capabilities.extend([
                    "table".to_string(),
                    "filter".to_string(),
                    "sort".to_string(),
                    "search".to_string(),
                    "export".to_string(),
                ]);
            }
            available_views.push("raw".to_string());
        } else {
            capabilities.extend(["raw".to_string(), "source_location".to_string()]);
            if self.table.is_some() {
                available_views.push("table".to_string());
                capabilities.extend([
                    "table".to_string(),
                    "filter".to_string(),
                    "sort".to_string(),
                    "search".to_string(),
                    "export".to_string(),
                ]);
            }
            if self.tree.is_some() {
                available_views.push("tree".to_string());
                capabilities.push("tree".to_string());
            }
            if self.format == "jsonl" {
                available_views.extend(["events".to_string(), "analytics".to_string()]);
                capabilities.extend(["events".to_string(), "analytics".to_string()]);
                if matches!(self.source, DataSource::File { .. }) {
                    capabilities.push("follow".to_string());
                }
            }
            available_views.push("raw".to_string());
        }

        let mut diagnostics = Vec::new();
        if let Some(ref wb) = self.workbook {
            diagnostics.extend(wb.diagnostics.iter().cloned());
        } else if let Some(ref table) = self.table {
            diagnostics.extend(table.diagnostics().iter().cloned());
        } else if let Some(ref tree) = self.tree {
            diagnostics.extend(tree.diagnostics.iter().cloned());
        } else if let Some(ref events) = self.events {
            let guard = events.read().expect("events read lock poisoned");
            diagnostics.extend(guard.diagnostics.iter().cloned());
        }

        let tree_meta = self.tree.as_ref().map(|t| t.metadata());
        let tree_root = self.tree.as_ref().and_then(|t| t.node_dto(0, 128).ok());
        let workbook_meta = self.workbook.as_ref().map(|w| w.metadata());
        let events_meta = self.events_metadata();
        let jsonl_total_records = match self.table.as_deref() {
            Some(TabularData::Jsonl(j)) => Some(j.row_count()),
            _ => None,
        };

        SessionSnapshot {
            session_id: self.session_id.clone(),
            name: self.source.name().to_string(),
            format: self.format.clone(),
            default_view: default_view.to_string(),
            available_views,
            capabilities,
            source_revision: self.source_revision,
            view_revision: self.view_revision,
            source_info: self.source.info(),
            table_meta: self
                .table
                .as_ref()
                .map(|t| t.metadata(self.filtered_row_count())),
            tree_meta,
            tree_root,
            workbook_meta,
            events_meta,
            jsonl_record_index: self.jsonl_record_index,
            jsonl_total_records,
            active_filters: self.active_filters.clone(),
            active_sort: self.active_sort.clone(),
            active_event_filter: self.active_event_filter.clone(),
            diagnostics,
        }
    }
}

#[derive(Debug, Default)]
pub struct SessionManager {
    next_id: AtomicU64,
    sessions: RwLock<HashMap<String, SessionState>>,
    cancels: CancelRegistry,
}

impl SessionManager {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register_cancel(&self, request_id: u64, session_id: Option<String>) -> CancelToken {
        self.cancels.register(request_id, session_id)
    }

    pub fn unregister_cancel(&self, request_id: u64) {
        self.cancels.unregister(request_id);
    }

    pub fn cancel_request(&self, request_id: u64) -> bool {
        self.cancels.cancel_request(request_id)
    }

    pub fn cancel_all(&self) {
        self.cancels.cancel_all();
    }

    pub fn open_session<F>(
        &self,
        source_spec: SourceSpec,
        format_hint: Option<String>,
        options: DelimitedOptions,
        cancel: &CancelToken,
        on_progress: F,
    ) -> Result<SessionSnapshot>
    where
        F: FnMut(u64, Option<u64>, &str),
    {
        let source = DataSource::from_spec(source_spec)?;
        let format = resolve_format(format_hint.as_deref(), &source)?;
        let loaded = load_models(&source, &format, &options, cancel, on_progress)?;

        let id_num = self.next_id.fetch_add(1, Ordering::Relaxed) + 1;
        let session_id = format!("s-{id_num}");

        let state = SessionState {
            session_id: session_id.clone(),
            format,
            options,
            source,
            source_revision: 1,
            view_revision: 1,
            table: loaded.table,
            tree: loaded.tree,
            workbook: loaded.workbook,
            events: loaded.events,
            event_mutation: Arc::new(Mutex::new(())),
            jsonl_record_index: loaded.jsonl_record_index,
            active_filters: FilterSpec::default(),
            active_sort: Vec::new(),
            view_rows: None,
            active_event_filter: EventFilterSpec::default(),
            event_view_rows: None,
            events_following: false,
            events_paused: false,
            follow_cancel: None,
        };
        let snapshot = state.snapshot();

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        guard.insert(session_id, state);
        Ok(snapshot)
    }

    pub fn get_clone(&self, session_id: &str) -> Result<SessionState> {
        let guard = self.sessions.read().expect("sessions read lock poisoned");
        guard
            .get(session_id)
            .cloned()
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))
    }

    pub fn close_session(&self, session_id: &str) -> bool {
        self.cancels.cancel_session(session_id);
        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        if let Some(removed) = guard.remove(session_id) {
            if let Some(tok) = removed.follow_cancel {
                tok.cancel();
            }
            true
        } else {
            false
        }
    }

    pub fn close_all(&self) {
        self.cancels.cancel_all();
        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        for (_, session) in guard.drain() {
            if let Some(tok) = session.follow_cancel {
                tok.cancel();
            }
        }
    }

    pub fn refresh_session<F>(
        &self,
        session_id: &str,
        override_options: Option<DelimitedOptions>,
        cancel: &CancelToken,
        on_progress: F,
    ) -> Result<SessionSnapshot>
    where
        F: FnMut(u64, Option<u64>, &str),
    {
        let events = self.get_clone(session_id)?.event_mutation;
        let _events = events.lock().expect("event mutation lock poisoned");
        let current = self.get_clone(session_id)?;
        let refreshed_source = current.source.refreshed()?;
        let new_options = override_options.unwrap_or_else(|| current.options.clone());

        let mut loaded = load_models(
            &refreshed_source,
            &current.format,
            &new_options,
            cancel,
            on_progress,
        )?;
        // If a JSONL session had lazily opened an EventStream, reload it too on refresh.
        if loaded.events.is_none() && current.events.is_some() {
            let stream = EventStream::open(refreshed_source.clone(), cancel, |_, _, _| {})?;
            loaded.events = Some(Arc::new(RwLock::new(stream)));
        }

        let mut active_filters = current.active_filters.clone();
        let mut active_sort = current.active_sort.clone();
        let view_rows = if let Some(ref tbl) = loaded.table {
            let col_count = tbl.col_count();
            active_filters.filters.retain(|f| f.column < col_count);
            active_sort.retain(|s| s.column < col_count);
            recompute_view_rows(tbl, &active_filters, &active_sort, cancel)?
        } else {
            active_filters = FilterSpec::default();
            active_sort.clear();
            None
        };

        let event_view_rows = if let Some(ref ev_arc) = loaded.events {
            let ev = ev_arc.read().expect("events read lock poisoned");
            ev.apply_filter(&current.active_event_filter, cancel)?
                .map(Arc::new)
        } else {
            None
        };

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        entry.options = new_options;
        entry.source = refreshed_source;
        entry.table = loaded.table;
        entry.tree = loaded.tree;
        entry.workbook = loaded.workbook;
        entry.events = loaded.events;
        entry.jsonl_record_index = loaded.jsonl_record_index;
        entry.source_revision += 1;
        entry.view_revision += 1;
        entry.active_filters = active_filters;
        entry.active_sort = active_sort;
        entry.view_rows = view_rows;
        entry.event_view_rows = event_view_rows;

        Ok(entry.snapshot())
    }

    pub fn update_filters(
        &self,
        session_id: &str,
        filters: FilterSpec,
        cancel: &CancelToken,
    ) -> Result<SessionSnapshot> {
        let current = self.get_clone(session_id)?;
        let table = current.require_table()?;
        let view_rows = recompute_view_rows(table, &filters, &current.active_sort, cancel)?;

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if entry.source_revision != current.source_revision {
            return Err(SpecioError::Cancelled);
        }
        entry.active_filters = filters;
        entry.view_rows = view_rows;
        entry.view_revision += 1;
        Ok(entry.snapshot())
    }

    pub fn update_sort(
        &self,
        session_id: &str,
        sort: Vec<SortKey>,
        cancel: &CancelToken,
    ) -> Result<SessionSnapshot> {
        let current = self.get_clone(session_id)?;
        let table = current.require_table()?;
        let view_rows = if current.active_filters.filters.is_empty() && sort.is_empty() {
            None
        } else {
            let mut base = match &current.view_rows {
                Some(existing) if !current.active_filters.filters.is_empty() => {
                    let mut v = (**existing).clone();
                    v.sort_unstable();
                    v
                }
                _ => (0..table.row_count()).collect(),
            };
            if !sort.is_empty() {
                base = apply_sort(table, &base, &sort, cancel)?;
            }
            Some(Arc::new(base))
        };

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if entry.source_revision != current.source_revision {
            return Err(SpecioError::Cancelled);
        }
        entry.active_sort = sort;
        entry.view_rows = view_rows;
        entry.view_revision += 1;
        Ok(entry.snapshot())
    }

    pub fn select_jsonl_record(
        &self,
        session_id: &str,
        record_index: usize,
        cancel: &CancelToken,
    ) -> Result<SessionSnapshot> {
        let current = self.get_clone(session_id)?;
        let Some(TabularData::Jsonl(ref jsonl)) = current.table.as_deref() else {
            return Err(SpecioError::CapabilityUnsupported(
                "tree.select_record is only supported for JSONL sessions".into(),
            ));
        };
        let tree_doc = Arc::new(jsonl.record_as_tree(record_index, cancel)?);

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if entry.source_revision != current.source_revision {
            return Err(SpecioError::Cancelled);
        }
        entry.tree = Some(tree_doc);
        entry.jsonl_record_index = Some(record_index);
        entry.view_revision += 1;
        Ok(entry.snapshot())
    }

    /// Lazily load and activate a worksheet by 0-based index or exact name.
    pub fn select_workbook_sheet(
        &self,
        session_id: &str,
        sheet_index: Option<usize>,
        sheet_name: Option<&str>,
        cancel: &CancelToken,
    ) -> Result<SessionSnapshot> {
        let current = self.get_clone(session_id)?;
        let wb = current.require_workbook()?;

        let target_idx = if let Some(idx) = sheet_index {
            if idx >= wb.sheet_names.len() {
                return Err(SpecioError::OutOfRange(format!(
                    "worksheet index {idx} out of range (workbook has {} sheets)",
                    wb.sheet_names.len()
                )));
            }
            idx
        } else if let Some(name) = sheet_name {
            wb.sheet_names
                .iter()
                .position(|n| n == name)
                .ok_or_else(|| SpecioError::NotFound(format!("worksheet '{name}' not found")))?
        } else {
            wb.active_sheet
        };

        let target_name = wb.sheet_names[target_idx].clone();
        if !wb.loaded_sheets.contains_key(&target_idx) {
            // Make room first, so the peak while loading stays within the active sheet, the
            // inactive budget and the new sheet.
            let mut guard = self.sessions.write().expect("sessions write lock poisoned");
            if let Some(wb_mut) = guard.get_mut(session_id).and_then(|e| e.workbook.as_mut()) {
                wb_mut.make_room_for_load();
            }
        }
        let newly_loaded = if wb.loaded_sheets.contains_key(&target_idx) {
            None
        } else {
            Some(Arc::new(load_xlsx_worksheet(
                &current.source,
                target_idx,
                &target_name,
                Some(Arc::clone(&wb.styles)),
                cancel,
            )?))
        };

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if entry.source_revision != current.source_revision {
            return Err(SpecioError::Cancelled);
        }
        let wb_mut = entry
            .workbook
            .as_mut()
            .ok_or_else(|| SpecioError::CapabilityUnsupported("session has no workbook".into()))?;
        wb_mut.select_sheet(target_idx, newly_loaded);
        entry.view_revision += 1;
        Ok(entry.snapshot())
    }

    /// Project a worksheet range into a read-only Dataset Mode table (`TabularData::WorksheetRange`)
    /// without altering the workbook or shifting original spreadsheet coordinates.
    #[allow(clippy::too_many_arguments)]
    pub fn project_workbook_dataset(
        &self,
        session_id: &str,
        range_ref: Option<&str>,
        start_row: Option<usize>,
        start_col: Option<usize>,
        end_row: Option<usize>,
        end_col: Option<usize>,
        has_header: Option<bool>,
    ) -> Result<SessionSnapshot> {
        let current = self.get_clone(session_id)?;
        let ws = current.require_active_worksheet()?;
        if ws.is_empty {
            return Err(SpecioError::InvalidRequest(format!(
                "worksheet '{}' is empty; cannot project dataset",
                ws.name
            )));
        }

        let (r1, c1, r2, c2) = if let Some(ref_str) = range_ref {
            parse_range_ref(ref_str).ok_or_else(|| {
                SpecioError::InvalidRequest(format!(
                    "invalid Excel range reference '{ref_str}' (expected e.g. 'B2:E10')"
                ))
            })?
        } else if let (Some(sr), Some(sc), Some(er), Some(ec)) =
            (start_row, start_col, end_row, end_col)
        {
            (sr, sc, er, ec)
        } else {
            (ws.start_row, ws.start_col, ws.end_row, ws.end_col)
        };

        let table =
            WorksheetTable::from_range(current.source.clone(), ws, r1, c1, r2, c2, has_header)?;

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if entry.source_revision != current.source_revision {
            return Err(SpecioError::Cancelled);
        }
        entry.table = Some(Arc::new(TabularData::WorksheetRange(table)));
        entry.active_filters = FilterSpec::default();
        entry.active_sort.clear();
        entry.view_rows = None;
        entry.view_revision += 1;
        Ok(entry.snapshot())
    }

    /// Ensure an `EventStream` is initialized for `.log` or `.jsonl` sessions (lazy for `.jsonl`).
    pub fn ensure_events(&self, session_id: &str, cancel: &CancelToken) -> Result<SessionState> {
        let current = self.get_clone(session_id)?;
        if current.events.is_some() {
            return Ok(current);
        }
        if current.format != "jsonl" && current.format != "log" {
            return Err(SpecioError::CapabilityUnsupported(format!(
                "format '{}' does not support event stream visualization",
                current.format
            )));
        }

        let stream = EventStream::open(current.source.clone(), cancel, |_, _, _| {})?;
        let arc = Arc::new(RwLock::new(stream));

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if entry.source_revision != current.source_revision {
            return Err(SpecioError::Cancelled);
        }
        if entry.events.is_none() {
            entry.events = Some(arc);
        }
        Ok(entry.clone())
    }

    /// Update active severity/text/regex filter for an event stream session.
    pub fn update_event_filter(
        &self,
        session_id: &str,
        spec: EventFilterSpec,
        cancel: &CancelToken,
    ) -> Result<SessionSnapshot> {
        let events = self.get_clone(session_id)?.event_mutation;
        let _events = events.lock().expect("event mutation lock poisoned");
        let current = self.ensure_events(session_id, cancel)?;
        let ev_arc = current.require_events()?;
        let computed = {
            let ev = ev_arc.read().expect("events read lock poisoned");
            ev.apply_filter(&spec, cancel)?.map(Arc::new)
        };

        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if entry.source_revision != current.source_revision {
            return Err(SpecioError::Cancelled);
        }
        entry.active_event_filter = spec;
        entry.event_view_rows = computed;
        entry.view_revision += 1;
        Ok(entry.snapshot())
    }

    /// Enable live follow (or resume from pause) and return a fresh `CancelToken` for the poller.
    pub fn start_events_follow(
        &self,
        session_id: &str,
        cancel: &CancelToken,
    ) -> Result<(SessionSnapshot, CancelToken)> {
        let current = self.ensure_events(session_id, cancel)?;
        if !matches!(current.source, DataSource::File { .. }) {
            return Err(SpecioError::CapabilityUnsupported(
                "live follow requires a file-backed log source".into(),
            ));
        }

        let token = CancelToken::new();
        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if let Some(prev) = entry.follow_cancel.take() {
            prev.cancel();
        }
        entry.events_following = true;
        entry.events_paused = false;
        entry.follow_cancel = Some(token.clone());
        Ok((entry.snapshot(), token))
    }

    /// Pause live follow (keeps `following = true`, sets `paused = true`, stops poller task).
    pub fn pause_events_follow(&self, session_id: &str) -> Result<SessionSnapshot> {
        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if let Some(prev) = entry.follow_cancel.take() {
            prev.cancel();
        }
        entry.events_paused = true;
        Ok(entry.snapshot())
    }

    /// Stop live follow completely.
    pub fn stop_events_follow(&self, session_id: &str) -> Result<SessionSnapshot> {
        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let entry = guard
            .get_mut(session_id)
            .ok_or_else(|| SpecioError::SessionNotFound(session_id.to_string()))?;
        if let Some(prev) = entry.follow_cancel.take() {
            prev.cancel();
        }
        entry.events_following = false;
        entry.events_paused = false;
        Ok(entry.snapshot())
    }

    /// Execute one non-blocking-to-sessions incremental follow poll tick for `session_id`.
    pub fn poll_events_tick(
        &self,
        session_id: &str,
        cancel: &CancelToken,
    ) -> Result<Option<EventsTickOutcome>> {
        let events = match self.get_clone(session_id) {
            Ok(state) => state.event_mutation,
            Err(_) => return Ok(None),
        };
        let _events = events.lock().expect("event mutation lock poisoned");
        let current = match self.get_clone(session_id) {
            Ok(s) => s,
            Err(_) => return Ok(None),
        };
        if !current.events_following || current.events_paused {
            return Ok(None);
        }
        let Some(ev_arc) = current.events.clone() else {
            return Ok(None);
        };
        let filter_spec = current.active_event_filter.clone();

        let (update, old_len, new_len, updated_source, counts, full_recomputed, delta_matched) = {
            let mut ev = ev_arc.write().expect("events write lock poisoned");
            let old_len = ev.event_count();
            let update = ev.poll_append(cancel)?;
            if update.new_events == 0
                && !update.updated_last_event
                && !update.rotated_or_truncated
                && update.notice.is_none()
            {
                return Ok(None);
            }
            let new_len = ev.event_count();
            let updated_source = ev.source.clone();
            let counts = ev.counts.clone();

            let (full_recomputed, delta_matched) = if update.rotated_or_truncated {
                let recomputed = ev.apply_filter(&filter_spec, cancel)?.map(Arc::new);
                (Some(recomputed), None)
            } else if !filter_spec.is_empty() {
                let range_start = if update.updated_last_event {
                    old_len.saturating_sub(1)
                } else {
                    old_len
                };
                let matched = ev.filter_range(range_start, new_len, &filter_spec, cancel)?;
                (None, Some(matched))
            } else {
                (None, None)
            };

            (
                update,
                old_len,
                new_len,
                updated_source,
                counts,
                full_recomputed,
                delta_matched,
            )
        };

        drop(current);
        let mut guard = self.sessions.write().expect("sessions write lock poisoned");
        let Some(entry) = guard.get_mut(session_id) else {
            return Ok(None);
        };
        if !entry.events_following || entry.events_paused {
            return Ok(None);
        }

        entry.source = updated_source;
        if let Some(recomputed) = full_recomputed {
            if entry.active_event_filter == filter_spec {
                entry.event_view_rows = recomputed;
            }
        } else if let Some(delta) = delta_matched {
            if entry.active_event_filter == filter_spec {
                let vec = match entry.event_view_rows.as_mut() {
                    Some(arc_vec) => Arc::make_mut(arc_vec),
                    None => {
                        entry.event_view_rows = Some(Arc::new((0..old_len).collect()));
                        Arc::make_mut(entry.event_view_rows.as_mut().unwrap())
                    }
                };
                if update.updated_last_event {
                    vec.truncate(vec.partition_point(|&idx| idx < old_len.saturating_sub(1)));
                }
                vec.extend(delta);
            }
        } else if entry.active_event_filter.is_empty() {
            entry.event_view_rows = None;
        }

        if update.rotated_or_truncated {
            entry.source_revision += 1;
        }
        entry.view_revision += 1;
        let filtered_events = match &entry.event_view_rows {
            Some(v) => v.len(),
            None => new_len,
        };

        Ok(Some(EventsTickOutcome {
            session_id: entry.session_id.clone(),
            source_revision: entry.source_revision,
            view_revision: entry.view_revision,
            new_events: update.new_events,
            updated_last_event: update.updated_last_event,
            total_events: new_len,
            filtered_events,
            rotated_or_truncated: update.rotated_or_truncated,
            notice: update.notice,
            counts,
        }))
    }
}

struct LoadedModels {
    table: Option<Arc<TabularData>>,
    tree: Option<Arc<TreeDocument>>,
    workbook: Option<WorkbookDocument>,
    events: Option<Arc<RwLock<EventStream>>>,
    jsonl_record_index: Option<usize>,
}

fn load_models<F>(
    source: &DataSource,
    format: &str,
    options: &DelimitedOptions,
    cancel: &CancelToken,
    on_progress: F,
) -> Result<LoadedModels>
where
    F: FnMut(u64, Option<u64>, &str),
{
    match format {
        "csv" | "tsv" => {
            let tbl =
                DelimitedTable::open(source.clone(), Some(format), options, cancel, on_progress)?;
            Ok(LoadedModels {
                table: Some(Arc::new(TabularData::Delimited(tbl))),
                tree: None,
                workbook: None,
                events: None,
                jsonl_record_index: None,
            })
        }
        "json" => {
            let tree = Arc::new(parse_json_document(
                source.clone(),
                "root".to_string(),
                cancel,
            )?);
            let projected_table = JsonArrayTable::try_from_tree(tree.clone())
                .map(|jt| Arc::new(TabularData::JsonArray(jt)));
            Ok(LoadedModels {
                table: projected_table,
                tree: Some(tree),
                workbook: None,
                events: None,
                jsonl_record_index: None,
            })
        }
        "jsonl" => {
            let jsonl = JsonlTable::open(source.clone(), cancel, on_progress)?;
            let (first_tree, first_idx) = if jsonl.row_count() > 0 {
                (Some(Arc::new(jsonl.record_as_tree(0, cancel)?)), Some(0))
            } else {
                (None, None)
            };
            Ok(LoadedModels {
                table: Some(Arc::new(TabularData::Jsonl(jsonl))),
                tree: first_tree,
                workbook: None,
                events: None,
                jsonl_record_index: first_idx,
            })
        }
        "xlsx" => {
            let wb = open_xlsx_workbook(source.clone(), cancel)?;
            Ok(LoadedModels {
                table: None,
                tree: None,
                workbook: Some(wb),
                events: None,
                jsonl_record_index: None,
            })
        }
        "log" => {
            let stream = EventStream::open(source.clone(), cancel, on_progress)?;
            Ok(LoadedModels {
                table: None,
                tree: None,
                workbook: None,
                events: Some(Arc::new(RwLock::new(stream))),
                jsonl_record_index: None,
            })
        }
        other => Err(SpecioError::UnsupportedFormat(format!(
            "unsupported format '{other}'"
        ))),
    }
}

fn recompute_view_rows(
    table: &TabularData,
    filters: &FilterSpec,
    sort: &[SortKey],
    cancel: &CancelToken,
) -> Result<Option<Arc<Vec<usize>>>> {
    if filters.filters.is_empty() && sort.is_empty() {
        return Ok(None);
    }

    let filtered = apply_filters(table, filters, cancel)?;
    let ordered = if sort.is_empty() {
        filtered
    } else {
        apply_sort(table, &filtered, sort, cancel)?
    };
    Ok(Some(Arc::new(ordered)))
}
