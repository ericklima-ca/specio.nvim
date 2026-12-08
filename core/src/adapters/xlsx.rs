use std::collections::HashMap;
use std::io::BufReader;
use std::sync::Arc;

use calamine::{Data, Reader, Xlsx};

use crate::adapters::xlsx_guard::validate_xlsx_bytes;
use crate::errors::{Result, SpecioError};
use crate::models::workbook::{
    blank_cell, col_index_to_letters, format_cell_ref, format_range_ref, MergedRegion,
    WorkbookDocument, WorksheetCell, WorksheetData,
};
use crate::models::{CellValue, Diagnostic};
use crate::sessions::cancel::CancelToken;
use crate::sources::DataSource;

pub const MAX_POPULATED_CELLS_PER_SHEET: usize = 2_000_000;

/// Open an `.xlsx` workbook, validating archive safety and enumerating sheets in original order.
/// Only the first worksheet is loaded immediately; additional sheets load lazily on demand.
pub fn open_xlsx_workbook(source: DataSource, cancel: &CancelToken) -> Result<WorkbookDocument> {
    let mut raw_reader = source.open_reader()?;
    validate_xlsx_bytes(&mut raw_reader, source.size_bytes(), source.name())?;

    if cancel.is_cancelled() {
        return Err(SpecioError::Cancelled);
    }

    let reader = source.open_reader()?;
    let mut wb = Xlsx::new(BufReader::with_capacity(64 * 1024, reader)).map_err(|e| {
        SpecioError::ParseError(format!(
            "failed to open .xlsx workbook '{}': {e}",
            source.name()
        ))
    })?;

    let sheet_names = wb.sheet_names();
    if sheet_names.is_empty() {
        return Err(SpecioError::ParseError(format!(
            "workbook '{}' contains no worksheets",
            source.name()
        )));
    }

    let mut loaded_sheets = HashMap::new();
    let mut diagnostics = Vec::new();

    // Load only the initial (first) worksheet on open; others load lazily via `workbook.select_sheet`.
    let first_ws = load_worksheet_from_wb(&mut wb, 0, &sheet_names[0], cancel)?;
    if first_ws.formula_count > 0 {
        diagnostics.push(Diagnostic {
            level: "info".to_string(),
            message: format!(
                "Sheet '{}' contains {} formula cell(s); displaying stored cached values (Specio does not recalculate formulas)",
                first_ws.name, first_ws.formula_count
            ),
            line: None,
        });
    }
    loaded_sheets.insert(0, Arc::new(first_ws));

    Ok(WorkbookDocument {
        source,
        sheet_names,
        active_sheet: 0,
        loaded_sheets,
        diagnostics,
    })
}

/// Load a specific worksheet on demand from `source` without altering other cached sheets.
pub fn load_xlsx_worksheet(
    source: &DataSource,
    sheet_index: usize,
    sheet_name: &str,
    cancel: &CancelToken,
) -> Result<WorksheetData> {
    let reader = source.open_reader()?;
    let mut wb = Xlsx::new(BufReader::with_capacity(64 * 1024, reader)).map_err(|e| {
        SpecioError::ParseError(format!(
            "failed to reopen .xlsx workbook '{}': {e}",
            source.name()
        ))
    })?;
    load_worksheet_from_wb(&mut wb, sheet_index, sheet_name, cancel)
}

fn load_worksheet_from_wb<R: std::io::Read + std::io::Seek>(
    wb: &mut Xlsx<R>,
    sheet_index: usize,
    sheet_name: &str,
    cancel: &CancelToken,
) -> Result<WorksheetData> {
    if cancel.is_cancelled() {
        return Err(SpecioError::Cancelled);
    }

    let val_range = wb.worksheet_range(sheet_name).map_err(|e| {
        SpecioError::ParseError(format!("failed to read worksheet '{sheet_name}': {e}"))
    })?;

    let formula_range = wb.worksheet_formula(sheet_name).ok();
    let raw_merges = wb.merge_cells_by_sheet_name(sheet_name).unwrap_or_default();

    let mut min_row = usize::MAX;
    let mut min_col = usize::MAX;
    let mut max_row = 0usize;
    let mut max_col = 0usize;
    let mut any_cell = false;

    let mut cells: HashMap<(usize, usize), WorksheetCell> = HashMap::new();
    let mut col_widths: HashMap<usize, usize> = HashMap::new();
    let mut merged_regions: Vec<MergedRegion> = Vec::with_capacity(raw_merges.len());
    let mut formula_count = 0usize;

    // 1. Populate cached values while preserving ORIGINAL 0-based (abs_row, abs_col) coordinates!
    if let Some((sr, sc)) = val_range.start() {
        let base_r = sr as usize;
        let base_c = sc as usize;

        for (i, (rel_r, rel_c, data)) in val_range.used_cells().enumerate() {
            if i.is_multiple_of(8192) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            if matches!(data, Data::Empty) {
                continue;
            }
            if cells.len() >= MAX_POPULATED_CELLS_PER_SHEET {
                return Err(SpecioError::ResourceLimit(format!(
                    "worksheet '{sheet_name}' exceeds maximum populated cell limit ({MAX_POPULATED_CELLS_PER_SHEET})"
                )));
            }

            let abs_row = base_r + rel_r;
            let abs_col = base_c + rel_c;
            let cell_val = calamine_data_to_cell(data);

            any_cell = true;
            min_row = min_row.min(abs_row);
            min_col = min_col.min(abs_col);
            max_row = max_row.max(abs_row);
            max_col = max_col.max(abs_col);

            let disp_len = cell_val.raw.chars().count().min(40);
            let entry_w = col_widths
                .entry(abs_col)
                .or_insert_with(|| col_index_to_letters(abs_col).len().max(6));
            if disp_len > *entry_w {
                *entry_w = disp_len;
            }

            cells.insert(
                (abs_row, abs_col),
                WorksheetCell {
                    value: cell_val,
                    formula: None,
                },
            );
        }
    }

    // 2. Overlay original formulas (preserving formula cells even when cached value is blank!).
    if let Some(fr) = formula_range {
        if let Some((sr, sc)) = fr.start() {
            let base_r = sr as usize;
            let base_c = sc as usize;

            for (i, (rel_r, rel_c, raw_formula)) in fr.used_cells().enumerate() {
                if i.is_multiple_of(8192) && cancel.is_cancelled() {
                    return Err(SpecioError::Cancelled);
                }
                let trimmed = raw_formula.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let abs_row = base_r + rel_r;
                let abs_col = base_c + rel_c;
                let normalized = if trimmed.starts_with('=') {
                    trimmed.to_string()
                } else {
                    format!("={trimmed}")
                };

                any_cell = true;
                min_row = min_row.min(abs_row);
                min_col = min_col.min(abs_col);
                max_row = max_row.max(abs_row);
                max_col = max_col.max(abs_col);
                formula_count += 1;

                if let Some(existing) = cells.get_mut(&(abs_row, abs_col)) {
                    existing.formula = Some(normalized);
                } else {
                    if cells.len() >= MAX_POPULATED_CELLS_PER_SHEET {
                        return Err(SpecioError::ResourceLimit(format!(
                            "worksheet '{sheet_name}' exceeds maximum populated cell limit ({MAX_POPULATED_CELLS_PER_SHEET})"
                        )));
                    }
                    let entry_w = col_widths
                        .entry(abs_col)
                        .or_insert_with(|| col_index_to_letters(abs_col).len().max(10));
                    *entry_w = (*entry_w).max(normalized.chars().count().min(32));
                    cells.insert(
                        (abs_row, abs_col),
                        WorksheetCell {
                            value: blank_cell(),
                            formula: Some(normalized),
                        },
                    );
                }
            }
        }
    }

    // 3. Record merged cell regions while preserving original coordinates.
    for dim in raw_merges {
        let sr = dim.start.0 as usize;
        let sc = dim.start.1 as usize;
        let er = dim.end.0 as usize;
        let ec = dim.end.1 as usize;
        if sr > er || sc > ec {
            continue;
        }
        any_cell = true;
        min_row = min_row.min(sr);
        min_col = min_col.min(sc);
        max_row = max_row.max(er);
        max_col = max_col.max(ec);
        merged_regions.push(MergedRegion {
            start_row: sr,
            start_col: sc,
            end_row: er,
            end_col: ec,
            range_ref: format_range_ref(sr, sc, er, ec),
            anchor_ref: format_cell_ref(sr, sc),
        });
    }

    if !any_cell {
        return Ok(WorksheetData {
            index: sheet_index,
            name: sheet_name.to_string(),
            is_empty: true,
            start_row: 0,
            start_col: 0,
            end_row: 0,
            end_col: 0,
            cells,
            col_widths,
            merged_regions,
            formula_count: 0,
        });
    }

    Ok(WorksheetData {
        index: sheet_index,
        name: sheet_name.to_string(),
        is_empty: false,
        start_row: min_row,
        start_col: min_col,
        end_row: max_row,
        end_col: max_col,
        cells,
        col_widths,
        merged_regions,
        formula_count,
    })
}

fn calamine_data_to_cell(data: &Data) -> CellValue {
    match data {
        Data::Empty => blank_cell(),
        Data::String(s) => {
            if s.is_empty() {
                CellValue::empty()
            } else {
                let trimmed = s.trim().as_bytes();
                if crate::adapters::delimited::looks_like_iso_date_bytes(trimmed) {
                    CellValue::date(s.clone())
                } else if crate::adapters::delimited::looks_like_iso_datetime_bytes(trimmed) {
                    CellValue::datetime(s.clone())
                } else {
                    CellValue::string(s.clone())
                }
            }
        }
        Data::Int(i) => CellValue::integer(i.to_string(), *i),
        Data::Float(f) => {
            if f.is_finite() {
                CellValue::float(format_excel_float(*f), *f)
            } else {
                CellValue::invalid(f.to_string(), "Non-finite Excel numeric value".into())
            }
        }
        Data::Bool(b) => CellValue::boolean(if *b { "true" } else { "false" }.to_string(), *b),
        Data::DateTime(dt) => {
            if let Some(naive_dt) = dt.as_datetime() {
                let formatted = naive_dt.to_string();
                if let Some(date_only) = formatted.strip_suffix(" 00:00:00") {
                    CellValue::date(date_only.to_string())
                } else {
                    CellValue::datetime(formatted)
                }
            } else {
                let raw = format_excel_float(dt.as_f64());
                CellValue::float(raw, dt.as_f64())
            }
        }
        Data::DateTimeIso(s) => {
            if s.len() == 10 {
                CellValue::date(s.clone())
            } else {
                CellValue::datetime(s.clone())
            }
        }
        Data::DurationIso(s) => CellValue::string(s.clone()),
        Data::Error(e) => CellValue::invalid(format!("{e}"), format!("Excel error cell: {e}")),
    }
}

fn format_excel_float(f: f64) -> String {
    if f == 0.0 {
        "0".to_string()
    } else {
        format!("{f}")
    }
}
