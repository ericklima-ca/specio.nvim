use std::collections::HashMap;
use std::io::{BufReader, Read, Seek};
use std::sync::Arc;

use calamine::{Data, Reader, Xlsx, XlsxError};
use zip::ZipArchive;

use crate::adapters::xlsx_guard::validate_xlsx_bytes;
use crate::adapters::xlsx_layout::{
    build_registry, load_sheet_presentation, resolve_package, PackageParts, SheetPresentation,
    SheetVisibility,
};
use crate::errors::{Result, SpecioError};
use crate::models::presentation::{MergeIndex, StyleRegistry};
use crate::models::workbook::{
    blank_cell, col_index_to_letters, WorkbookDocument, WorksheetCell, WorksheetData,
};
use crate::models::{CellValue, Diagnostic};
use crate::sessions::cancel::CancelToken;
use crate::sources::{DataSource, SourceReader};

pub const MAX_POPULATED_CELLS_PER_SHEET: usize = 2_000_000;

/// calamine's theme-color resolution reads this part only (ADR-009 §4.2).
const CALAMINE_THEME_PART: &str = "xl/theme/theme1.xml";

type Package = Option<(ZipArchive<SourceReader>, PackageParts)>;

/// Open an `.xlsx` workbook, validating archive safety and enumerating sheets in original order.
/// Only the first worksheet is loaded immediately; additional sheets load lazily on demand.
pub fn open_xlsx_workbook(source: DataSource, cancel: &CancelToken) -> Result<WorkbookDocument> {
    let mut raw_reader = source.open_reader()?;
    validate_xlsx_bytes(&mut raw_reader, source.size_bytes(), source.name())?;

    if cancel.is_cancelled() {
        return Err(SpecioError::Cancelled);
    }

    let mut wb = open_calamine(&source, "open")?;

    let sheet_names = wb.sheet_names();
    if sheet_names.is_empty() {
        return Err(SpecioError::ParseError(format!(
            "workbook '{}' contains no worksheets",
            source.name()
        )));
    }
    let sheet_visibility: Vec<SheetVisibility> = sheet_names
        .iter()
        .map(|name| {
            wb.sheets_metadata()
                .iter()
                .find(|s| &s.name == name)
                .map(|s| SheetVisibility::from(&s.visible))
                .unwrap_or_default()
        })
        .collect();

    let mut diagnostics = Vec::new();
    let mut package = open_package(&source);
    if let Some((_, parts)) = &package {
        if let Some(theme) = parts
            .theme_part
            .as_deref()
            .filter(|t| *t != CALAMINE_THEME_PART)
        {
            diagnostics.push(Diagnostic {
                level: "warn".to_string(),
                message: format!(
                    "Theme part '{theme}' is not at the standard location; theme colors may fall back to defaults"
                ),
                line: None,
            });
        }
    }

    // Load only the initial (first) worksheet on open; others load lazily via `workbook.select_sheet`.
    let first_ws = load_worksheet_from_wb(&mut wb, &mut package, 0, &sheet_names[0], None, cancel)?;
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
    let styles = Arc::clone(&first_ws.styles);
    let mut loaded_sheets = HashMap::new();
    loaded_sheets.insert(0, Arc::new(first_ws));

    Ok(WorkbookDocument {
        source,
        sheet_names,
        active_sheet: 0,
        loaded_sheets,
        sheet_lru: vec![0],
        diagnostics,
        styles,
        sheet_visibility,
    })
}

/// Load a specific worksheet on demand from `source` without altering other cached sheets.
/// `styles` is the workbook registry built at open, so style ids agree across sheets.
pub fn load_xlsx_worksheet(
    source: &DataSource,
    sheet_index: usize,
    sheet_name: &str,
    styles: Option<Arc<StyleRegistry>>,
    cancel: &CancelToken,
) -> Result<WorksheetData> {
    let mut wb = open_calamine(source, "reopen")?;
    let mut package = open_package(source);
    load_worksheet_from_wb(
        &mut wb,
        &mut package,
        sheet_index,
        sheet_name,
        styles,
        cancel,
    )
}

fn open_calamine(source: &DataSource, verb: &str) -> Result<Xlsx<BufReader<SourceReader>>> {
    let reader = source.open_reader()?;
    Xlsx::new(BufReader::with_capacity(64 * 1024, reader)).map_err(|e| {
        SpecioError::ParseError(format!(
            "failed to {verb} .xlsx workbook '{}': {e}",
            source.name()
        ))
    })
}

/// A second archive handle for the presentation pass. `None` when the package cannot be read
/// that way; the sheet then loads without source presentation.
fn open_package(source: &DataSource) -> Package {
    let reader = source.open_reader().ok()?;
    let mut zip = ZipArchive::new(reader).ok()?;
    let parts = resolve_package(&mut zip);
    Some((zip, parts))
}

/// Values, formulas and display-width hints of one sheet, before presentation is attached.
#[derive(Default)]
struct SheetValues {
    cells: HashMap<(usize, usize), WorksheetCell>,
    /// Longest value display per column (capped at 40) and longest formula of formula-only
    /// cells (capped at 32); combined into `col_widths` exactly as the two-pass loader did.
    value_widths: HashMap<usize, usize>,
    formula_widths: HashMap<usize, usize>,
    bounds: Option<(usize, usize, usize, usize)>,
    formula_count: usize,
}

impl SheetValues {
    fn touch(&mut self, r: usize, c: usize) {
        self.bounds = Some(match self.bounds {
            None => (r, c, r, c),
            Some((r1, c1, r2, c2)) => (r1.min(r), c1.min(c), r2.max(r), c2.max(c)),
        });
    }

    fn check_capacity(&self, sheet_name: &str) -> Result<()> {
        if self.cells.len() >= MAX_POPULATED_CELLS_PER_SHEET {
            return Err(SpecioError::ResourceLimit(format!(
                "worksheet '{sheet_name}' exceeds maximum populated cell limit ({MAX_POPULATED_CELLS_PER_SHEET})"
            )));
        }
        Ok(())
    }

    /// Record a cell. `data` is its literal or cached value; `formula` its expression.
    fn put(
        &mut self,
        sheet_name: &str,
        abs_row: usize,
        abs_col: usize,
        data: Option<&Data>,
        formula: Option<&str>,
    ) -> Result<()> {
        let formula = formula.map(str::trim).filter(|f| !f.is_empty()).map(|f| {
            if f.starts_with('=') {
                f.to_string()
            } else {
                format!("={f}")
            }
        });
        let value = data.filter(|d| !matches!(d, Data::Empty));
        if value.is_none() && formula.is_none() {
            return Ok(());
        }
        if !self.cells.contains_key(&(abs_row, abs_col)) {
            self.check_capacity(sheet_name)?;
        }
        self.touch(abs_row, abs_col);
        let cell_value = match value {
            Some(d) => {
                let v = calamine_data_to_cell(d);
                let w = v.raw.chars().count().min(40);
                let e = self.value_widths.entry(abs_col).or_insert(0);
                *e = (*e).max(w);
                v
            }
            None => {
                let f = formula.as_deref().unwrap_or_default();
                let w = f.chars().count().min(32);
                let e = self.formula_widths.entry(abs_col).or_insert(0);
                *e = (*e).max(w);
                blank_cell()
            }
        };
        if formula.is_some() {
            self.formula_count += 1;
        }
        self.cells.insert(
            (abs_row, abs_col),
            WorksheetCell {
                value: cell_value,
                formula,
            },
        );
        Ok(())
    }

    fn col_widths(&self) -> HashMap<usize, usize> {
        let mut out = HashMap::with_capacity(self.value_widths.len() + self.formula_widths.len());
        for (&c, &w) in &self.value_widths {
            let base = col_index_to_letters(c).len().max(6);
            let f = self.formula_widths.get(&c).copied().unwrap_or(0);
            out.insert(c, base.max(w).max(f));
        }
        for (&c, &f) in &self.formula_widths {
            out.entry(c)
                .or_insert_with(|| col_index_to_letters(c).len().max(10).max(f));
        }
        out
    }
}

/// One streaming pass for values and formulas; also yields the style palette.
fn read_values_one_pass<R: Read + Seek>(
    wb: &mut Xlsx<R>,
    sheet_name: &str,
    styles: &mut Option<Arc<StyleRegistry>>,
    cancel: &CancelToken,
) -> std::result::Result<SheetValues, ReadFailure> {
    let mut reader = match wb.worksheet_cells_reader(sheet_name) {
        Ok(reader) => reader,
        Err(XlsxError::NotAWorksheet(_)) => return Ok(SheetValues::default()),
        Err(e) => return Err(ReadFailure::Calamine(e.to_string())),
    };
    if styles.is_none() {
        *styles = Some(Arc::new(build_registry(reader.styles())));
    }
    let mut out = SheetValues::default();
    let mut i = 0usize;
    while let Some(cell) = reader
        .next_cell_with_formula()
        .map_err(|e| ReadFailure::Calamine(e.to_string()))?
    {
        if i.is_multiple_of(8192) && cancel.is_cancelled() {
            return Err(ReadFailure::Fatal(SpecioError::Cancelled));
        }
        i += 1;
        let data: Data = cell.value.into();
        out.put(
            sheet_name,
            cell.pos.0 as usize,
            cell.pos.1 as usize,
            Some(&data),
            cell.formula.as_deref(),
        )
        .map_err(ReadFailure::Fatal)?;
    }
    Ok(out)
}

/// The previous two-pass reader (`worksheet_range` + `worksheet_formula`), kept as a fallback
/// for sheets the one-pass reader rejects, and as the reference in parity tests.
fn read_values_two_pass<R: Read + Seek>(
    wb: &mut Xlsx<R>,
    sheet_name: &str,
    cancel: &CancelToken,
) -> Result<SheetValues> {
    let val_range = wb.worksheet_range(sheet_name).map_err(|e| {
        SpecioError::ParseError(format!("failed to read worksheet '{sheet_name}': {e}"))
    })?;
    let formula_range = wb.worksheet_formula(sheet_name).ok();
    let mut formulas: HashMap<(usize, usize), String> = HashMap::new();
    if let Some(fr) = formula_range {
        if let Some((sr, sc)) = fr.start() {
            for (rel_r, rel_c, f) in fr.used_cells() {
                formulas.insert((sr as usize + rel_r, sc as usize + rel_c), f.clone());
            }
        }
    }
    let mut out = SheetValues::default();
    if let Some((sr, sc)) = val_range.start() {
        for (i, (rel_r, rel_c, data)) in val_range.used_cells().enumerate() {
            if i.is_multiple_of(8192) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            let pos = (sr as usize + rel_r, sc as usize + rel_c);
            let formula = formulas.remove(&pos);
            out.put(sheet_name, pos.0, pos.1, Some(data), formula.as_deref())?;
        }
    }
    let mut rest: Vec<_> = formulas.into_iter().collect();
    rest.sort_unstable_by_key(|(pos, _)| *pos);
    for (i, ((r, c), f)) in rest.into_iter().enumerate() {
        if i.is_multiple_of(8192) && cancel.is_cancelled() {
            return Err(SpecioError::Cancelled);
        }
        out.put(sheet_name, r, c, None, Some(&f))?;
    }
    Ok(out)
}

enum ReadFailure {
    /// The reader rejected the sheet; the two-pass reader may still read it.
    Calamine(String),
    /// Cancellation or a resource limit: stop.
    Fatal(SpecioError),
}

fn load_worksheet_from_wb<R: Read + Seek>(
    wb: &mut Xlsx<R>,
    package: &mut Package,
    sheet_index: usize,
    sheet_name: &str,
    styles: Option<Arc<StyleRegistry>>,
    cancel: &CancelToken,
) -> Result<WorksheetData> {
    if cancel.is_cancelled() {
        return Err(SpecioError::Cancelled);
    }

    let mut styles = styles;
    let mut diagnostics = Vec::new();
    let values = match read_values_one_pass(wb, sheet_name, &mut styles, cancel) {
        Ok(v) => v,
        Err(ReadFailure::Fatal(e)) => return Err(e),
        Err(ReadFailure::Calamine(msg)) => {
            diagnostics.push(Diagnostic {
                level: "info".to_string(),
                message: format!(
                    "Sheet '{sheet_name}': single-pass reader failed ({msg}); read with the two-pass reader"
                ),
                line: None,
            });
            read_values_two_pass(wb, sheet_name, cancel)?
        }
    };
    let styles = styles.unwrap_or_default();

    if cancel.is_cancelled() {
        return Err(SpecioError::Cancelled);
    }
    let mut pres = match package {
        Some((zip, parts)) => {
            match load_sheet_presentation(zip, parts, sheet_name, &styles, cancel) {
                Ok(p) => p,
                Err(SpecioError::Cancelled) => return Err(SpecioError::Cancelled),
                Err(e) => {
                    let mut p = SheetPresentation::default();
                    p.layout.diagnostics.push(Diagnostic {
                        level: "warn".to_string(),
                        message: format!("Sheet '{sheet_name}': presentation unavailable ({e})"),
                        line: None,
                    });
                    p
                }
            }
        }
        None => SheetPresentation::default(),
    };
    pres.layout.diagnostics.extend(diagnostics);
    Ok(assemble(sheet_index, sheet_name, values, pres, styles))
}

fn assemble(
    sheet_index: usize,
    sheet_name: &str,
    mut values: SheetValues,
    pres: SheetPresentation,
    styles: Arc<StyleRegistry>,
) -> WorksheetData {
    // Merged regions extend the used range, as they always have.
    for m in &pres.merges {
        values.touch(m.start_row, m.start_col);
        values.touch(m.end_row, m.end_col);
    }
    let col_widths = values.col_widths();
    let merge_index = MergeIndex::build(&pres.merges);
    let (is_empty, (start_row, start_col, end_row, end_col)) = match values.bounds {
        Some(b) => (false, b),
        None => (true, (0, 0, 0, 0)),
    };
    WorksheetData {
        index: sheet_index,
        name: sheet_name.to_string(),
        is_empty,
        start_row,
        start_col,
        end_row,
        end_col,
        cells: values.cells,
        col_widths,
        merged_regions: pres.merges,
        formula_count: if is_empty { 0 } else { values.formula_count },
        layout: pres.layout,
        style_runs: pres.runs,
        merge_index,
        styles,
    }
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

/// Parity check between the one-pass and two-pass readers (ADR-009 §4.3). Exposed for tests.
#[doc(hidden)]
pub fn reader_parity_report(source: &DataSource, sheet_name: &str) -> Result<Vec<String>> {
    let cancel = CancelToken::new();
    let mut wb = open_calamine(source, "open")?;
    let mut styles = None;
    let one = match read_values_one_pass(&mut wb, sheet_name, &mut styles, &cancel) {
        Ok(v) => v,
        Err(ReadFailure::Fatal(e)) => return Err(e),
        Err(ReadFailure::Calamine(m)) => return Ok(vec![format!("one-pass failed: {m}")]),
    };
    let two = read_values_two_pass(&mut wb, sheet_name, &cancel)?;
    let mut diffs = Vec::new();
    if one.cells.len() != two.cells.len() {
        diffs.push(format!(
            "cell count {} vs {}",
            one.cells.len(),
            two.cells.len()
        ));
    }
    let mut keys: Vec<_> = two.cells.keys().copied().collect();
    keys.sort_unstable();
    for k in keys {
        let b = &two.cells[&k];
        match one.cells.get(&k) {
            None => diffs.push(format!("{k:?} missing in one-pass")),
            Some(a) => {
                if a.value.raw != b.value.raw || a.value.kind != b.value.kind {
                    diffs.push(format!("{k:?} value {:?} vs {:?}", a.value, b.value));
                }
                if a.formula != b.formula {
                    diffs.push(format!("{k:?} formula {:?} vs {:?}", a.formula, b.formula));
                }
            }
        }
    }
    if one.col_widths() != two.col_widths() {
        diffs.push("column width hints differ".to_string());
    }
    if one.bounds != two.bounds || one.formula_count != two.formula_count {
        diffs.push(format!(
            "bounds/formulas {:?}/{} vs {:?}/{}",
            one.bounds, one.formula_count, two.bounds, two.formula_count
        ));
    }
    Ok(diffs)
}
