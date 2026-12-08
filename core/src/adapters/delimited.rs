use std::collections::HashMap;
use std::io::{BufReader, Read, Seek, SeekFrom};

use csv::{ByteRecord, Position, ReaderBuilder};
use serde::{Deserialize, Serialize};

use crate::errors::{Result, SpecioError};
use crate::models::{
    CellKind, CellValue, ColumnSchema, Diagnostic, InferredType, RowLocation, SourceLocation,
    TableMetadata,
};
use crate::sessions::cancel::CancelToken;
use crate::sources::DataSource;

pub const MAX_COLUMNS: usize = 10_000;
const SAMPLE_ROWS_FOR_SCHEMA: usize = 1_000;
const CANCEL_CHECK_INTERVAL: usize = 4_096;
const PROGRESS_REPORT_INTERVAL: usize = 50_000;
const UTF8_BOM: &[u8] = b"\xef\xbb\xbf";

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DelimitedOptions {
    /// Explicit single-byte delimiter (e.g. ",", "\t", ";", "|"). Auto-detected if None.
    #[serde(default)]
    pub delimiter: Option<String>,
    /// Explicit header override. Auto-detected if None.
    #[serde(default)]
    pub has_header: Option<bool>,
}

/// Indexed, read-only delimited-text (CSV/TSV) table backed by `DataSource`.
/// Only compact `RowLocation` byte offsets are kept in memory; row cells are parsed on demand.
#[derive(Debug, Clone)]
pub struct DelimitedTable {
    pub source: DataSource,
    pub delimiter: u8,
    pub has_header: bool,
    pub had_bom: bool,
    pub columns: Vec<ColumnSchema>,
    pub row_locations: Vec<RowLocation>,
    pub diagnostics: Vec<Diagnostic>,
    pub sampled_rows: usize,
    pub ragged_rows: usize,
}

impl DelimitedTable {
    pub fn open<F>(
        source: DataSource,
        format_hint: Option<&str>,
        options: &DelimitedOptions,
        cancel: &CancelToken,
        mut on_progress: F,
    ) -> Result<Self>
    where
        F: FnMut(u64, Option<u64>, &str),
    {
        let mut reader = source.open_reader()?;

        // Read bounded header snippet (up to 64 KiB) for BOM, delimiter, and header heuristics.
        let mut head_buf = vec![0u8; 64 * 1024];
        let head_len = read_up_to(&mut reader, &mut head_buf)
            .map_err(|err| SpecioError::from_io(err, source.name()))?;
        head_buf.truncate(head_len);

        let had_bom = head_buf.starts_with(UTF8_BOM);
        let start_offset: u64 = if had_bom { 3 } else { 0 };
        let sample_slice = &head_buf[start_offset as usize..];

        let delimiter = resolve_delimiter(
            options.delimiter.as_deref(),
            format_hint,
            &source,
            sample_slice,
        )?;

        // Re-seek right after BOM (if any) and index every record with `csv::Reader`.
        reader
            .seek(SeekFrom::Start(start_offset))
            .map_err(|err| SpecioError::from_io(err, source.name()))?;

        let mut csv_reader = ReaderBuilder::new()
            .delimiter(delimiter)
            .has_headers(false)
            .flexible(true)
            .from_reader(BufReader::with_capacity(64 * 1024, reader));

        let mut diagnostics = Vec::new();
        let mut first_record_raw: Option<(ByteRecord, RowLocation)> = None;
        let mut sample_records: Vec<Vec<CellValue>> = Vec::new();
        let mut all_locations: Vec<RowLocation> = Vec::new();

        let mut byte_record = ByteRecord::new();
        let mut raw_rec_index: u64 = 0;
        let mut max_fields: usize = 0;

        let total_size = source.size_bytes();

        loop {
            if (raw_rec_index as usize).is_multiple_of(CANCEL_CHECK_INTERVAL)
                && cancel.is_cancelled()
            {
                return Err(SpecioError::Cancelled);
            }

            let pos = csv_reader.position().clone();
            let got = csv_reader
                .read_byte_record(&mut byte_record)
                .map_err(|err| SpecioError::ParseError(format!("delimited parse error: {err}")))?;
            if !got {
                break;
            }

            let next_pos = csv_reader.position();
            let abs_byte = start_offset + pos.byte();
            let abs_next = start_offset + next_pos.byte();
            let byte_len = abs_next.saturating_sub(abs_byte);
            let field_count = byte_record.len();

            if field_count > MAX_COLUMNS {
                return Err(SpecioError::ResourceLimit(format!(
                    "row {} has {} columns, exceeding maximum allowed ({MAX_COLUMNS})",
                    pos.line(),
                    field_count
                )));
            }

            max_fields = max_fields.max(field_count);

            let loc = RowLocation {
                byte_offset: abs_byte,
                byte_len,
                line: pos.line(),
                record_index: raw_rec_index,
            };

            if raw_rec_index == 0 {
                first_record_raw = Some((byte_record.clone(), loc));
            } else {
                if sample_records.len() < SAMPLE_ROWS_FOR_SCHEMA {
                    let parsed = parse_record_cells(&byte_record, field_count, None);
                    sample_records.push(parsed);
                }
                all_locations.push(loc);
            }

            raw_rec_index += 1;
            if (raw_rec_index as usize).is_multiple_of(PROGRESS_REPORT_INTERVAL) {
                on_progress(abs_next.min(total_size), Some(total_size), "indexing");
            }
        }

        // Empty file case
        let Some((first_rec, first_loc)) = first_record_raw else {
            return Ok(Self {
                source,
                delimiter,
                has_header: false,
                had_bom,
                columns: Vec::new(),
                row_locations: Vec::new(),
                diagnostics,
                sampled_rows: 0,
                ragged_rows: 0,
            });
        };

        let first_cells = parse_record_cells(&first_rec, first_rec.len(), None);
        let has_header = match options.has_header {
            Some(explicit) => explicit,
            None => detect_header(&first_cells, &sample_records),
        };

        let mut row_locations = if has_header {
            all_locations
        } else {
            // First record is actually data row 0.
            let mut locs = Vec::with_capacity(all_locations.len() + 1);
            locs.push(first_loc);
            locs.extend(all_locations);
            sample_records.insert(0, first_cells.clone());
            if sample_records.len() > SAMPLE_ROWS_FOR_SCHEMA {
                sample_records.truncate(SAMPLE_ROWS_FOR_SCHEMA);
            }
            locs
        };

        // Re-number logical 0-based `record_index` on data rows.
        for (idx, loc) in row_locations.iter_mut().enumerate() {
            loc.record_index = idx as u64;
        }

        // Build column names (handling duplicates & ragged extra columns).
        let raw_header_names: Vec<String> = if has_header {
            let mut names: Vec<String> = (0..first_rec.len())
                .map(|i| {
                    let s = String::from_utf8_lossy(&first_rec[i]).trim().to_string();
                    if s.is_empty() {
                        format!("column_{}", i + 1)
                    } else {
                        s
                    }
                })
                .collect();
            for extra in first_rec.len()..max_fields {
                names.push(format!("extra_{}", extra + 1));
            }
            names
        } else {
            (0..max_fields).map(|i| format!("col_{}", i + 1)).collect()
        };

        let expected_fields = if has_header {
            first_rec.len()
        } else {
            max_fields
        };
        if max_fields > expected_fields {
            diagnostics.push(Diagnostic {
                level: "warn".to_string(),
                message: format!(
                    "Some rows have more fields ({max_fields}) than the header ({expected_fields}); added synthetic extra_* columns"
                ),
                line: None,
            });
        }

        let (dedup_names, dup_count) = deduplicate_headers(&raw_header_names);
        if dup_count > 0 {
            diagnostics.push(Diagnostic {
                level: "info".to_string(),
                message: format!(
                    "Renamed {dup_count} duplicate column header(s) for unambiguous display"
                ),
                line: Some(1),
            });
        }

        // Count ragged rows & infer per-column types + suggested widths from bounded sample.
        let mut ragged_rows = 0usize;
        let mut col_types = vec![ColumnTypeAccumulator::default(); max_fields];
        let mut col_widths: Vec<usize> = dedup_names
            .iter()
            .map(|n| n.chars().count().max(4))
            .collect();

        for row in &sample_records {
            if row.len() != expected_fields {
                ragged_rows += 1;
            }
            for col_idx in 0..max_fields {
                let cell = row.get(col_idx);
                match cell {
                    Some(c) => {
                        col_types[col_idx].observe(c);
                        let display_len = match c.kind {
                            CellKind::Null => 4,
                            CellKind::Empty | CellKind::Missing | CellKind::Blank => 0,
                            _ => c.raw.chars().count().min(48),
                        };
                        if display_len > col_widths[col_idx] {
                            col_widths[col_idx] = display_len;
                        }
                    }
                    None => {
                        col_types[col_idx].nullable = true;
                    }
                }
            }
        }

        if ragged_rows > 0 {
            diagnostics.push(Diagnostic {
                level: "warn".to_string(),
                message: format!(
                    "{ragged_rows} sampled row(s) had inconsistent column counts (missing fields preserved as <missing>)"
                ),
                line: None,
            });
        }

        let columns: Vec<ColumnSchema> = (0..max_fields)
            .map(|idx| ColumnSchema {
                index: idx,
                name: dedup_names[idx].clone(),
                original_name: raw_header_names[idx].clone(),
                inferred_type: col_types[idx].finalize(),
                suggested_width: col_widths[idx].clamp(6, 40),
                nullable: col_types[idx].nullable,
            })
            .collect();

        Ok(Self {
            source,
            delimiter,
            has_header,
            had_bom,
            columns,
            row_locations,
            diagnostics,
            sampled_rows: sample_records.len(),
            ragged_rows,
        })
    }

    pub fn metadata(&self, filtered_rows: usize) -> TableMetadata {
        TableMetadata {
            total_rows: self.row_locations.len(),
            filtered_rows,
            total_cols: self.columns.len(),
            columns: self.columns.clone(),
            delimiter: delimiter_label(self.delimiter),
            has_header: self.has_header,
            had_bom: self.had_bom,
            sampled_rows: self.sampled_rows,
            ragged_rows: self.ragged_rows,
        }
    }

    pub fn row_count(&self) -> usize {
        self.row_locations.len()
    }

    pub fn col_count(&self) -> usize {
        self.columns.len()
    }

    pub fn source_location(&self, record_index: usize) -> Option<SourceLocation> {
        self.row_locations
            .get(record_index)
            .map(|loc| SourceLocation {
                path: self.source.path().map(|p| p.to_string_lossy().to_string()),
                line: loc.line,
                byte_offset: loc.byte_offset,
            })
    }

    /// Read a single logical record by its 0-based `record_index` using direct byte-offset seek.
    pub fn read_row(&self, record_index: usize) -> Result<Vec<CellValue>> {
        let loc = self.row_locations.get(record_index).ok_or_else(|| {
            SpecioError::OutOfRange(format!(
                "record index {record_index} out of range (total {})",
                self.row_locations.len()
            ))
        })?;
        let mut reader = self.source.open_reader()?;
        self.read_row_with_reader(&mut reader, *loc)
    }

    /// Read multiple logical records (in arbitrary order, e.g., after sort/filter) reusing one file handle.
    pub fn read_rows(
        &self,
        record_indices: &[usize],
    ) -> Result<Vec<(RowLocation, Vec<CellValue>)>> {
        if record_indices.is_empty() {
            return Ok(Vec::new());
        }
        let mut reader = self.source.open_reader()?;
        let mut out = Vec::with_capacity(record_indices.len());
        for &rec_idx in record_indices {
            let loc = self.row_locations.get(rec_idx).ok_or_else(|| {
                SpecioError::OutOfRange(format!("record index {rec_idx} out of range"))
            })?;
            let cells = self.read_row_with_reader(&mut reader, *loc)?;
            out.push((*loc, cells));
        }
        Ok(out)
    }

    /// Stream all records sequentially using a single `csv::Reader` (zero per-row reader allocations).
    /// Callers can inspect only the columns they need from `ByteRecord` for high throughput.
    pub fn scan_raw_records<F>(&self, cancel: &CancelToken, mut visit: F) -> Result<()>
    where
        F: FnMut(usize, RowLocation, &ByteRecord) -> Result<bool>,
    {
        if self.row_locations.is_empty() {
            return Ok(());
        }
        let first_offset = self.row_locations[0].byte_offset;
        let mut reader = self.source.open_reader()?;
        reader
            .seek(SeekFrom::Start(first_offset))
            .map_err(|err| SpecioError::from_io(err, self.source.name()))?;

        let mut csv_reader = ReaderBuilder::new()
            .delimiter(self.delimiter)
            .has_headers(false)
            .flexible(true)
            .from_reader(BufReader::with_capacity(64 * 1024, reader));

        let mut byte_record = ByteRecord::new();

        for (rec_idx, &loc) in self.row_locations.iter().enumerate() {
            if rec_idx.is_multiple_of(CANCEL_CHECK_INTERVAL) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            let ok = csv_reader
                .read_byte_record(&mut byte_record)
                .map_err(|err| SpecioError::ParseError(format!("csv read error: {err}")))?;
            if !ok {
                break;
            }
            let keep_going = visit(rec_idx, loc, &byte_record)?;
            if !keep_going {
                break;
            }
        }
        Ok(())
    }

    /// Check quote status for a specific field of a record ONLY when semantically ambiguous
    /// (e.g., distinguishing quoted `"null"` from unquoted `null`).
    pub fn is_field_quoted(&self, loc: RowLocation, col_index: usize) -> bool {
        if loc.byte_len == 0 || loc.byte_len > 4 * 1024 * 1024 {
            return false;
        }
        let Ok(mut reader) = self.source.open_reader() else {
            return false;
        };
        if reader.seek(SeekFrom::Start(loc.byte_offset)).is_err() {
            return false;
        }
        let mut buf = vec![0u8; loc.byte_len as usize];
        let Ok(n) = read_up_to(&mut reader, &mut buf) else {
            return false;
        };
        buf.truncate(n);
        if !buf.contains(&b'"') {
            return false;
        }
        detect_quoted_fields(&buf, self.delimiter)
            .get(col_index)
            .copied()
            .unwrap_or(false)
    }

    /// Parse a single field from a `ByteRecord`, lazily resolving quotes only for ambiguous tokens.
    pub fn parse_field_lazy(
        &self,
        loc: RowLocation,
        record: &ByteRecord,
        col_index: usize,
    ) -> CellValue {
        if col_index >= record.len() {
            return CellValue::missing();
        }
        let raw = &record[col_index];
        let is_quoted = if looks_quote_ambiguous(raw) {
            self.is_field_quoted(loc, col_index)
        } else {
            false
        };
        parse_cell_bytes(raw, is_quoted)
    }

    fn read_row_with_reader(
        &self,
        reader: &mut crate::sources::SourceReader,
        loc: RowLocation,
    ) -> Result<Vec<CellValue>> {
        // Read exact raw slice for quote-awareness (e.g. `"null"` vs `null`), capped safely.
        let mut raw_slice: Option<Vec<u8>> = None;
        if loc.byte_len > 0 && loc.byte_len <= 4 * 1024 * 1024 {
            reader
                .seek(SeekFrom::Start(loc.byte_offset))
                .map_err(|err| SpecioError::from_io(err, self.source.name()))?;
            let mut buf = vec![0u8; loc.byte_len as usize];
            let n = read_up_to(reader, &mut buf)
                .map_err(|err| SpecioError::from_io(err, self.source.name()))?;
            buf.truncate(n);
            raw_slice = Some(buf);
        }

        if let Some(ref raw_bytes) = raw_slice {
            let quoted_flags = detect_quoted_fields(raw_bytes, self.delimiter);
            let mut rdr = ReaderBuilder::new()
                .delimiter(self.delimiter)
                .has_headers(false)
                .flexible(true)
                .from_reader(raw_bytes.as_slice());
            let mut record = ByteRecord::new();
            rdr.read_byte_record(&mut record)
                .map_err(|err| SpecioError::ParseError(format!("csv seek read error: {err}")))?;
            Ok(parse_record_cells(
                &record,
                self.columns.len(),
                Some(&quoted_flags),
            ))
        } else {
            let mut rdr = ReaderBuilder::new()
                .delimiter(self.delimiter)
                .has_headers(false)
                .flexible(true)
                .from_reader(reader);
            let mut pos = Position::new();
            pos.set_byte(loc.byte_offset);
            pos.set_line(loc.line);
            rdr.seek(pos)
                .map_err(|err| SpecioError::ParseError(format!("csv seek failed: {err}")))?;
            let mut record = ByteRecord::new();
            rdr.read_byte_record(&mut record)
                .map_err(|err| SpecioError::ParseError(format!("csv seek read error: {err}")))?;
            Ok(parse_record_cells(&record, self.columns.len(), None))
        }
    }
}

fn looks_quote_ambiguous(raw: &[u8]) -> bool {
    let trimmed = raw.trim_ascii();
    if trimmed.eq_ignore_ascii_case(b"null") {
        return true;
    }
    // Lowercase "true"/"false" parse identically regardless of quotes; only mixed/upper case depends on quotes.
    (trimmed.eq_ignore_ascii_case(b"true") && trimmed != b"true")
        || (trimmed.eq_ignore_ascii_case(b"false") && trimmed != b"false")
}

fn read_up_to<R: Read>(reader: &mut R, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut total = 0;
    while total < buf.len() {
        let n = reader.read(&mut buf[total..])?;
        if n == 0 {
            break;
        }
        total += n;
    }
    Ok(total)
}

fn delimiter_label(d: u8) -> String {
    match d {
        b',' => ",".to_string(),
        b'\t' => "\\t".to_string(),
        b';' => ";".to_string(),
        b'|' => "|".to_string(),
        other => (other as char).to_string(),
    }
}

fn resolve_delimiter(
    explicit: Option<&str>,
    format_hint: Option<&str>,
    source: &DataSource,
    sample: &[u8],
) -> Result<u8> {
    if let Some(delim) = explicit {
        if delim == "\\t" || delim == "\t" {
            return Ok(b'\t');
        }
        let bytes = delim.as_bytes();
        if bytes.len() == 1 {
            return Ok(bytes[0]);
        }
        return Err(SpecioError::InvalidRequest(format!(
            "delimiter must be a single ASCII byte or '\\t', got '{delim}'"
        )));
    }

    if matches!(format_hint, Some("tsv")) {
        return Ok(b'\t');
    }
    if source.extension_lower().as_deref() == Some("tsv") {
        return Ok(b'\t');
    }

    Ok(detect_delimiter(sample))
}

/// Heuristic delimiter detector inspecting non-quoted separator counts over sample lines.
pub fn detect_delimiter(sample: &[u8]) -> u8 {
    let candidates = *b",\t;|";
    let text = String::from_utf8_lossy(sample);
    let mut lines = Vec::new();
    for line in text.lines() {
        if !line.trim().is_empty() {
            lines.push(line);
            if lines.len() >= 20 {
                break;
            }
        }
    }
    if lines.is_empty() {
        return b',';
    }

    let mut best_delim = b',';
    let mut best_score: i64 = -1;

    for &cand in &candidates {
        let mut counts = Vec::with_capacity(lines.len());
        for line in &lines {
            let mut in_quotes = false;
            let mut count = 0usize;
            let bytes = line.as_bytes();
            let mut i = 0;
            while i < bytes.len() {
                if bytes[i] == b'"' {
                    if in_quotes && i + 1 < bytes.len() && bytes[i + 1] == b'"' {
                        i += 2;
                        continue;
                    }
                    in_quotes = !in_quotes;
                } else if !in_quotes && bytes[i] == cand {
                    count += 1;
                }
                i += 1;
            }
            counts.push(count);
        }

        let min_c = *counts.iter().min().unwrap_or(&0);
        let max_c = *counts.iter().max().unwrap_or(&0);
        let sum_c: usize = counts.iter().sum();
        if sum_c == 0 {
            continue;
        }
        // Favor consistent non-zero field counts across lines, tie-breaking toward comma/tab.
        let consistency_bonus: i64 = if min_c == max_c && min_c > 0 { 1000 } else { 0 };
        let non_zero_lines = counts.iter().filter(|&&c| c > 0).count() as i64;
        let spread_penalty = (max_c - min_c) as i64 * 10;
        let score = consistency_bonus + non_zero_lines * 50 + (min_c as i64 * 5) - spread_penalty;

        if score > best_score {
            best_score = score;
            best_delim = cand;
        }
    }

    best_delim
}

/// Detect whether the first record looks like a header row rather than data.
fn detect_header(first_row: &[CellValue], data_sample: &[Vec<CellValue>]) -> bool {
    if first_row.is_empty() {
        return false;
    }

    // If any first-row field is numeric, boolean, date, or null -> strongly suggests headerless data.
    let first_has_typed_values = first_row.iter().any(|c| {
        matches!(
            c.kind,
            CellKind::Integer
                | CellKind::Float
                | CellKind::Boolean
                | CellKind::Date
                | CellKind::DateTime
                | CellKind::Null
        )
    });
    if first_has_typed_values {
        return false;
    }

    if data_sample.is_empty() {
        // Single-row all-string file: treat as header by convention.
        return true;
    }

    // If subsequent rows contain typed non-string values in columns where row 0 is String -> header!
    let data_has_typed = data_sample.iter().take(20).any(|row| {
        row.iter().any(|c| {
            matches!(
                c.kind,
                CellKind::Integer
                    | CellKind::Float
                    | CellKind::Boolean
                    | CellKind::Date
                    | CellKind::DateTime
                    | CellKind::Null
            )
        })
    });
    if data_has_typed {
        return true;
    }

    // All-string file: check if first row values are distinct non-empty header-like labels.
    let mut seen = HashMap::new();
    let all_unique_non_empty = first_row.iter().all(|c| {
        c.kind == CellKind::String
            && !c.raw.trim().is_empty()
            && seen.insert(c.raw.trim(), ()).is_none()
    });
    all_unique_non_empty
}

/// Scan a raw CSV record byte slice to determine which fields started with a double quote `"`.
fn detect_quoted_fields(raw: &[u8], delimiter: u8) -> Vec<bool> {
    let mut flags = Vec::new();
    let mut i = 0;
    let len = raw.len();

    loop {
        if i >= len {
            break;
        }
        // Skip trailing newline at end of record
        if raw[i] == b'\r' || raw[i] == b'\n' {
            break;
        }
        if raw[i] == b'"' {
            flags.push(true);
            i += 1;
            while i < len {
                if raw[i] == b'"' {
                    if i + 1 < len && raw[i + 1] == b'"' {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                i += 1;
            }
            // Advance to next delimiter or end
            while i < len && raw[i] != delimiter && raw[i] != b'\r' && raw[i] != b'\n' {
                i += 1;
            }
        } else {
            flags.push(false);
            while i < len && raw[i] != delimiter && raw[i] != b'\r' && raw[i] != b'\n' {
                i += 1;
            }
        }

        if i < len && raw[i] == delimiter {
            i += 1;
            if i == len || raw[i] == b'\r' || raw[i] == b'\n' {
                flags.push(false);
                break;
            }
        } else {
            break;
        }
    }

    flags
}

fn parse_record_cells(
    record: &ByteRecord,
    total_cols: usize,
    quoted_flags: Option<&[bool]>,
) -> Vec<CellValue> {
    let mut cells = Vec::with_capacity(total_cols);
    for col in 0..total_cols {
        if col >= record.len() {
            cells.push(CellValue::missing());
            continue;
        }
        let raw_bytes = &record[col];
        let is_quoted = quoted_flags
            .and_then(|f| f.get(col).copied())
            .unwrap_or(false);
        cells.push(parse_cell_bytes(raw_bytes, is_quoted));
    }
    cells
}

/// Conservative, reversible cell parser preserving leading-zero identifiers and semantic distinctions.
pub fn parse_cell_bytes(raw_bytes: &[u8], is_quoted: bool) -> CellValue {
    let text = match std::str::from_utf8(raw_bytes) {
        Ok(s) => s,
        Err(err) => {
            let lossy = String::from_utf8_lossy(raw_bytes).into_owned();
            return CellValue::invalid(
                lossy,
                format!(
                    "Invalid UTF-8 byte sequence at offset {}",
                    err.valid_up_to()
                ),
            );
        }
    };

    if text.is_empty() {
        return CellValue::empty();
    }

    let trimmed = text.trim();
    if trimmed.is_empty() {
        // Whitespace-only string is a String, NOT Empty or Null.
        return CellValue::string(text.to_string());
    }

    // Explicit unquoted null token (`null`, `NULL`, `Null`) -> Null; quoted `"null"` stays String.
    if !is_quoted && trimmed.eq_ignore_ascii_case("null") {
        return CellValue::null(text.to_string());
    }

    // Exact booleans (`true` / `false`, or unquoted `TRUE` / `FALSE`).
    if trimmed == "true" || (!is_quoted && trimmed.eq_ignore_ascii_case("true")) {
        return CellValue::boolean(text.to_string(), true);
    }
    if trimmed == "false" || (!is_quoted && trimmed.eq_ignore_ascii_case("false")) {
        return CellValue::boolean(text.to_string(), false);
    }

    // Conservative integer parsing: NEVER convert identifiers with leading zeros (e.g. "00123", "01001").
    if looks_like_conservative_int(trimmed) {
        if let Ok(v) = trimmed.parse::<i64>() {
            return CellValue::integer(text.to_string(), v);
        }
        // Exceeds i64 range -> keep as String to prevent silent precision loss!
        return CellValue::string(text.to_string());
    }

    // Conservative finite float parsing (rejects NaN/inf and leading-zero integer parts like "00.5").
    if looks_like_conservative_float(trimmed) {
        if let Ok(v) = trimmed.parse::<f64>() {
            if v.is_finite() {
                return CellValue::float(text.to_string(), v);
            }
        }
    }

    // Strict ISO-8601 date / datetime detection (operates on bytes to avoid UTF-8 boundary panics).
    if looks_like_iso_date_bytes(trimmed.as_bytes()) {
        return CellValue::date(text.to_string());
    }
    if looks_like_iso_datetime_bytes(trimmed.as_bytes()) {
        return CellValue::datetime(text.to_string());
    }

    CellValue::string(text.to_string())
}

fn looks_like_conservative_int(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() {
        return false;
    }
    let start = if bytes[0] == b'-' || bytes[0] == b'+' {
        1
    } else {
        0
    };
    let digits = &bytes[start..];
    if digits.is_empty() || !digits.iter().all(|b| b.is_ascii_digit()) {
        return false;
    }
    // Leading zero on multi-digit number -> keep as string identifier!
    if digits.len() > 1 && digits[0] == b'0' {
        return false;
    }
    true
}

fn looks_like_conservative_float(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() {
        return false;
    }
    let mut i = if bytes[0] == b'-' || bytes[0] == b'+' {
        1
    } else {
        0
    };
    let int_start = i;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
    }
    let int_len = i - int_start;
    if int_len == 0 {
        return false;
    }
    if int_len > 1 && bytes[int_start] == b'0' {
        return false;
    }

    let mut has_dot_or_exp = false;
    if i < bytes.len() && bytes[i] == b'.' {
        has_dot_or_exp = true;
        i += 1;
        let frac_start = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        if i == frac_start {
            return false;
        }
    }

    if i < bytes.len() && (bytes[i] == b'e' || bytes[i] == b'E') {
        has_dot_or_exp = true;
        i += 1;
        if i < bytes.len() && (bytes[i] == b'+' || bytes[i] == b'-') {
            i += 1;
        }
        let exp_start = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        if i == exp_start {
            return false;
        }
    }

    has_dot_or_exp && i == bytes.len()
}

fn parse_two_ascii_digits(hi: u8, lo: u8) -> Option<u32> {
    if hi.is_ascii_digit() && lo.is_ascii_digit() {
        Some(((hi - b'0') as u32) * 10 + ((lo - b'0') as u32))
    } else {
        None
    }
}

pub(crate) fn looks_like_iso_date_bytes(b: &[u8]) -> bool {
    if b.len() != 10 || b[4] != b'-' || b[7] != b'-' {
        return false;
    }
    if !b[0..4].iter().all(|c| c.is_ascii_digit()) {
        return false;
    }
    let Some(month) = parse_two_ascii_digits(b[5], b[6]) else {
        return false;
    };
    let Some(day) = parse_two_ascii_digits(b[8], b[9]) else {
        return false;
    };
    (1..=12).contains(&month) && (1..=31).contains(&day)
}

pub(crate) fn looks_like_iso_datetime_bytes(b: &[u8]) -> bool {
    if b.len() < 19 {
        return false;
    }
    if !looks_like_iso_date_bytes(&b[0..10]) {
        return false;
    }
    if b[10] != b'T' && b[10] != b' ' {
        return false;
    }
    if b[13] != b':' || b[16] != b':' {
        return false;
    }
    let Some(hour) = parse_two_ascii_digits(b[11], b[12]) else {
        return false;
    };
    let Some(min) = parse_two_ascii_digits(b[14], b[15]) else {
        return false;
    };
    let Some(sec) = parse_two_ascii_digits(b[17], b[18]) else {
        return false;
    };
    hour <= 23 && min <= 59 && sec <= 60
}

fn deduplicate_headers(raw: &[String]) -> (Vec<String>, usize) {
    let mut counts: HashMap<&str, usize> = HashMap::new();
    let mut out = Vec::with_capacity(raw.len());
    let mut duplicates = 0;

    for name in raw {
        let entry = counts.entry(name.as_str()).or_insert(0);
        *entry += 1;
        if *entry == 1 {
            out.push(name.clone());
        } else {
            duplicates += 1;
            out.push(format!("{name}_{}", *entry));
        }
    }

    (out, duplicates)
}

#[derive(Debug, Clone, Default)]
struct ColumnTypeAccumulator {
    seen_int: bool,
    seen_float: bool,
    seen_bool: bool,
    seen_date: bool,
    seen_datetime: bool,
    seen_string: bool,
    nullable: bool,
}

impl ColumnTypeAccumulator {
    fn observe(&mut self, cell: &CellValue) {
        match cell.kind {
            CellKind::Integer => self.seen_int = true,
            CellKind::Float => self.seen_float = true,
            CellKind::Boolean => self.seen_bool = true,
            CellKind::Date => self.seen_date = true,
            CellKind::DateTime => self.seen_datetime = true,
            CellKind::String | CellKind::Json | CellKind::Invalid => self.seen_string = true,
            CellKind::Null | CellKind::Missing | CellKind::Blank => self.nullable = true,
            CellKind::Empty => self.nullable = true,
        }
    }

    fn finalize(&self) -> InferredType {
        let numeric = self.seen_int || self.seen_float;
        let categories = (numeric as u8)
            + (self.seen_bool as u8)
            + (self.seen_date as u8)
            + (self.seen_datetime as u8)
            + (self.seen_string as u8);

        if categories == 0 {
            return InferredType::Null;
        }
        if categories > 1 {
            return InferredType::Mixed;
        }
        if self.seen_float {
            InferredType::Float
        } else if self.seen_int {
            InferredType::Integer
        } else if self.seen_bool {
            InferredType::Boolean
        } else if self.seen_datetime {
            InferredType::DateTime
        } else if self.seen_date {
            InferredType::Date
        } else {
            InferredType::String
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sources::SourceSpec;

    #[test]
    fn preserves_leading_zeros_and_distinguishes_semantic_values() {
        assert_eq!(parse_cell_bytes(b"00123", false).kind, CellKind::String);
        assert_eq!(
            parse_cell_bytes(b"0", false),
            CellValue::integer("0".into(), 0)
        );
        assert_eq!(
            parse_cell_bytes(b"0.0", false),
            CellValue::float("0.0".into(), 0.0)
        );
        assert_eq!(
            parse_cell_bytes(b"false", false),
            CellValue::boolean("false".into(), false)
        );
        assert_eq!(parse_cell_bytes(b"", false).kind, CellKind::Empty);
        assert_eq!(parse_cell_bytes(b"", true).kind, CellKind::Empty);
        assert_eq!(parse_cell_bytes(b"null", false).kind, CellKind::Null);
        assert_eq!(parse_cell_bytes(b"null", true).kind, CellKind::String);
        assert_eq!(parse_cell_bytes(b"inf", false).kind, CellKind::String);
        assert_eq!(parse_cell_bytes(b"NaN", false).kind, CellKind::String);
        assert_eq!(parse_cell_bytes(b"2026-12-04", false).kind, CellKind::Date);
        assert_eq!(
            parse_cell_bytes(b"2026-12-04T14:20:01Z", false).kind,
            CellKind::DateTime
        );
        // Invalid UTF-8 produces Invalid cell without panicking
        assert_eq!(
            parse_cell_bytes(&[0xff, 0xfe], false).kind,
            CellKind::Invalid
        );
    }

    #[test]
    fn parses_bom_multiline_quotes_duplicate_headers_and_ragged_rows() {
        let content = "\u{feff}id,name,name,price\r\n001,\"Line 1\r\nLine 2\",null,19.99\r\n002,\"Escaped \"\"quote\"\"\"\r\n003,Extra,x,0,bonus\r\n";
        let src = DataSource::from_spec(SourceSpec::Buffer {
            name: "test.csv".into(),
            content: content.into(),
            path: None,
        })
        .unwrap();

        let table = DelimitedTable::open(
            src,
            Some("csv"),
            &DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

        assert!(table.had_bom);
        assert!(table.has_header);
        assert_eq!(table.row_count(), 3);
        assert_eq!(table.col_count(), 5);
        assert_eq!(table.columns[0].name, "id");
        assert_eq!(table.columns[1].name, "name");
        assert_eq!(table.columns[2].name, "name_2");
        assert_eq!(table.columns[4].name, "extra_5");

        let r0 = table.read_row(0).unwrap();
        assert_eq!(r0[0].kind, CellKind::String); // leading zero preserved!
        assert_eq!(r0[0].raw, "001");
        assert_eq!(r0[1].raw, "Line 1\r\nLine 2");
        assert_eq!(r0[2].kind, CellKind::Null);
        assert_eq!(r0[3].kind, CellKind::Float);
        assert_eq!(r0[4].kind, CellKind::Missing);

        let r1 = table.read_row(1).unwrap();
        assert_eq!(r1[1].raw, "Escaped \"quote\"");
        assert_eq!(r1[2].kind, CellKind::Missing);
        assert_eq!(r1[3].kind, CellKind::Missing);

        let r2 = table.read_row(2).unwrap();
        assert_eq!(r2[3].kind, CellKind::Integer);
        assert_eq!(r2[3].int_val, Some(0));
        assert_eq!(r2[4].raw, "bonus");
    }

    #[test]
    fn detects_semicolon_and_tab_delimiters() {
        assert_eq!(detect_delimiter(b"a;b;c\n1;2;3\n4;5;6\n"), b';');
        assert_eq!(detect_delimiter(b"a\tb\tc\n1\t2\t3\n"), b'\t');
        assert_eq!(detect_delimiter(b"a,b,c\n1,2,3\n"), b',');
    }

    #[test]
    fn multibyte_utf8_at_datetime_slice_boundary_does_not_panic() {
        // Regression test: em-dash occupies bytes 8..11, spanning byte offset 10.
        let cell = parse_cell_bytes("Fragile — handle with care".as_bytes(), false);
        assert_eq!(cell.kind, CellKind::String);
        assert_eq!(cell.raw, "Fragile — handle with care");
    }
}
