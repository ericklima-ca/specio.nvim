use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::sync::Arc;

use crate::adapters::delimited::MAX_COLUMNS;
use crate::adapters::json_parser::parse_json_slice;
use crate::errors::{Result, SpecioError};
use crate::models::tree::{JsonNode, JsonNodeKind, TreeDocument};
use crate::models::{
    CellKind, CellValue, ColumnSchema, Diagnostic, InferredType, RowLocation, SourceLocation,
    TableMetadata,
};
use crate::sessions::cancel::CancelToken;
use crate::sources::DataSource;

const SAMPLE_ROWS: usize = 1_000;
const CANCEL_CHECK_INTERVAL: usize = 4_096;
const PROGRESS_REPORT_INTERVAL: usize = 50_000;

/// Projected read-only tabular view over a `TreeDocument` whose root is a non-empty Array of Objects.
#[derive(Debug, Clone)]
pub struct JsonArrayTable {
    pub tree: Arc<TreeDocument>,
    pub columns: Vec<ColumnSchema>,
    pub key_to_col: HashMap<String, usize>,
    pub sampled_rows: usize,
}

impl JsonArrayTable {
    /// Attempt to project `tree` into a table if root is a non-empty Array where at least one element is an Object
    /// and all elements are Objects (homogeneous/semi-homogeneous array of objects).
    pub fn try_from_tree(tree: Arc<TreeDocument>) -> Option<Self> {
        let root = tree.nodes.first()?;
        if root.kind != JsonNodeKind::Array || root.children.is_empty() {
            return None;
        }

        // Require all elements to be Objects so we never project arbitrary arrays of primitives as fake tables.
        let all_objects = root
            .children
            .iter()
            .all(|&cid| tree.nodes[cid].kind == JsonNodeKind::Object);
        if !all_objects {
            return None;
        }

        let mut col_names: Vec<String> = Vec::new();
        let mut key_to_col: HashMap<String, usize> = HashMap::new();
        let mut type_acc: Vec<ColTypeTracker> = Vec::new();
        let mut widths: Vec<usize> = Vec::new();

        let sample_count = root.children.len().min(SAMPLE_ROWS);
        for &row_nid in &root.children[..sample_count] {
            let row_node = &tree.nodes[row_nid];
            let mut present = vec![false; col_names.len()];

            for &field_nid in &row_node.children {
                let field_node = &tree.nodes[field_nid];
                let Some(ref k) = field_node.key else {
                    continue;
                };
                let col_idx = if let Some(&idx) = key_to_col.get(k) {
                    idx
                } else {
                    if col_names.len() >= MAX_COLUMNS {
                        continue;
                    }
                    let idx = col_names.len();
                    col_names.push(k.clone());
                    key_to_col.insert(k.clone(), idx);
                    type_acc.push(ColTypeTracker::default());
                    widths.push(k.chars().count().max(4));
                    present.push(false);
                    idx
                };
                present[col_idx] = true;
                let cell = json_node_to_cell(&tree, field_nid);
                type_acc[col_idx].observe(&cell);
                let w = cell_sample_width(&cell);
                if w > widths[col_idx] {
                    widths[col_idx] = w;
                }
            }
            for (idx, was_present) in present.into_iter().enumerate() {
                if !was_present {
                    type_acc[idx].nullable = true;
                }
            }
        }

        if col_names.is_empty() {
            return None;
        }

        let columns: Vec<ColumnSchema> = col_names
            .into_iter()
            .enumerate()
            .map(|(idx, name)| ColumnSchema {
                index: idx,
                original_name: name.clone(),
                name,
                inferred_type: type_acc[idx].finalize(),
                suggested_width: widths[idx].clamp(6, 40),
                nullable: type_acc[idx].nullable,
            })
            .collect();

        Some(Self {
            tree,
            columns,
            key_to_col,
            sampled_rows: sample_count,
        })
    }

    pub fn row_count(&self) -> usize {
        self.tree.nodes[0].children.len()
    }

    pub fn col_count(&self) -> usize {
        self.columns.len()
    }

    pub fn metadata(&self, filtered_rows: usize) -> TableMetadata {
        TableMetadata {
            total_rows: self.row_count(),
            filtered_rows,
            total_cols: self.col_count(),
            columns: self.columns.clone(),
            delimiter: "json".to_string(),
            has_header: true,
            had_bom: false,
            sampled_rows: self.sampled_rows,
            ragged_rows: 0,
        }
    }

    pub fn row_location(&self, record_index: usize) -> Option<RowLocation> {
        let &row_nid = self.tree.nodes[0].children.get(record_index)?;
        let node = &self.tree.nodes[row_nid];
        Some(RowLocation {
            byte_offset: node.byte_offset,
            byte_len: 0,
            line: node.source_line,
            record_index: record_index as u64,
        })
    }

    pub fn source_location(&self, record_index: usize) -> Option<SourceLocation> {
        let loc = self.row_location(record_index)?;
        Some(SourceLocation {
            path: self
                .tree
                .source
                .path()
                .map(|p| p.to_string_lossy().to_string()),
            line: loc.line,
            byte_offset: loc.byte_offset,
        })
    }

    pub fn read_row(&self, record_index: usize) -> Result<Vec<CellValue>> {
        let &row_nid = self.tree.nodes[0]
            .children
            .get(record_index)
            .ok_or_else(|| SpecioError::OutOfRange(format!("row {record_index} out of range")))?;
        let row_node = &self.tree.nodes[row_nid];
        let mut cells = vec![CellValue::missing(); self.columns.len()];

        for &field_nid in &row_node.children {
            let field_node = &self.tree.nodes[field_nid];
            if let Some(ref k) = field_node.key {
                if let Some(&col_idx) = self.key_to_col.get(k) {
                    cells[col_idx] = json_node_to_cell(&self.tree, field_nid);
                }
            }
        }
        Ok(cells)
    }

    pub fn read_cell(&self, record_index: usize, col_index: usize) -> Result<CellValue> {
        let &row_nid = self.tree.nodes[0]
            .children
            .get(record_index)
            .ok_or_else(|| SpecioError::OutOfRange(format!("row {record_index} out of range")))?;
        let col_name = self
            .columns
            .get(col_index)
            .ok_or_else(|| SpecioError::OutOfRange(format!("column {col_index} out of range")))?
            .name
            .as_str();
        let row_node = &self.tree.nodes[row_nid];
        for &field_nid in &row_node.children {
            let field_node = &self.tree.nodes[field_nid];
            if field_node.key.as_deref() == Some(col_name) {
                return Ok(json_node_to_cell(&self.tree, field_nid));
            }
        }
        Ok(CellValue::missing())
    }
}

/// Byte-offset indexed JSON Lines (`.jsonl` / `.ndjson`) dataset with malformed record isolation.
#[derive(Debug, Clone)]
pub struct JsonlTable {
    pub source: DataSource,
    pub columns: Vec<ColumnSchema>,
    pub key_to_col: HashMap<String, usize>,
    pub records: Vec<JsonlRecordIndex>,
    pub diagnostics: Vec<Diagnostic>,
    pub sampled_rows: usize,
    pub malformed_count: usize,
    pub had_bom: bool,
    pub has_value_col: bool,
    pub has_error_col: bool,
}

#[derive(Debug, Clone, Copy)]
pub struct JsonlRecordIndex {
    pub byte_offset: u64,
    pub byte_len: u64,
    pub line: u64,
    pub record_index: u64,
}

impl JsonlTable {
    pub fn open<F>(source: DataSource, cancel: &CancelToken, mut on_progress: F) -> Result<Self>
    where
        F: FnMut(u64, Option<u64>, &str),
    {
        let reader = source.open_reader()?;
        let mut buf_reader = BufReader::with_capacity(64 * 1024, reader);
        let total_size = source.size_bytes();

        let mut records = Vec::new();
        let mut diagnostics = Vec::new();
        let mut col_names: Vec<String> = Vec::new();
        let mut key_to_col: HashMap<String, usize> = HashMap::new();
        let mut type_acc: Vec<ColTypeTracker> = Vec::new();
        let mut widths: Vec<usize> = Vec::new();

        let mut line_buf = Vec::new();
        let mut cursor_byte: u64 = 0;
        let mut line_num: u64 = 0;
        let mut sampled_rows = 0usize;
        let mut malformed_count = 0usize;
        let mut had_bom = false;
        let mut has_value_col = false;
        let mut has_error_col = false;

        loop {
            if records.len().is_multiple_of(CANCEL_CHECK_INTERVAL) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }

            line_buf.clear();
            let n = buf_reader
                .read_until(b'\n', &mut line_buf)
                .map_err(|e| SpecioError::from_io(e, source.name()))?;
            if n == 0 {
                break;
            }
            line_num += 1;

            let mut slice_start = 0usize;
            if line_num == 1 && line_buf.starts_with(b"\xef\xbb\xbf") {
                had_bom = true;
                slice_start = 3;
            }

            let mut slice_end = n;
            while slice_end > slice_start
                && (line_buf[slice_end - 1] == b'\n' || line_buf[slice_end - 1] == b'\r')
            {
                slice_end -= 1;
            }

            let content = &line_buf[slice_start..slice_end];
            let rec_byte_offset = cursor_byte + slice_start as u64;
            let rec_byte_len = (slice_end - slice_start) as u64;
            cursor_byte += n as u64;

            // Skip blank whitespace-only lines cleanly
            if content.iter().all(|b| b.is_ascii_whitespace()) {
                continue;
            }

            let rec_index = records.len() as u64;
            records.push(JsonlRecordIndex {
                byte_offset: rec_byte_offset,
                byte_len: rec_byte_len,
                line: line_num,
                record_index: rec_index,
            });

            if sampled_rows < SAMPLE_ROWS {
                sampled_rows += 1;
                match parse_json_slice(content, rec_byte_offset, line_num, cancel) {
                    Ok(arena) => {
                        let dummy_tree = TreeDocument {
                            source: source.clone(),
                            root_label: format!("record[{rec_index}]"),
                            nodes: arena.nodes,
                            max_depth: arena.max_depth,
                            duplicate_key_count: arena.duplicate_key_count,
                            precision_warning_count: arena.precision_warning_count,
                            diagnostics: Vec::new(),
                        };
                        if dummy_tree.nodes[0].kind == JsonNodeKind::Object {
                            let mut present = vec![false; col_names.len()];
                            for &field_nid in &dummy_tree.nodes[0].children {
                                let field_node = &dummy_tree.nodes[field_nid];
                                let Some(ref k) = field_node.key else {
                                    continue;
                                };
                                let col_idx = ensure_col(
                                    k,
                                    &mut col_names,
                                    &mut key_to_col,
                                    &mut type_acc,
                                    &mut widths,
                                    &mut present,
                                );
                                if let Some(ci) = col_idx {
                                    present[ci] = true;
                                    let cell = json_node_to_cell(&dummy_tree, field_nid);
                                    type_acc[ci].observe(&cell);
                                    widths[ci] = widths[ci].max(cell_sample_width(&cell));
                                }
                            }
                            for (idx, p) in present.into_iter().enumerate() {
                                if !p {
                                    type_acc[idx].nullable = true;
                                }
                            }
                        } else {
                            has_value_col = true;
                            let mut present = vec![false; col_names.len()];
                            if let Some(ci) = ensure_col(
                                "_value",
                                &mut col_names,
                                &mut key_to_col,
                                &mut type_acc,
                                &mut widths,
                                &mut present,
                            ) {
                                let cell = json_node_to_cell(&dummy_tree, 0);
                                type_acc[ci].observe(&cell);
                                widths[ci] = widths[ci].max(cell_sample_width(&cell));
                            }
                        }
                    }
                    Err(err) => {
                        malformed_count += 1;
                        has_error_col = true;
                        let mut present = vec![false; col_names.len()];
                        if let Some(ci) = ensure_col(
                            "_error",
                            &mut col_names,
                            &mut key_to_col,
                            &mut type_acc,
                            &mut widths,
                            &mut present,
                        ) {
                            type_acc[ci].seen_string = true;
                            widths[ci] = widths[ci].max(28);
                        }
                        if diagnostics.len() < 10 {
                            diagnostics.push(Diagnostic {
                                level: "warn".to_string(),
                                message: format!(
                                    "Malformed JSONL record on line {line_num}: {err}"
                                ),
                                line: Some(line_num),
                            });
                        }
                    }
                }
            }

            if records.len().is_multiple_of(PROGRESS_REPORT_INTERVAL) {
                on_progress(cursor_byte.min(total_size), Some(total_size), "indexing");
            }
        }

        if malformed_count > 0 {
            diagnostics.insert(
                0,
                Diagnostic {
                    level: "warn".to_string(),
                    message: format!(
                        "{malformed_count} malformed JSONL record(s) found during sampling (isolated in `_error` column; valid records remain accessible)"
                    ),
                    line: None,
                },
            );
        }

        let columns: Vec<ColumnSchema> = col_names
            .into_iter()
            .enumerate()
            .map(|(idx, name)| ColumnSchema {
                index: idx,
                original_name: name.clone(),
                name,
                inferred_type: type_acc[idx].finalize(),
                suggested_width: widths[idx].clamp(6, 40),
                nullable: type_acc[idx].nullable,
            })
            .collect();

        Ok(Self {
            source,
            columns,
            key_to_col,
            records,
            diagnostics,
            sampled_rows,
            malformed_count,
            had_bom,
            has_value_col,
            has_error_col,
        })
    }

    pub fn row_count(&self) -> usize {
        self.records.len()
    }

    pub fn col_count(&self) -> usize {
        self.columns.len()
    }

    pub fn metadata(&self, filtered_rows: usize) -> TableMetadata {
        TableMetadata {
            total_rows: self.row_count(),
            filtered_rows,
            total_cols: self.col_count(),
            columns: self.columns.clone(),
            delimiter: "jsonl".to_string(),
            has_header: true,
            had_bom: self.had_bom,
            sampled_rows: self.sampled_rows,
            ragged_rows: self.malformed_count,
        }
    }

    pub fn row_location(&self, record_index: usize) -> Option<RowLocation> {
        self.records.get(record_index).map(|r| RowLocation {
            byte_offset: r.byte_offset,
            byte_len: r.byte_len,
            line: r.line,
            record_index: r.record_index,
        })
    }

    pub fn source_location(&self, record_index: usize) -> Option<SourceLocation> {
        self.records.get(record_index).map(|r| SourceLocation {
            path: self.source.path().map(|p| p.to_string_lossy().to_string()),
            line: r.line,
            byte_offset: r.byte_offset,
        })
    }

    fn read_raw_record_bytes(
        &self,
        reader: &mut crate::sources::SourceReader,
        rec: JsonlRecordIndex,
    ) -> Result<Vec<u8>> {
        if rec.byte_len > 16 * 1024 * 1024 {
            return Err(SpecioError::ResourceLimit(format!(
                "JSONL record on line {} exceeds 16 MiB line limit",
                rec.line
            )));
        }
        reader
            .seek(SeekFrom::Start(rec.byte_offset))
            .map_err(|e| SpecioError::from_io(e, self.source.name()))?;
        let mut buf = vec![0u8; rec.byte_len as usize];
        reader
            .read_exact(&mut buf)
            .map_err(|e| SpecioError::from_io(e, self.source.name()))?;
        Ok(buf)
    }

    pub fn read_row(&self, record_index: usize) -> Result<Vec<CellValue>> {
        let rec = self.records.get(record_index).copied().ok_or_else(|| {
            SpecioError::OutOfRange(format!("record {record_index} out of range"))
        })?;
        let mut reader = self.source.open_reader()?;
        let raw = self.read_raw_record_bytes(&mut reader, rec)?;
        Ok(self.parse_record_to_cells(rec, &raw))
    }

    pub fn read_rows(
        &self,
        record_indices: &[usize],
    ) -> Result<Vec<(RowLocation, Vec<CellValue>)>> {
        if record_indices.is_empty() {
            return Ok(Vec::new());
        }
        let mut reader = self.source.open_reader()?;
        let mut out = Vec::with_capacity(record_indices.len());
        for &idx in record_indices {
            let rec = self
                .records
                .get(idx)
                .copied()
                .ok_or_else(|| SpecioError::OutOfRange(format!("record {idx} out of range")))?;
            let raw = self.read_raw_record_bytes(&mut reader, rec)?;
            let cells = self.parse_record_to_cells(rec, &raw);
            let loc = RowLocation {
                byte_offset: rec.byte_offset,
                byte_len: rec.byte_len,
                line: rec.line,
                record_index: rec.record_index,
            };
            out.push((loc, cells));
        }
        Ok(out)
    }

    /// Build a standalone interactive `TreeDocument` for a single JSONL record (even if malformed!).
    pub fn record_as_tree(
        &self,
        record_index: usize,
        cancel: &CancelToken,
    ) -> Result<TreeDocument> {
        let rec = self.records.get(record_index).copied().ok_or_else(|| {
            SpecioError::OutOfRange(format!("record {record_index} out of range"))
        })?;
        let mut reader = self.source.open_reader()?;
        let raw = self.read_raw_record_bytes(&mut reader, rec)?;
        let root_label = format!("record[{}] (line {})", record_index + 1, rec.line);

        match parse_json_slice(&raw, rec.byte_offset, rec.line, cancel) {
            Ok(arena) => Ok(TreeDocument {
                source: self.source.clone(),
                root_label,
                nodes: arena.nodes,
                max_depth: arena.max_depth,
                duplicate_key_count: arena.duplicate_key_count,
                precision_warning_count: arena.precision_warning_count,
                diagnostics: arena.diagnostics,
            }),
            Err(err) => {
                let lossy = String::from_utf8_lossy(&raw).into_owned();
                let node = JsonNode {
                    id: 0,
                    parent: None,
                    key: None,
                    index_in_parent: 0,
                    kind: JsonNodeKind::Invalid,
                    raw: lossy,
                    int_val: None,
                    float_val: None,
                    bool_val: None,
                    children: Vec::new(),
                    source_line: rec.line,
                    byte_offset: rec.byte_offset,
                    duplicate_key: false,
                    precision_warning: false,
                    diagnostic: Some(err.to_string()),
                };
                Ok(TreeDocument {
                    source: self.source.clone(),
                    root_label,
                    nodes: vec![node],
                    max_depth: 0,
                    duplicate_key_count: 0,
                    precision_warning_count: 0,
                    diagnostics: vec![Diagnostic {
                        level: "error".to_string(),
                        message: format!("Malformed JSONL record on line {}: {err}", rec.line),
                        line: Some(rec.line),
                    }],
                })
            }
        }
    }

    pub fn parse_record_to_cells(&self, rec: JsonlRecordIndex, raw: &[u8]) -> Vec<CellValue> {
        let mut cells = vec![CellValue::missing(); self.columns.len()];
        let no_cancel = CancelToken::new();

        match parse_json_slice(raw, rec.byte_offset, rec.line, &no_cancel) {
            Ok(arena) => {
                let dummy_tree = TreeDocument {
                    source: self.source.clone(),
                    root_label: String::new(),
                    nodes: arena.nodes,
                    max_depth: arena.max_depth,
                    duplicate_key_count: arena.duplicate_key_count,
                    precision_warning_count: arena.precision_warning_count,
                    diagnostics: Vec::new(),
                };
                if dummy_tree.nodes[0].kind == JsonNodeKind::Object {
                    for &field_nid in &dummy_tree.nodes[0].children {
                        let field_node = &dummy_tree.nodes[field_nid];
                        if let Some(ref k) = field_node.key {
                            if let Some(&col_idx) = self.key_to_col.get(k) {
                                cells[col_idx] = json_node_to_cell(&dummy_tree, field_nid);
                            }
                        }
                    }
                } else if let Some(&col_idx) = self.key_to_col.get("_value") {
                    cells[col_idx] = json_node_to_cell(&dummy_tree, 0);
                }
            }
            Err(err) => {
                let lossy = String::from_utf8_lossy(raw).into_owned();
                let invalid = CellValue::invalid(lossy, err.to_string());
                if let Some(&col_idx) = self.key_to_col.get("_error") {
                    cells[col_idx] = invalid;
                } else if !cells.is_empty() {
                    cells[0] = invalid;
                }
            }
        }
        cells
    }
}

pub fn json_node_to_cell(tree: &TreeDocument, node_id: usize) -> CellValue {
    let node = &tree.nodes[node_id];
    match node.kind {
        JsonNodeKind::Null => CellValue::null("null".to_string()),
        JsonNodeKind::Boolean => {
            CellValue::boolean(node.raw.clone(), node.bool_val.unwrap_or(false))
        }
        JsonNodeKind::Integer => match node.int_val {
            Some(iv) => CellValue::integer(node.raw.clone(), iv),
            None => CellValue::string(node.raw.clone()),
        },
        JsonNodeKind::Float => match node.float_val {
            Some(fv) => CellValue::float(node.raw.clone(), fv),
            None => CellValue::string(node.raw.clone()),
        },
        JsonNodeKind::String => {
            if node.raw.is_empty() {
                CellValue::empty()
            } else {
                CellValue::string(node.raw.clone())
            }
        }
        JsonNodeKind::Object => {
            let (compact, _) = tree.render_subtree_json(node_id, false, 4096);
            CellValue {
                kind: CellKind::Json,
                raw: compact,
                int_val: None,
                float_val: None,
                bool_val: None,
                diagnostic: None,
            }
        }
        JsonNodeKind::Array => {
            let (compact, _) = tree.render_subtree_json(node_id, false, 4096);
            CellValue {
                kind: CellKind::Json,
                raw: compact,
                int_val: None,
                float_val: None,
                bool_val: None,
                diagnostic: None,
            }
        }
        JsonNodeKind::Invalid => CellValue::invalid(
            node.raw.clone(),
            node.diagnostic
                .clone()
                .unwrap_or_else(|| "Invalid JSON".into()),
        ),
    }
}

fn ensure_col(
    name: &str,
    col_names: &mut Vec<String>,
    key_to_col: &mut HashMap<String, usize>,
    type_acc: &mut Vec<ColTypeTracker>,
    widths: &mut Vec<usize>,
    present: &mut Vec<bool>,
) -> Option<usize> {
    if let Some(&idx) = key_to_col.get(name) {
        return Some(idx);
    }
    if col_names.len() >= MAX_COLUMNS {
        return None;
    }
    let idx = col_names.len();
    col_names.push(name.to_string());
    key_to_col.insert(name.to_string(), idx);
    type_acc.push(ColTypeTracker::default());
    widths.push(name.chars().count().max(4));
    present.push(false);
    Some(idx)
}

fn cell_sample_width(c: &CellValue) -> usize {
    match c.kind {
        CellKind::Null => 4,
        CellKind::Empty | CellKind::Missing | CellKind::Blank => 0,
        _ => c.raw.chars().count().min(40),
    }
}

#[derive(Debug, Clone, Default)]
struct ColTypeTracker {
    seen_int: bool,
    seen_float: bool,
    seen_bool: bool,
    seen_string: bool,
    nullable: bool,
}

impl ColTypeTracker {
    fn observe(&mut self, cell: &CellValue) {
        match cell.kind {
            CellKind::Integer => self.seen_int = true,
            CellKind::Float => self.seen_float = true,
            CellKind::Boolean => self.seen_bool = true,
            CellKind::Null | CellKind::Missing | CellKind::Blank | CellKind::Empty => {
                self.nullable = true
            }
            _ => self.seen_string = true,
        }
    }

    fn finalize(&self) -> InferredType {
        let numeric = self.seen_int || self.seen_float;
        let cats = (numeric as u8) + (self.seen_bool as u8) + (self.seen_string as u8);
        if cats == 0 {
            return InferredType::Null;
        }
        if cats > 1 {
            return InferredType::Mixed;
        }
        if self.seen_float {
            InferredType::Float
        } else if self.seen_int {
            InferredType::Integer
        } else if self.seen_bool {
            InferredType::Boolean
        } else {
            InferredType::String
        }
    }
}
