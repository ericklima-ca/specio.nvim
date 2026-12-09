pub mod events;
pub mod numfmt;
pub mod presentation;
pub mod tabular;
pub mod tree;
pub mod workbook;

use serde::{Deserialize, Serialize};

/// Semantic cell value kind, explicitly distinguishing Empty, Null, Missing, Zero, False, Blank, Invalid.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum CellKind {
    String,
    Integer,
    Float,
    Boolean,
    Date,
    DateTime,
    Null,
    Empty,
    Missing,
    Blank,
    Invalid,
    Json,
}

/// Column-level inferred type computed from bounded sampling.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum InferredType {
    String,
    Integer,
    Float,
    Boolean,
    Date,
    DateTime,
    Mixed,
    Null,
}

impl InferredType {
    pub fn is_numeric(self) -> bool {
        matches!(self, Self::Integer | Self::Float)
    }
}

/// Full typed cell representation used internally by adapters and operations.
#[derive(Debug, Clone, PartialEq)]
pub struct CellValue {
    pub kind: CellKind,
    /// Original field text preserved for lossless inspection, copy, and reversible parsing.
    pub raw: String,
    pub int_val: Option<i64>,
    pub float_val: Option<f64>,
    pub bool_val: Option<bool>,
    pub diagnostic: Option<String>,
}

impl CellValue {
    pub fn string(raw: String) -> Self {
        Self {
            kind: CellKind::String,
            raw,
            int_val: None,
            float_val: None,
            bool_val: None,
            diagnostic: None,
        }
    }

    pub fn integer(raw: String, value: i64) -> Self {
        Self {
            kind: CellKind::Integer,
            raw,
            int_val: Some(value),
            float_val: Some(value as f64),
            bool_val: None,
            diagnostic: None,
        }
    }

    pub fn float(raw: String, value: f64) -> Self {
        Self {
            kind: CellKind::Float,
            raw,
            int_val: None,
            float_val: Some(value),
            bool_val: None,
            diagnostic: None,
        }
    }

    pub fn boolean(raw: String, value: bool) -> Self {
        Self {
            kind: CellKind::Boolean,
            raw,
            int_val: None,
            float_val: None,
            bool_val: Some(value),
            diagnostic: None,
        }
    }

    pub fn date(raw: String) -> Self {
        Self {
            kind: CellKind::Date,
            raw,
            int_val: None,
            float_val: None,
            bool_val: None,
            diagnostic: None,
        }
    }

    pub fn datetime(raw: String) -> Self {
        Self {
            kind: CellKind::DateTime,
            raw,
            int_val: None,
            float_val: None,
            bool_val: None,
            diagnostic: None,
        }
    }

    pub fn null(raw: String) -> Self {
        Self {
            kind: CellKind::Null,
            raw,
            int_val: None,
            float_val: None,
            bool_val: None,
            diagnostic: None,
        }
    }

    pub fn empty() -> Self {
        Self {
            kind: CellKind::Empty,
            raw: String::new(),
            int_val: None,
            float_val: None,
            bool_val: None,
            diagnostic: None,
        }
    }

    pub fn missing() -> Self {
        Self {
            kind: CellKind::Missing,
            raw: String::new(),
            int_val: None,
            float_val: None,
            bool_val: None,
            diagnostic: None,
        }
    }

    pub fn invalid(lossy_raw: String, diagnostic: String) -> Self {
        Self {
            kind: CellKind::Invalid,
            raw: lossy_raw,
            int_val: None,
            float_val: None,
            bool_val: None,
            diagnostic: Some(diagnostic),
        }
    }

    pub fn is_null_like(&self) -> bool {
        matches!(
            self.kind,
            CellKind::Null | CellKind::Missing | CellKind::Blank
        )
    }

    pub fn as_f64(&self) -> Option<f64> {
        self.float_val.or_else(|| self.int_val.map(|v| v as f64))
    }

    /// Render wire representation for a viewport cell (truncated and terminal-sanitized).
    pub fn to_viewport_cell(&self, max_chars: usize) -> ViewportCell {
        match self.kind {
            CellKind::Null => ViewportCell {
                kind: self.kind,
                display: "null".to_string(),
                truncated: false,
            },
            CellKind::Empty => ViewportCell {
                kind: self.kind,
                display: String::new(),
                truncated: false,
            },
            CellKind::Missing => ViewportCell {
                kind: self.kind,
                display: String::new(),
                truncated: false,
            },
            CellKind::Blank => ViewportCell {
                kind: self.kind,
                display: String::new(),
                truncated: false,
            },
            _ => {
                let (display, truncated) = sanitize_single_line(&self.raw, max_chars);
                ViewportCell {
                    kind: self.kind,
                    display,
                    truncated,
                }
            }
        }
    }
}

/// Compact cell DTO transferred in `table.viewport` responses.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ViewportCell {
    pub kind: CellKind,
    pub display: String,
    pub truncated: bool,
}

/// Detailed cell DTO returned by `table.inspect_cell`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct InspectedCell {
    pub kind: CellKind,
    pub display: String,
    pub raw: String,
    pub truncated: bool,
    pub byte_len: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<String>,
}

/// Metadata for a single column in a Tabular model.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ColumnSchema {
    pub index: usize,
    pub name: String,
    pub original_name: String,
    pub inferred_type: InferredType,
    pub suggested_width: usize,
    pub nullable: bool,
}

/// Byte and line location of a logical record in its original source.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RowLocation {
    pub byte_offset: u64,
    pub byte_len: u64,
    /// 1-based line number matching Neovim buffers.
    pub line: u64,
    /// 0-based logical record index in the dataset.
    pub record_index: u64,
}

/// Source coordinate returned in cell/node inspection responses.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SourceLocation {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// 1-based line number.
    pub line: u64,
    /// 0-based byte offset.
    pub byte_offset: u64,
}

/// Non-fatal parse/schema diagnostic surfaced to the user.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Diagnostic {
    pub level: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<u64>,
}

/// Metadata describing a tabular model returned in `session.open` / `session.metadata`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TableMetadata {
    pub total_rows: usize,
    pub filtered_rows: usize,
    pub total_cols: usize,
    pub columns: Vec<ColumnSchema>,
    pub delimiter: String,
    pub has_header: bool,
    pub had_bom: bool,
    pub sampled_rows: usize,
    pub ragged_rows: usize,
}

/// Strip ANSI escape sequences (CSI/OSC) and replace unsafe control / BiDi characters
/// so untrusted data can never inject terminal escape codes into Neovim.
pub fn strip_ansi_and_controls(input: &str, preserve_newlines: bool) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();

    while let Some(ch) = chars.next() {
        if ch == '\x1b' {
            // Skip ANSI CSI (`ESC [ ... final`) or OSC (`ESC ] ... BEL/ST`) sequences.
            match chars.peek().copied() {
                Some('[') => {
                    chars.next();
                    for c in chars.by_ref() {
                        if ('@'..='~').contains(&c) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    chars.next();
                    while let Some(c) = chars.next() {
                        if c == '\x07' {
                            break;
                        }
                        if c == '\x1b' && chars.peek() == Some(&'\\') {
                            chars.next();
                            break;
                        }
                    }
                }
                Some(_) => {
                    chars.next();
                }
                None => {}
            }
            continue;
        }

        match ch {
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    chars.next();
                }
                if preserve_newlines {
                    out.push('\n');
                } else {
                    out.push('↵');
                }
            }
            '\n' => {
                if preserve_newlines {
                    out.push('\n');
                } else {
                    out.push('↵');
                }
            }
            '\t' => {
                if preserve_newlines {
                    out.push_str("    ");
                } else {
                    out.push(' ');
                }
            }
            // Strip C0, DEL, C1 controls, and Unicode bidirectional override controls.
            '\x00'..='\x1f'
            | '\x7f'..='\u{009f}'
            | '\u{200e}'
            | '\u{200f}'
            | '\u{202a}'..='\u{202e}'
            | '\u{2066}'..='\u{2069}' => {}
            other => out.push(other),
        }
    }

    out
}

/// Sanitize a value for single-line table display, truncating cleanly at `max_chars`.
pub fn sanitize_single_line(input: &str, max_chars: usize) -> (String, bool) {
    let clean = strip_ansi_and_controls(input, false);
    if max_chars == 0 {
        return (String::new(), !clean.is_empty());
    }
    let mut char_iter = clean.char_indices();
    if let Some((byte_idx, _)) = char_iter.nth(max_chars) {
        (clean[..byte_idx].to_string(), true)
    } else {
        (clean, false)
    }
}

/// Sanitize a value for multiline inspector display, bounded by `max_bytes`.
pub fn sanitize_multiline(input: &str, max_bytes: usize) -> (String, bool) {
    let clean = strip_ansi_and_controls(input, true);
    if clean.len() <= max_bytes {
        return (clean, false);
    }
    let mut cut = max_bytes;
    while cut > 0 && !clean.is_char_boundary(cut) {
        cut -= 1;
    }
    (clean[..cut].to_string(), true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips_ansi_escapes_and_bidi_controls() {
        let malicious = "\x1b[31mRED\x1b[0m\u{202e}spoof\nline2\tcol";
        let (single, trunc) = sanitize_single_line(malicious, 100);
        assert!(!trunc);
        assert_eq!(single, "REDspoof↵line2 col");

        let (multi, trunc2) = sanitize_multiline(malicious, 100);
        assert!(!trunc2);
        assert_eq!(multi, "REDspoof\nline2    col");
    }

    #[test]
    fn truncates_multibyte_utf8_safely() {
        let text = "héllo 🌍 world";
        let (s, truncated) = sanitize_single_line(text, 7);
        assert!(truncated);
        assert_eq!(s, "héllo 🌍");
    }
}
