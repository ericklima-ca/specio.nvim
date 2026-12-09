pub mod delimited;
pub mod json_parser;
pub mod json_tabular;
pub mod logs;
pub mod xlsx;
pub mod xlsx_guard;
pub mod xlsx_layout;

use crate::errors::{Result, SpecioError};
use crate::sources::DataSource;

/// Detect supported format from explicit hint or file extension.
pub fn resolve_format(explicit: Option<&str>, source: &DataSource) -> Result<String> {
    if let Some(fmt) = explicit {
        let lower = fmt.to_ascii_lowercase();
        if lower != "auto" && !lower.is_empty() {
            return validate_supported_format(&lower);
        }
    }

    match source.extension_lower().as_deref() {
        Some("csv") => Ok("csv".to_string()),
        Some("tsv") | Some("tab") => Ok("tsv".to_string()),
        Some("json") => Ok("json".to_string()),
        Some("jsonl") | Some("ndjson") => Ok("jsonl".to_string()),
        Some("xlsx") => Ok("xlsx".to_string()),
        Some("log") => Ok("log".to_string()),
        Some(ext @ ("xls" | "xlsb" | "xlsm" | "ods")) => Err(SpecioError::UnsupportedFormat(
            format!("legacy or macro spreadsheet format '.{ext}' is not supported; convert to .xlsx"),
        )),
        Some(ext) => Err(SpecioError::UnsupportedFormat(format!(
            "unsupported file extension '.{ext}' (supported: csv, tsv, json, jsonl, ndjson, xlsx, log)"
        ))),
        None => Ok(detect_buffer_format(source)),
    }
}

fn validate_supported_format(fmt: &str) -> Result<String> {
    match fmt {
        "csv" | "tsv" | "json" | "jsonl" | "xlsx" | "log" => Ok(fmt.to_string()),
        "ndjson" => Ok("jsonl".to_string()),
        other => Err(SpecioError::UnsupportedFormat(format!(
            "format '{other}' is not supported yet (currently supported: csv, tsv, json, jsonl, xlsx, log)"
        ))),
    }
}

/// Lightweight heuristic for unnamed Neovim buffers without a file extension.
fn detect_buffer_format(source: &DataSource) -> String {
    let Ok(mut reader) = source.open_reader() else {
        return "csv".to_string();
    };
    let mut head = vec![0u8; 4096];
    let n = std::io::Read::read(&mut reader, &mut head).unwrap_or(0);
    head.truncate(n);
    let mut slice = head.as_slice();
    if slice.starts_with(b"\xef\xbb\xbf") {
        slice = &slice[3..];
    }
    let trimmed = slice.trim_ascii_start();
    if trimmed.starts_with(b"{") || trimmed.starts_with(b"[") {
        let text = String::from_utf8_lossy(trimmed);
        let mut lines = text.lines().map(str::trim).filter(|l| !l.is_empty());
        if let (Some(l1), Some(l2)) = (lines.next(), lines.next()) {
            if l1.starts_with('{') && l1.ends_with('}') && l2.starts_with('{') {
                return "jsonl".to_string();
            }
        }
        return "json".to_string();
    }
    "csv".to_string()
}
