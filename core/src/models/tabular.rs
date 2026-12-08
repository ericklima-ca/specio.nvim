use crate::adapters::delimited::DelimitedTable;
use crate::adapters::json_tabular::{JsonArrayTable, JsonlTable};
use crate::errors::Result;
use crate::models::workbook::WorksheetTable;
use crate::models::{
    CellValue, ColumnSchema, Diagnostic, RowLocation, SourceLocation, TableMetadata,
};
use crate::sessions::cancel::CancelToken;
use crate::sources::DataSource;

/// Unified read-only tabular logical model shared across CSV/TSV, projected JSON arrays, JSONL,
/// and derived XLSX worksheet ranges (Dataset Mode).
#[derive(Debug, Clone)]
pub enum TabularData {
    Delimited(DelimitedTable),
    JsonArray(JsonArrayTable),
    Jsonl(JsonlTable),
    WorksheetRange(WorksheetTable),
}

impl TabularData {
    pub fn source(&self) -> &DataSource {
        match self {
            Self::Delimited(t) => &t.source,
            Self::JsonArray(t) => &t.tree.source,
            Self::Jsonl(t) => &t.source,
            Self::WorksheetRange(t) => &t.source,
        }
    }

    pub fn columns(&self) -> &[ColumnSchema] {
        match self {
            Self::Delimited(t) => &t.columns,
            Self::JsonArray(t) => &t.columns,
            Self::Jsonl(t) => &t.columns,
            Self::WorksheetRange(t) => &t.columns,
        }
    }

    pub fn diagnostics(&self) -> &[Diagnostic] {
        match self {
            Self::Delimited(t) => &t.diagnostics,
            Self::JsonArray(t) => &t.tree.diagnostics,
            Self::Jsonl(t) => &t.diagnostics,
            Self::WorksheetRange(t) => &t.diagnostics,
        }
    }

    pub fn row_count(&self) -> usize {
        match self {
            Self::Delimited(t) => t.row_count(),
            Self::JsonArray(t) => t.row_count(),
            Self::Jsonl(t) => t.row_count(),
            Self::WorksheetRange(t) => t.row_count(),
        }
    }

    pub fn col_count(&self) -> usize {
        match self {
            Self::Delimited(t) => t.col_count(),
            Self::JsonArray(t) => t.col_count(),
            Self::Jsonl(t) => t.col_count(),
            Self::WorksheetRange(t) => t.col_count(),
        }
    }

    pub fn metadata(&self, filtered_rows: usize) -> TableMetadata {
        match self {
            Self::Delimited(t) => t.metadata(filtered_rows),
            Self::JsonArray(t) => t.metadata(filtered_rows),
            Self::Jsonl(t) => t.metadata(filtered_rows),
            Self::WorksheetRange(t) => t.metadata(filtered_rows),
        }
    }

    pub fn source_location(&self, record_index: usize) -> Option<SourceLocation> {
        match self {
            Self::Delimited(t) => t.source_location(record_index),
            Self::JsonArray(t) => t.source_location(record_index),
            Self::Jsonl(t) => t.source_location(record_index),
            Self::WorksheetRange(t) => t.source_location(record_index),
        }
    }

    pub fn read_row(&self, record_index: usize) -> Result<Vec<CellValue>> {
        match self {
            Self::Delimited(t) => t.read_row(record_index),
            Self::JsonArray(t) => t.read_row(record_index),
            Self::Jsonl(t) => t.read_row(record_index),
            Self::WorksheetRange(t) => t.read_row(record_index),
        }
    }

    pub fn read_rows(
        &self,
        record_indices: &[usize],
    ) -> Result<Vec<(RowLocation, Vec<CellValue>)>> {
        match self {
            Self::Delimited(t) => t.read_rows(record_indices),
            Self::JsonArray(t) => {
                let mut out = Vec::with_capacity(record_indices.len());
                for &idx in record_indices {
                    let loc = t.row_location(idx).unwrap_or(RowLocation {
                        byte_offset: 0,
                        byte_len: 0,
                        line: 1,
                        record_index: idx as u64,
                    });
                    out.push((loc, t.read_row(idx)?));
                }
                Ok(out)
            }
            Self::Jsonl(t) => t.read_rows(record_indices),
            Self::WorksheetRange(t) => t.read_rows(record_indices),
        }
    }

    /// Scan all rows efficiently, providing a lazy per-column cell getter so filters/sorts
    /// avoid allocating unneeded columns on Delimited, JsonArray, and WorksheetRange tables.
    pub fn scan_rows<F>(&self, cancel: &CancelToken, mut visit: F) -> Result<()>
    where
        F: FnMut(usize, &dyn Fn(usize) -> CellValue) -> Result<bool>,
    {
        match self {
            Self::Delimited(t) => t.scan_raw_records(cancel, |rec_idx, loc, record| {
                let getter = |col_idx: usize| t.parse_field_lazy(loc, record, col_idx);
                visit(rec_idx, &getter)
            }),
            Self::JsonArray(t) => {
                for rec_idx in 0..t.row_count() {
                    if rec_idx.is_multiple_of(4096) && cancel.is_cancelled() {
                        return Err(crate::errors::SpecioError::Cancelled);
                    }
                    let getter = |col_idx: usize| {
                        t.read_cell(rec_idx, col_idx)
                            .unwrap_or_else(|_| CellValue::missing())
                    };
                    if !visit(rec_idx, &getter)? {
                        break;
                    }
                }
                Ok(())
            }
            Self::Jsonl(t) => {
                let mut reader = t.source.open_reader()?;
                let mut raw = Vec::new();
                for (rec_idx, &rec) in t.records.iter().enumerate() {
                    if rec_idx.is_multiple_of(4096) && cancel.is_cancelled() {
                        return Err(crate::errors::SpecioError::Cancelled);
                    }
                    if rec.byte_len > 16 * 1024 * 1024 {
                        continue;
                    }
                    std::io::Seek::seek(&mut reader, std::io::SeekFrom::Start(rec.byte_offset))
                        .map_err(|e| crate::errors::SpecioError::from_io(e, t.source.name()))?;
                    raw.resize(rec.byte_len as usize, 0);
                    std::io::Read::read_exact(&mut reader, &mut raw)
                        .map_err(|e| crate::errors::SpecioError::from_io(e, t.source.name()))?;
                    let cells = t.parse_record_to_cells(rec, &raw);
                    let getter = |col_idx: usize| {
                        cells
                            .get(col_idx)
                            .cloned()
                            .unwrap_or_else(CellValue::missing)
                    };
                    if !visit(rec_idx, &getter)? {
                        break;
                    }
                }
                Ok(())
            }
            Self::WorksheetRange(t) => {
                for rec_idx in 0..t.row_count() {
                    if rec_idx.is_multiple_of(4096) && cancel.is_cancelled() {
                        return Err(crate::errors::SpecioError::Cancelled);
                    }
                    let getter = |col_idx: usize| t.read_cell(rec_idx, col_idx);
                    if !visit(rec_idx, &getter)? {
                        break;
                    }
                }
                Ok(())
            }
        }
    }
}
