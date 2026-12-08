use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Map as JsonMap, Number as JsonNumber, Value as JsonValue};

use crate::errors::{Result, SpecioError};
use crate::models::tabular::TabularData;
use crate::models::{CellKind, CellValue};
use crate::protocol::types::MAX_MESSAGE_BYTES;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ExportFormat {
    Csv,
    Tsv,
    Json,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExportRequest {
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

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ExportOutcome {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destination: Option<String>,
    pub row_count: usize,
    pub byte_len: usize,
}

pub fn export_selection(
    table: &TabularData,
    view_rows: &[usize],
    req: &ExportRequest,
) -> Result<ExportOutcome> {
    if view_rows.is_empty() {
        return write_or_return(
            String::new(),
            0,
            req.destination.as_deref(),
            table.source().path(),
        );
    }
    if req.row_start > req.row_end || req.row_end >= view_rows.len() {
        return Err(SpecioError::OutOfRange(format!(
            "export row range {}..={} out of bounds (view has {} rows)",
            req.row_start,
            req.row_end,
            view_rows.len()
        )));
    }

    let cols: Vec<usize> = match &req.cols {
        Some(c) if !c.is_empty() => {
            for &idx in c {
                if idx >= table.col_count() {
                    return Err(SpecioError::OutOfRange(format!(
                        "export column index {idx} out of bounds"
                    )));
                }
            }
            c.clone()
        }
        _ => (0..table.col_count()).collect(),
    };

    let selected_records = &view_rows[req.row_start..=req.row_end];
    let rows = table.read_rows(selected_records)?;

    let output = match req.format {
        ExportFormat::Csv => format_delimited(table, &cols, &rows, b',', req.include_header)?,
        ExportFormat::Tsv => format_delimited(table, &cols, &rows, b'\t', req.include_header)?,
        ExportFormat::Json => format_json(table, &cols, &rows)?,
    };

    write_or_return(
        output,
        rows.len(),
        req.destination.as_deref(),
        table.source().path(),
    )
}

fn format_delimited(
    table: &TabularData,
    cols: &[usize],
    rows: &[(crate::models::RowLocation, Vec<CellValue>)],
    delimiter: u8,
    include_header: bool,
) -> Result<String> {
    let mut wtr = csv::WriterBuilder::new()
        .delimiter(delimiter)
        .from_writer(Vec::new());

    if include_header {
        let header: Vec<&str> = cols
            .iter()
            .map(|&c| table.columns()[c].name.as_str())
            .collect();
        wtr.write_record(&header)
            .map_err(|e| SpecioError::Internal(format!("export header write failed: {e}")))?;
    }

    for (_, cells) in rows {
        let fields: Vec<&str> = cols
            .iter()
            .map(|&c| match cells.get(c) {
                Some(cell) => match cell.kind {
                    CellKind::Missing | CellKind::Blank => "",
                    _ => cell.raw.as_str(),
                },
                None => "",
            })
            .collect();
        wtr.write_record(&fields)
            .map_err(|e| SpecioError::Internal(format!("export row write failed: {e}")))?;
    }

    let bytes = wtr
        .into_inner()
        .map_err(|e| SpecioError::Internal(format!("export flush failed: {e}")))?;
    String::from_utf8(bytes)
        .map_err(|e| SpecioError::Internal(format!("export utf-8 conversion failed: {e}")))
}

fn format_json(
    table: &TabularData,
    cols: &[usize],
    rows: &[(crate::models::RowLocation, Vec<CellValue>)],
) -> Result<String> {
    let mut arr = Vec::with_capacity(rows.len());
    for (_, cells) in rows {
        let mut obj = JsonMap::with_capacity(cols.len());
        for &c in cols {
            let key = table.columns()[c].name.clone();
            let val = match cells.get(c) {
                Some(cell) => cell_to_json(cell),
                None => JsonValue::Null,
            };
            obj.insert(key, val);
        }
        arr.push(JsonValue::Object(obj));
    }
    serde_json::to_string_pretty(&arr)
        .map_err(|e| SpecioError::Internal(format!("json export failed: {e}")))
}

fn cell_to_json(cell: &CellValue) -> JsonValue {
    match cell.kind {
        CellKind::Null | CellKind::Missing | CellKind::Blank => JsonValue::Null,
        CellKind::Empty => JsonValue::String(String::new()),
        CellKind::Boolean => JsonValue::Bool(cell.bool_val.unwrap_or(false)),
        CellKind::Integer => match cell.int_val {
            Some(i) => JsonValue::Number(JsonNumber::from(i)),
            None => JsonValue::String(cell.raw.clone()),
        },
        CellKind::Float => cell
            .float_val
            .and_then(JsonNumber::from_f64)
            .map(JsonValue::Number)
            .unwrap_or_else(|| JsonValue::String(cell.raw.clone())),
        _ => JsonValue::String(cell.raw.clone()),
    }
}

fn write_or_return(
    content: String,
    row_count: usize,
    destination: Option<&str>,
    source_path: Option<&Path>,
) -> Result<ExportOutcome> {
    let byte_len = content.len();
    if let Some(dest) = destination {
        if dest.trim().is_empty() {
            return Err(SpecioError::InvalidRequest(
                "export destination path cannot be empty".into(),
            ));
        }
        let dest_path = PathBuf::from(dest);
        // Protect original source file from accidental overwrite.
        if let Some(src) = source_path {
            let same_file = match (fs::canonicalize(src), fs::canonicalize(&dest_path)) {
                (Ok(a), Ok(b)) => a == b,
                _ => src == dest_path.as_path(),
            };
            if same_file {
                return Err(SpecioError::PermissionDenied(
                    "refusing to overwrite the active source file; choose a different export destination".into(),
                ));
            }
        }
        fs::write(&dest_path, content.as_bytes()).map_err(|e| SpecioError::from_io(e, dest))?;
        Ok(ExportOutcome {
            content: None,
            destination: Some(dest.to_string()),
            row_count,
            byte_len,
        })
    } else {
        // Leave headroom under MAX_MESSAGE_BYTES for RPC envelope.
        let inline_limit = MAX_MESSAGE_BYTES - 64 * 1024;
        if byte_len > inline_limit {
            return Err(SpecioError::ResourceLimit(format!(
                "inline export ({byte_len} bytes) exceeds RPC transfer limit; export to a file path instead"
            )));
        }
        Ok(ExportOutcome {
            content: Some(content),
            destination: None,
            row_count,
            byte_len,
        })
    }
}
