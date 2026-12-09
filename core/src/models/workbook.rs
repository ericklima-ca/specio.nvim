use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::Arc;

use regex::RegexBuilder;
use serde::{Deserialize, Serialize};
use serde_json::{Map as JsonMap, Number as JsonNumber, Value as JsonValue};

use crate::adapters::delimited::MAX_COLUMNS;
use crate::adapters::xlsx_layout::SheetVisibility;
use crate::errors::{Result, SpecioError};
use crate::models::numfmt::{self, Locale};
use crate::models::presentation::{
    MergeIndex, MergeRectDto, PresentationStyle, SheetLayout, StyleRegistry, StyleRuns,
};
use crate::models::{
    sanitize_multiline, sanitize_single_line, CellKind, CellValue, ColumnSchema, Diagnostic,
    InferredType, InspectedCell, RowLocation, SourceLocation, TableMetadata, ViewportCell,
};
use crate::operations::export::{ExportFormat, ExportOutcome};
use crate::protocol::types::MAX_MESSAGE_BYTES;
use crate::sessions::cancel::CancelToken;
use crate::sources::DataSource;

const REGEX_SIZE_LIMIT: usize = 1 << 20;
const REGEX_DFA_LIMIT: usize = 2 << 20;
const MAX_INSPECT_BYTES: usize = 512 * 1024;
const SAMPLE_ROWS_FOR_DATASET: usize = 1_000;

/// Convert a 0-based Excel column index into column letters (`0 -> "A"`, `25 -> "Z"`, `26 -> "AA"`).
pub fn col_index_to_letters(mut col: usize) -> String {
    let mut chars = Vec::new();
    loop {
        let rem = col % 26;
        chars.push((b'A' + rem as u8) as char);
        if col < 26 {
            break;
        }
        col = col / 26 - 1;
    }
    chars.reverse();
    chars.into_iter().collect()
}

/// Parse Excel column letters (`"A" -> 0`, `"AA" -> 26`, case-insensitive).
pub fn letters_to_col_index(letters: &str) -> Option<usize> {
    if letters.is_empty() || letters.len() > 4 {
        return None;
    }
    let mut acc: usize = 0;
    for b in letters.bytes() {
        let upper = b.to_ascii_uppercase();
        if !upper.is_ascii_uppercase() {
            return None;
        }
        acc = acc
            .checked_mul(26)?
            .checked_add((upper - b'A') as usize + 1)?;
    }
    acc.checked_sub(1)
}

/// Format 0-based `(abs_row, abs_col)` into an Excel coordinate like `"D5"`.
pub fn format_cell_ref(abs_row: usize, abs_col: usize) -> String {
    format!("{}{}", col_index_to_letters(abs_col), abs_row + 1)
}

/// Format 0-based inclusive range into an Excel range ref like `"C4:F12"`.
pub fn format_range_ref(
    start_row: usize,
    start_col: usize,
    end_row: usize,
    end_col: usize,
) -> String {
    format!(
        "{}:{}",
        format_cell_ref(start_row, start_col),
        format_cell_ref(end_row, end_col)
    )
}

/// Parse an Excel cell reference (`"D5"`, `"$C$4"`, `"aa12"`) into 0-based `(abs_row, abs_col)`.
pub fn parse_cell_ref(input: &str) -> Option<(usize, usize)> {
    let cleaned: String = input.trim().chars().filter(|&c| c != '$').collect();
    if cleaned.is_empty() {
        return None;
    }
    let split_idx = cleaned.find(|c: char| c.is_ascii_digit())?;
    let (col_part, row_part) = cleaned.split_at(split_idx);
    let col = letters_to_col_index(col_part)?;
    let row_1based: usize = row_part.parse().ok()?;
    if row_1based == 0 {
        return None;
    }
    Some((row_1based - 1, col))
}

/// Parse an Excel range reference (`"B2:E10"`) into normalized 0-based `(r1, c1, r2, c2)`.
pub fn parse_range_ref(input: &str) -> Option<(usize, usize, usize, usize)> {
    let trimmed = input.trim();
    if let Some((left, right)) = trimmed.split_once(':') {
        let (r1, c1) = parse_cell_ref(left)?;
        let (r2, c2) = parse_cell_ref(right)?;
        Some((r1.min(r2), c1.min(c2), r1.max(r2), c1.max(c2)))
    } else {
        let (r, c) = parse_cell_ref(trimmed)?;
        Some((r, c, r, c))
    }
}

/// Single populated cell inside a sparse worksheet.
#[derive(Debug, Clone)]
pub struct WorksheetCell {
    pub value: CellValue,
    /// Original formula expression (normalized with leading `=`, e.g. `"=B5*C5"`).
    pub formula: Option<String>,
}

impl WorksheetCell {
    pub fn has_formula(&self) -> bool {
        self.formula.is_some()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MergedRegion {
    pub start_row: usize,
    pub start_col: usize,
    pub end_row: usize,
    pub end_col: usize,
    pub range_ref: String,
    pub anchor_ref: String,
}

impl MergedRegion {
    pub fn contains(&self, abs_row: usize, abs_col: usize) -> bool {
        abs_row >= self.start_row
            && abs_row <= self.end_row
            && abs_col >= self.start_col
            && abs_col <= self.end_col
    }

    pub fn is_anchor(&self, abs_row: usize, abs_col: usize) -> bool {
        abs_row == self.start_row && abs_col == self.start_col
    }

    pub fn intersects(&self, r1: usize, c1: usize, r2: usize, c2: usize) -> bool {
        !(self.end_row < r1 || self.start_row > r2 || self.end_col < c1 || self.start_col > c2)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MergeCellInfo {
    pub range_ref: String,
    pub anchor_ref: String,
    pub anchor_row: usize,
    pub anchor_col: usize,
    pub is_anchor: bool,
    /// `"anchor" | "horizontal" | "vertical" | "interior"`
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub anchor_preview: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SheetSummary {
    pub index: usize,
    pub name: String,
    pub loaded: bool,
    pub is_empty: bool,
    pub start_row: usize,
    pub start_col: usize,
    pub end_row: usize,
    pub end_col: usize,
    pub row_count: usize,
    pub col_count: usize,
    pub range_ref: String,
    pub formula_count: usize,
    pub merged_count: usize,
    pub populated_cells: usize,
    /// Tab visibility from the workbook; omitted when visible.
    #[serde(default, skip_serializing_if = "is_visible")]
    pub visibility: SheetVisibility,
}

fn is_visible(v: &SheetVisibility) -> bool {
    *v == SheetVisibility::Visible
}

fn is_zero_u32(v: &u32) -> bool {
    *v == 0
}

fn is_false(v: &bool) -> bool {
    !*v
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookMetadata {
    pub sheet_count: usize,
    pub active_sheet_index: usize,
    pub active_sheet_name: String,
    pub sheets: Vec<SheetSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookColumnDto {
    /// 0-based original Excel column index.
    pub abs_col: usize,
    /// Original Excel column letters (`"A"`, `"C"`, `"AA"`).
    pub letters: String,
    pub suggested_width: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookViewportCell {
    pub abs_col: usize,
    pub cell_ref: String,
    pub cell: ViewportCell,
    pub has_formula: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub formula_preview: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub merge: Option<MergeCellInfo>,
    /// Registry style id (0 = default); explained by `WorkbookViewportData.styles`.
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub style_id: u32,
    /// The value in its number format (display only; B3). Absent for General, unsupported
    /// formats and the semantic view.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub formatted: Option<String>,
    /// `#RRGGBB` from a `[Color]` section of the number format.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub formatted_color: Option<String>,
    /// Multiline sanitized text of a wrap-enabled text cell, newlines kept (B4).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookViewportRow {
    /// 0-based original Excel row index.
    pub abs_row: usize,
    /// 1-based original Excel row number displayed in gutter.
    pub excel_row: usize,
    pub cells: Vec<WorkbookViewportCell>,
    /// Source row height in points, when it differs from the sheet default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height_pt: Option<f64>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub custom_height: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub hidden: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookViewportData {
    pub sheet_index: usize,
    pub sheet_name: String,
    pub is_empty: bool,
    pub start_row: usize,
    pub start_col: usize,
    pub end_row: usize,
    pub end_col: usize,
    pub total_rows: usize,
    pub total_cols: usize,
    pub row_offset: usize,
    pub col_offset: usize,
    pub range_ref: String,
    pub columns: Vec<WorkbookColumnDto>,
    pub rows: Vec<WorkbookViewportRow>,
    /// Styles referenced by this window, keyed by style id (bounded by the window size).
    #[serde(default, skip_serializing_if = "HashMap::is_empty")]
    pub styles: HashMap<u32, PresentationStyle>,
    /// Merged regions intersecting this window, including those anchored outside it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub merges: Vec<MergeRectDto>,
    /// Absolute window origin, present when the request used absolute offsets.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub abs_row_offset: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub abs_col_offset: Option<usize>,
    /// Rows and columns from `A1` to the sheet extent, present with absolute offsets.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extent_rows: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extent_cols: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkbookCellInspection {
    pub sheet_index: usize,
    pub sheet_name: String,
    pub abs_row: usize,
    pub abs_col: usize,
    pub cell_ref: String,
    pub full_ref: String,
    pub cell: InspectedCell,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub formula: Option<String>,
    /// True when the displayed value is the workbook's stored cached formula output (Specio does not recalculate).
    pub is_cached_formula_result: bool,
    pub has_cached_value: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub merge: Option<MergeCellInfo>,
    pub source_path: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WorkbookSearchMode {
    #[default]
    Plain,
    Regex,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkbookSearchQuery {
    pub query: String,
    #[serde(default)]
    pub mode: WorkbookSearchMode,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default = "default_true")]
    pub include_formulas: bool,
    #[serde(default)]
    pub max_matches: Option<usize>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorkbookSearchMatch {
    pub abs_row: usize,
    pub abs_col: usize,
    pub cell_ref: String,
    pub matched_on: String, // "value" | "formula" | "both"
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorkbookSearchOutcome {
    pub matches: Vec<WorkbookSearchMatch>,
    pub total_matches: usize,
    pub truncated: bool,
}

/// Sparse, coordinate-preserving representation of one loaded Excel worksheet.
#[derive(Debug, Clone)]
pub struct WorksheetData {
    pub index: usize,
    pub name: String,
    pub is_empty: bool,
    /// Original 0-based inclusive bounds (NEVER shifted to 0,0).
    pub start_row: usize,
    pub start_col: usize,
    pub end_row: usize,
    pub end_col: usize,
    pub cells: HashMap<(usize, usize), WorksheetCell>,
    pub col_widths: HashMap<usize, usize>,
    pub merged_regions: Vec<MergedRegion>,
    pub formula_count: usize,
    /// Source presentation (ADR-009): sheet layout, explicit cell styles and the merge index.
    pub layout: SheetLayout,
    pub style_runs: StyleRuns,
    pub merge_index: MergeIndex,
    pub styles: Arc<StyleRegistry>,
}

impl WorksheetData {
    /// Effective style id at a cell: explicit cell style, then row style, then column style.
    pub fn style_id_at(&self, abs_row: usize, abs_col: usize) -> u32 {
        if let Some(id) = self.style_runs.style_at(abs_row, abs_col) {
            return id;
        }
        if let Some(row) = self.layout.row_spec(abs_row) {
            if row.style_id != 0 {
                return row.style_id;
            }
        }
        self.layout
            .column_spec(abs_col)
            .map(|c| c.style_id)
            .unwrap_or(0)
    }

    /// Last row and column holding content, styles, merges or layout facts (0-based, inclusive).
    /// Source presentation spans `A1` to this corner.
    pub fn sheet_extent(&self) -> (usize, usize) {
        let (mut r, mut c) = if self.is_empty {
            (0, 0)
        } else {
            (self.end_row, self.end_col)
        };
        if let Some((sr, sc)) = self.style_runs.extent() {
            r = r.max(sr);
            c = c.max(sc);
        }
        let (lr, lc) = self.layout.extent();
        (r.max(lr), c.max(lc))
    }

    pub fn merge_region_at(&self, abs_row: usize, abs_col: usize) -> Option<&MergedRegion> {
        self.merge_index
            .find(&self.merged_regions, abs_row, abs_col)
            .map(|i| &self.merged_regions[i])
    }

    pub fn merge_info_at(&self, abs_row: usize, abs_col: usize) -> Option<MergeCellInfo> {
        let region = self.merge_region_at(abs_row, abs_col)?;
        let is_anchor = region.is_anchor(abs_row, abs_col);
        let role = if is_anchor {
            "anchor"
        } else if abs_row == region.start_row {
            "horizontal"
        } else if abs_col == region.start_col {
            "vertical"
        } else {
            "interior"
        };
        let anchor_preview = if !is_anchor {
            self.cells
                .get(&(region.start_row, region.start_col))
                .and_then(|entry| {
                    if entry.value.kind != CellKind::Blank {
                        let (clean, _) = sanitize_single_line(&entry.value.raw, 120);
                        Some(clean)
                    } else {
                        entry.formula.as_ref().map(|f| {
                            let (clean, _) = sanitize_single_line(f, 120);
                            clean
                        })
                    }
                })
        } else {
            None
        };

        Some(MergeCellInfo {
            range_ref: region.range_ref.clone(),
            anchor_ref: region.anchor_ref.clone(),
            anchor_row: region.start_row,
            anchor_col: region.start_col,
            is_anchor,
            role: role.to_string(),
            anchor_preview,
        })
    }

    pub fn row_count(&self) -> usize {
        if self.is_empty {
            0
        } else {
            self.end_row - self.start_row + 1
        }
    }

    pub fn col_count(&self) -> usize {
        if self.is_empty {
            0
        } else {
            self.end_col - self.start_col + 1
        }
    }

    pub fn range_ref(&self) -> String {
        if self.is_empty {
            "(empty)".to_string()
        } else {
            format_range_ref(self.start_row, self.start_col, self.end_row, self.end_col)
        }
    }

    pub fn summary(&self) -> SheetSummary {
        SheetSummary {
            index: self.index,
            name: self.name.clone(),
            loaded: true,
            is_empty: self.is_empty,
            start_row: self.start_row,
            start_col: self.start_col,
            end_row: self.end_row,
            end_col: self.end_col,
            row_count: self.row_count(),
            col_count: self.col_count(),
            range_ref: self.range_ref(),
            formula_count: self.formula_count,
            merged_count: self.merged_regions.len(),
            populated_cells: self.cells.len(),
            visibility: SheetVisibility::Visible,
        }
    }

    pub fn cell_value_at(&self, abs_row: usize, abs_col: usize) -> CellValue {
        match self.cells.get(&(abs_row, abs_col)) {
            Some(c) => c.value.clone(),
            None => blank_cell(),
        }
    }

    /// Build a virtualized viewport over the worksheet's used bounding box.
    /// `row_offset` and `col_offset` are 0-based offsets relative to `(start_row, start_col)`,
    /// while every returned row/column carries its TRUE original Excel coordinate!
    pub fn viewport(
        &self,
        row_offset: usize,
        row_limit: usize,
        col_offset: usize,
        col_limit: usize,
        max_cell_chars: usize,
    ) -> WorkbookViewportData {
        if self.is_empty {
            return self.empty_viewport();
        }

        let total_rows = self.row_count();
        let total_cols = self.col_count();

        let clamped_row_off = row_offset.min(total_rows);
        let row_end_rel = clamped_row_off.saturating_add(row_limit).min(total_rows);

        let clamped_col_off = col_offset.min(total_cols);
        let col_end_rel = clamped_col_off.saturating_add(col_limit).min(total_cols);

        let rows = (self.start_row + clamped_row_off)..(self.start_row + row_end_rel);
        let cols = (self.start_col + clamped_col_off)..(self.start_col + col_end_rel);
        let mut data = self.build_viewport(rows, cols, max_cell_chars, None);
        data.row_offset = clamped_row_off;
        data.col_offset = clamped_col_off;
        data
    }

    /// Build a viewport over absolute coordinates, from `A1` to [`Self::sheet_extent`].
    /// Source presentation (ADR-009) addresses the sheet this way: rows and columns before the
    /// used range, styled blank cells and frozen bands are all reachable.
    ///
    /// With `locale`, cells with a supported number format also carry `formatted` text.
    pub fn viewport_abs(
        &self,
        abs_row_offset: usize,
        row_limit: usize,
        abs_col_offset: usize,
        col_limit: usize,
        max_cell_chars: usize,
        locale: Option<&Locale>,
    ) -> WorkbookViewportData {
        let (last_row, last_col) = self.sheet_extent();
        let r0 = abs_row_offset.min(last_row + 1);
        let r1 = r0.saturating_add(row_limit).min(last_row + 1);
        let c0 = abs_col_offset.min(last_col + 1);
        let c1 = c0.saturating_add(col_limit).min(last_col + 1);
        let mut data = self.build_viewport(r0..r1, c0..c1, max_cell_chars, locale);
        data.abs_row_offset = Some(r0);
        data.abs_col_offset = Some(c0);
        data.extent_rows = Some(last_row + 1);
        data.extent_cols = Some(last_col + 1);
        if self.is_empty {
            data.is_empty = true;
        }
        data
    }

    fn empty_viewport(&self) -> WorkbookViewportData {
        WorkbookViewportData {
            sheet_index: self.index,
            sheet_name: self.name.clone(),
            is_empty: true,
            start_row: 0,
            start_col: 0,
            end_row: 0,
            end_col: 0,
            total_rows: 0,
            total_cols: 0,
            row_offset: 0,
            col_offset: 0,
            range_ref: "(empty)".to_string(),
            columns: Vec::new(),
            rows: Vec::new(),
            styles: HashMap::new(),
            merges: Vec::new(),
            abs_row_offset: None,
            abs_col_offset: None,
            extent_rows: None,
            extent_cols: None,
        }
    }

    fn build_viewport(
        &self,
        abs_rows: std::ops::Range<usize>,
        abs_cols: std::ops::Range<usize>,
        max_cell_chars: usize,
        locale: Option<&Locale>,
    ) -> WorkbookViewportData {
        let mut columns = Vec::with_capacity(abs_cols.len());
        for abs_col in abs_cols.clone() {
            let letters = col_index_to_letters(abs_col);
            let width = self
                .col_widths
                .get(&abs_col)
                .copied()
                .unwrap_or_else(|| letters.len().max(8))
                .clamp(6, 40);
            columns.push(WorkbookColumnDto {
                abs_col,
                letters,
                suggested_width: width,
            });
        }

        let mut styles: HashMap<u32, PresentationStyle> = HashMap::new();
        let mut rows = Vec::with_capacity(abs_rows.len());
        for abs_row in abs_rows.clone() {
            let mut row_cells = Vec::with_capacity(columns.len());
            for col in &columns {
                let abs_col = col.abs_col;
                let (vp_cell, has_formula, formula_preview) =
                    match self.cells.get(&(abs_row, abs_col)) {
                        Some(entry) => {
                            let fprev = entry.formula.as_ref().map(|f| {
                                let (clean, _) = sanitize_single_line(f, 160);
                                clean
                            });
                            (
                                entry.value.to_viewport_cell(max_cell_chars),
                                entry.has_formula(),
                                fprev,
                            )
                        }
                        None => (
                            ViewportCell {
                                kind: CellKind::Blank,
                                display: String::new(),
                                truncated: false,
                            },
                            false,
                            None,
                        ),
                    };
                let merge = self.merge_info_at(abs_row, abs_col);
                let style_id = self.style_id_at(abs_row, abs_col);
                if style_id != 0 && !styles.contains_key(&style_id) {
                    if let Some(style) = self.styles.get(style_id) {
                        styles.insert(style_id, style.clone());
                    }
                }
                let (mut formatted, mut formatted_color, mut text) = (None, None, None);
                if let (Some(loc), Some(entry)) = (locale, self.cells.get(&(abs_row, abs_col))) {
                    let style = self.styles.get(style_id);
                    let wraps = style.is_some_and(|s| s.wrap);
                    if wraps && entry.value.kind == CellKind::String && !entry.value.raw.is_empty()
                    {
                        // The single-line display folds newlines; wrapped cells need them.
                        let (clean, _) = sanitize_multiline(&entry.value.raw, max_cell_chars * 4);
                        text = Some(clean);
                    }
                    let id = style.and_then(|s| s.num_fmt_id);
                    let code = style.and_then(|s| s.num_fmt.as_deref());
                    if id.is_some() || code.is_some() {
                        if let Some(f) = numfmt::format_cell(&entry.value, id, code, loc) {
                            // Literals in a format code are workbook text: sanitize like values.
                            let (clean, _) = sanitize_single_line(&f.text, max_cell_chars);
                            formatted = Some(clean);
                            formatted_color = f.color.map(str::to_string);
                        }
                    }
                }
                row_cells.push(WorkbookViewportCell {
                    abs_col,
                    cell_ref: format_cell_ref(abs_row, abs_col),
                    cell: vp_cell,
                    has_formula,
                    formula_preview,
                    merge,
                    style_id,
                    formatted,
                    formatted_color,
                    text,
                });
            }
            let spec = self.layout.row_spec(abs_row);
            rows.push(WorkbookViewportRow {
                abs_row,
                excel_row: abs_row + 1,
                cells: row_cells,
                height_pt: spec.and_then(|r| r.height_pt),
                custom_height: spec.is_some_and(|r| r.custom_height),
                hidden: spec.is_some_and(|r| r.hidden),
            });
        }

        let merges = if abs_rows.is_empty() || abs_cols.is_empty() {
            Vec::new()
        } else {
            self.merge_index
                .intersecting(
                    &self.merged_regions,
                    abs_rows.start,
                    abs_cols.start,
                    abs_rows.end - 1,
                    abs_cols.end - 1,
                )
                .into_iter()
                .map(|i| {
                    let m = &self.merged_regions[i];
                    MergeRectDto {
                        r1: m.start_row,
                        c1: m.start_col,
                        r2: m.end_row,
                        c2: m.end_col,
                    }
                })
                .collect()
        };

        WorkbookViewportData {
            sheet_index: self.index,
            sheet_name: self.name.clone(),
            is_empty: self.is_empty,
            start_row: self.start_row,
            start_col: self.start_col,
            end_row: self.end_row,
            end_col: self.end_col,
            total_rows: self.row_count(),
            total_cols: self.col_count(),
            row_offset: 0,
            col_offset: 0,
            range_ref: self.range_ref(),
            columns,
            rows,
            styles,
            merges,
            abs_row_offset: None,
            abs_col_offset: None,
            extent_rows: None,
            extent_cols: None,
        }
    }

    pub fn inspect_cell(
        &self,
        abs_row: usize,
        abs_col: usize,
        source_path: Option<String>,
    ) -> WorkbookCellInspection {
        let cell_ref = format_cell_ref(abs_row, abs_col);
        let full_ref = format!("{}!{}", self.name, cell_ref);
        let merge = self.merge_info_at(abs_row, abs_col);

        let (lookup_r, lookup_c) = match &merge {
            Some(m) if !m.is_anchor => (m.anchor_row, m.anchor_col),
            _ => (abs_row, abs_col),
        };

        let (val, formula) = match self.cells.get(&(lookup_r, lookup_c)) {
            Some(entry) => (entry.value.clone(), entry.formula.clone()),
            None => (blank_cell(), None),
        };

        let is_formula = formula.is_some();
        let has_cached_value = val.kind != CellKind::Blank;
        let byte_len = val.raw.len();
        let (display, truncated) = sanitize_multiline(&val.raw, MAX_INSPECT_BYTES);
        let raw_bounded = if byte_len <= MAX_INSPECT_BYTES {
            val.raw.clone()
        } else {
            let mut cut = MAX_INSPECT_BYTES;
            while cut > 0 && !val.raw.is_char_boundary(cut) {
                cut -= 1;
            }
            val.raw[..cut].to_string()
        };

        WorkbookCellInspection {
            sheet_index: self.index,
            sheet_name: self.name.clone(),
            abs_row,
            abs_col,
            cell_ref,
            full_ref,
            cell: InspectedCell {
                kind: val.kind,
                display,
                raw: raw_bounded,
                truncated,
                byte_len,
                diagnostic: val.diagnostic,
            },
            formula,
            is_cached_formula_result: is_formula,
            has_cached_value,
            merge,
            source_path,
        }
    }

    pub fn search(
        &self,
        query: &WorkbookSearchQuery,
        cancel: &CancelToken,
    ) -> Result<WorkbookSearchOutcome> {
        if query.query.is_empty() || self.is_empty {
            return Ok(WorkbookSearchOutcome {
                matches: Vec::new(),
                total_matches: 0,
                truncated: false,
            });
        }

        let max_matches = query.max_matches.unwrap_or(5_000).clamp(1, 20_000);
        let regex = if query.mode == WorkbookSearchMode::Regex {
            let re = RegexBuilder::new(&query.query)
                .case_insensitive(!query.case_sensitive)
                .size_limit(REGEX_SIZE_LIMIT)
                .dfa_size_limit(REGEX_DFA_LIMIT)
                .build()
                .map_err(|e| SpecioError::InvalidRegex(e.to_string()))?;
            Some(re)
        } else {
            None
        };
        let needle_lower = query.query.to_lowercase();

        let is_hit = |s: &str| -> bool {
            match &regex {
                Some(re) => re.is_match(s),
                None => {
                    if query.case_sensitive {
                        s.contains(&query.query)
                    } else {
                        s.to_lowercase().contains(&needle_lower)
                    }
                }
            }
        };

        let mut entries: Vec<((usize, usize), &WorksheetCell)> =
            self.cells.iter().map(|(&k, v)| (k, v)).collect();
        entries.sort_unstable_by_key(|&(coord, _)| coord);

        let mut matches = Vec::new();
        let mut total_matches = 0usize;
        let mut truncated = false;

        for (i, ((abs_row, abs_col), entry)) in entries.into_iter().enumerate() {
            if i.is_multiple_of(4096) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            let val_hit = entry.value.kind != CellKind::Blank && is_hit(&entry.value.raw);
            let form_hit =
                query.include_formulas && entry.formula.as_deref().map(&is_hit).unwrap_or(false);

            if val_hit || form_hit {
                total_matches += 1;
                if matches.len() < max_matches {
                    let matched_on = match (val_hit, form_hit) {
                        (true, true) => "both",
                        (true, false) => "value",
                        _ => "formula",
                    };
                    matches.push(WorkbookSearchMatch {
                        abs_row,
                        abs_col,
                        cell_ref: format_cell_ref(abs_row, abs_col),
                        matched_on: matched_on.to_string(),
                    });
                } else {
                    truncated = true;
                }
            }
        }

        Ok(WorkbookSearchOutcome {
            matches,
            total_matches,
            truncated,
        })
    }

    pub fn export_range(
        &self,
        source: &DataSource,
        format: ExportFormat,
        bounds: (usize, usize, usize, usize),
        include_header: bool,
        destination: Option<&str>,
    ) -> Result<ExportOutcome> {
        let (r1, c1, r2, c2) = bounds;
        let (sr, er) = (r1.min(r2), r1.max(r2));
        let (sc, ec) = (c1.min(c2), c1.max(c2));
        let row_count = er - sr + 1;
        let col_count = ec - sc + 1;

        if row_count.saturating_mul(col_count) > 2_000_000 {
            return Err(SpecioError::ResourceLimit(
                "export selection exceeds 2,000,000 cells".into(),
            ));
        }

        let content = match format {
            ExportFormat::Csv => self.export_delimited(sr, sc, er, ec, b',', include_header)?,
            ExportFormat::Tsv => self.export_delimited(sr, sc, er, ec, b'\t', include_header)?,
            ExportFormat::Json => self.export_json(sr, sc, er, ec, include_header)?,
        };

        let byte_len = content.len();
        if let Some(dest) = destination {
            if dest.trim().is_empty() {
                return Err(SpecioError::InvalidRequest(
                    "export destination path cannot be empty".into(),
                ));
            }
            let dest_path = PathBuf::from(dest);
            if let Some(src) = source.path() {
                let same = match (fs::canonicalize(src), fs::canonicalize(&dest_path)) {
                    (Ok(a), Ok(b)) => a == b,
                    _ => src == dest_path.as_path(),
                };
                if same {
                    return Err(SpecioError::PermissionDenied(
                        "refusing to overwrite the active workbook file; choose a different export destination".into(),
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
            let inline_limit = MAX_MESSAGE_BYTES - 64 * 1024;
            if byte_len > inline_limit {
                return Err(SpecioError::ResourceLimit(
                    "inline export exceeds RPC limit; export to a file path instead".into(),
                ));
            }
            Ok(ExportOutcome {
                content: Some(content),
                destination: None,
                row_count,
                byte_len,
            })
        }
    }

    fn export_delimited(
        &self,
        sr: usize,
        sc: usize,
        er: usize,
        ec: usize,
        delimiter: u8,
        include_header: bool,
    ) -> Result<String> {
        let mut wtr = csv::WriterBuilder::new()
            .delimiter(delimiter)
            .from_writer(Vec::new());

        if include_header {
            let cols: Vec<String> = (sc..=ec).map(col_index_to_letters).collect();
            wtr.write_record(&cols)
                .map_err(|e| SpecioError::Internal(format!("export write failed: {e}")))?;
        }

        for r in sr..=er {
            let fields: Vec<String> = (sc..=ec)
                .map(|c| match self.cells.get(&(r, c)) {
                    Some(entry) if entry.value.kind != CellKind::Blank => entry.value.raw.clone(),
                    _ => String::new(),
                })
                .collect();
            wtr.write_record(&fields)
                .map_err(|e| SpecioError::Internal(format!("export write failed: {e}")))?;
        }

        let bytes = wtr
            .into_inner()
            .map_err(|e| SpecioError::Internal(format!("export flush failed: {e}")))?;
        String::from_utf8(bytes)
            .map_err(|e| SpecioError::Internal(format!("export utf-8 failed: {e}")))
    }

    fn export_json(
        &self,
        sr: usize,
        sc: usize,
        er: usize,
        ec: usize,
        use_first_row_as_header: bool,
    ) -> Result<String> {
        let (headers, data_start) = if use_first_row_as_header && er > sr {
            let hdrs = (sc..=ec)
                .map(|c| {
                    let v = self.cell_value_at(sr, c);
                    let trimmed = v.raw.trim();
                    if v.kind == CellKind::Blank || trimmed.is_empty() {
                        col_index_to_letters(c)
                    } else {
                        trimmed.to_string()
                    }
                })
                .collect::<Vec<_>>();
            (hdrs, sr + 1)
        } else {
            ((sc..=ec).map(col_index_to_letters).collect(), sr)
        };

        let mut arr = Vec::with_capacity(er - data_start + 1);
        for r in data_start..=er {
            let mut obj = JsonMap::with_capacity(headers.len());
            for (offset, key) in headers.iter().enumerate() {
                let v = self.cell_value_at(r, sc + offset);
                let jv = match v.kind {
                    CellKind::Blank | CellKind::Null | CellKind::Missing => JsonValue::Null,
                    CellKind::Empty => JsonValue::String(String::new()),
                    CellKind::Boolean => JsonValue::Bool(v.bool_val.unwrap_or(false)),
                    CellKind::Integer => v
                        .int_val
                        .map(|i| JsonValue::Number(JsonNumber::from(i)))
                        .unwrap_or_else(|| JsonValue::String(v.raw)),
                    CellKind::Float => v
                        .float_val
                        .and_then(JsonNumber::from_f64)
                        .map(JsonValue::Number)
                        .unwrap_or_else(|| JsonValue::String(v.raw)),
                    _ => JsonValue::String(v.raw),
                };
                obj.insert(key.clone(), jv);
            }
            arr.push(JsonValue::Object(obj));
        }

        serde_json::to_string_pretty(&arr)
            .map_err(|e| SpecioError::Internal(format!("json export failed: {e}")))
    }
}

/// Most worksheets kept loaded at once, the active one included.
pub const MAX_LOADED_SHEETS: usize = 8;
/// Most populated cells the inactive loaded worksheets may hold together: as many as one sheet
/// may hold, so a full-size data sheet stays loaded while a summary sheet is viewed. Sheets past
/// it are dropped and load again when selected; the active sheet is never dropped (design §10,
/// F4).
pub const INACTIVE_SHEET_CELL_BUDGET: usize = crate::adapters::xlsx::MAX_POPULATED_CELLS_PER_SHEET;

/// Multi-sheet workbook model with lazy on-demand worksheet loading.
#[derive(Debug, Clone)]
pub struct WorkbookDocument {
    pub source: DataSource,
    pub sheet_names: Vec<String>,
    pub active_sheet: usize,
    pub loaded_sheets: HashMap<usize, Arc<WorksheetData>>,
    /// Loaded sheet indices, least recently selected first.
    pub sheet_lru: Vec<usize>,
    pub diagnostics: Vec<Diagnostic>,
    /// Workbook style registry shared by every loaded sheet (ADR-009).
    pub styles: Arc<StyleRegistry>,
    /// Tab visibility per sheet, in workbook order.
    pub sheet_visibility: Vec<SheetVisibility>,
}

impl WorkbookDocument {
    pub fn metadata(&self) -> WorkbookMetadata {
        let sheets = self
            .sheet_names
            .iter()
            .enumerate()
            .map(|(idx, name)| {
                let visibility = self.sheet_visibility.get(idx).copied().unwrap_or_default();
                if let Some(ws) = self.loaded_sheets.get(&idx) {
                    SheetSummary {
                        visibility,
                        ..ws.summary()
                    }
                } else {
                    SheetSummary {
                        index: idx,
                        name: name.clone(),
                        loaded: false,
                        is_empty: false,
                        start_row: 0,
                        start_col: 0,
                        end_row: 0,
                        end_col: 0,
                        row_count: 0,
                        col_count: 0,
                        range_ref: "(not loaded)".to_string(),
                        formula_count: 0,
                        merged_count: 0,
                        populated_cells: 0,
                        visibility,
                    }
                }
            })
            .collect();

        WorkbookMetadata {
            sheet_count: self.sheet_names.len(),
            active_sheet_index: self.active_sheet,
            active_sheet_name: self
                .sheet_names
                .get(self.active_sheet)
                .cloned()
                .unwrap_or_default(),
            sheets,
        }
    }

    pub fn active_worksheet(&self) -> Option<Arc<WorksheetData>> {
        self.loaded_sheets.get(&self.active_sheet).cloned()
    }

    /// Make `idx` the active sheet, keeping `ws` when it was just loaded, then drop the least
    /// recently selected inactive sheets past `MAX_LOADED_SHEETS` or the cell budget.
    /// Returns the dropped indices.
    pub fn select_sheet(&mut self, idx: usize, ws: Option<Arc<WorksheetData>>) -> Vec<usize> {
        if let Some(ws) = ws {
            self.loaded_sheets.insert(idx, ws);
        }
        self.active_sheet = idx;
        self.sheet_lru
            .retain(|&i| i != idx && self.loaded_sheets.contains_key(&i));
        self.sheet_lru.push(idx);
        self.evict_sheets(MAX_LOADED_SHEETS, INACTIVE_SHEET_CELL_BUDGET)
    }

    /// Before loading a sheet that will become active: drop the least recently selected sheets
    /// other than the active one until the loaded sheets, which will all be inactive, fit the
    /// budget and leave room for one more. Returns the dropped indices.
    pub fn make_room_for_load(&mut self) -> Vec<usize> {
        self.evict(MAX_LOADED_SHEETS - 1, INACTIVE_SHEET_CELL_BUDGET, true)
    }

    fn evict_sheets(&mut self, max_sheets: usize, cell_budget: usize) -> Vec<usize> {
        self.evict(max_sheets, cell_budget, false)
    }

    /// Drop least recently selected sheets, never the active one, while more than `max_sheets`
    /// are loaded or the counted cells pass `cell_budget`. The active sheet's cells count only
    /// when `count_active`.
    fn evict(&mut self, max_sheets: usize, cell_budget: usize, count_active: bool) -> Vec<usize> {
        let mut inactive_cells: usize = self
            .loaded_sheets
            .iter()
            .filter(|(i, _)| count_active || **i != self.active_sheet)
            .map(|(_, ws)| ws.cells.len())
            .sum();
        let mut dropped = Vec::new();
        let mut k = 0;
        while k < self.sheet_lru.len()
            && (self.loaded_sheets.len() > max_sheets.max(1) || inactive_cells > cell_budget)
        {
            let idx = self.sheet_lru[k];
            if idx == self.active_sheet {
                k += 1;
                continue;
            }
            self.sheet_lru.remove(k);
            if let Some(ws) = self.loaded_sheets.remove(&idx) {
                inactive_cells -= ws.cells.len();
                dropped.push(idx);
            }
        }
        dropped
    }
}

/// Read-only Dataset Mode projection derived from a selected worksheet range.
/// Never alters the underlying workbook or shifts original cell coordinates.
#[derive(Debug, Clone)]
pub struct WorksheetTable {
    pub source: DataSource,
    pub worksheet: Arc<WorksheetData>,
    pub start_row: usize,
    pub start_col: usize,
    pub end_row: usize,
    pub end_col: usize,
    pub has_header: bool,
    pub data_start_row: usize,
    pub columns: Vec<ColumnSchema>,
    pub diagnostics: Vec<Diagnostic>,
    pub sampled_rows: usize,
}

impl WorksheetTable {
    pub fn from_range(
        source: DataSource,
        worksheet: Arc<WorksheetData>,
        r1: usize,
        c1: usize,
        r2: usize,
        c2: usize,
        has_header_opt: Option<bool>,
    ) -> Result<Self> {
        if worksheet.is_empty {
            return Err(SpecioError::InvalidRequest(format!(
                "worksheet '{}' is empty",
                worksheet.name
            )));
        }
        let (sr, er) = (r1.min(r2), r1.max(r2));
        let (sc, ec) = (c1.min(c2), c1.max(c2));
        let col_count = ec - sc + 1;
        if col_count > MAX_COLUMNS {
            return Err(SpecioError::ResourceLimit(format!(
                "range has {col_count} columns, exceeding maximum allowed ({MAX_COLUMNS})"
            )));
        }

        // Heuristic header detection when `has_header_opt` is None
        let has_header = match has_header_opt {
            Some(explicit) => explicit,
            None => {
                if er == sr {
                    false
                } else {
                    let first_row_all_strings_or_blank = (sc..=ec).all(|c| {
                        matches!(
                            worksheet.cell_value_at(sr, c).kind,
                            CellKind::String | CellKind::Blank | CellKind::Empty
                        )
                    });
                    let first_row_has_non_blank =
                        (sc..=ec).any(|c| worksheet.cell_value_at(sr, c).kind == CellKind::String);
                    first_row_all_strings_or_blank && first_row_has_non_blank
                }
            }
        };

        let data_start_row = if has_header { sr + 1 } else { sr };

        let mut raw_names = Vec::with_capacity(col_count);
        for c in sc..=ec {
            let name = if has_header {
                let cell = worksheet.cell_value_at(sr, c);
                let trimmed = cell.raw.trim();
                if cell.kind == CellKind::Blank || trimmed.is_empty() {
                    col_index_to_letters(c)
                } else {
                    trimmed.to_string()
                }
            } else {
                col_index_to_letters(c)
            };
            raw_names.push(name);
        }

        // Deduplicate column names cleanly
        let mut counts: HashMap<String, usize> = HashMap::new();
        let mut names = Vec::with_capacity(col_count);
        for n in &raw_names {
            let entry = counts.entry(n.clone()).or_insert(0);
            *entry += 1;
            if *entry == 1 {
                names.push(n.clone());
            } else {
                names.push(format!("{n}_{}", *entry));
            }
        }

        let total_data_rows = if data_start_row <= er {
            er - data_start_row + 1
        } else {
            0
        };
        let sampled_rows = total_data_rows.min(SAMPLE_ROWS_FOR_DATASET);

        let mut columns = Vec::with_capacity(col_count);
        for offset in 0..col_count {
            let abs_col = sc + offset;
            let mut seen_int = false;
            let mut seen_float = false;
            let mut seen_bool = false;
            let mut seen_date = false;
            let mut seen_str = false;
            let mut nullable = false;
            let mut width = names[offset].chars().count().max(6);

            for r_off in 0..sampled_rows {
                let cell = worksheet.cell_value_at(data_start_row + r_off, abs_col);
                match cell.kind {
                    CellKind::Integer => seen_int = true,
                    CellKind::Float => seen_float = true,
                    CellKind::Boolean => seen_bool = true,
                    CellKind::Date | CellKind::DateTime => seen_date = true,
                    CellKind::Blank | CellKind::Null | CellKind::Empty | CellKind::Missing => {
                        nullable = true
                    }
                    _ => seen_str = true,
                }
                let w = cell.raw.chars().count().min(40);
                if w > width {
                    width = w;
                }
            }

            let numeric = seen_int || seen_float;
            let cats = (numeric as u8) + (seen_bool as u8) + (seen_date as u8) + (seen_str as u8);
            let inferred_type = if cats == 0 {
                InferredType::Null
            } else if cats > 1 {
                InferredType::Mixed
            } else if seen_float {
                InferredType::Float
            } else if seen_int {
                InferredType::Integer
            } else if seen_bool {
                InferredType::Boolean
            } else if seen_date {
                InferredType::Date
            } else {
                InferredType::String
            };

            columns.push(ColumnSchema {
                index: offset,
                name: names[offset].clone(),
                original_name: raw_names[offset].clone(),
                inferred_type,
                suggested_width: width.clamp(6, 40),
                nullable,
            });
        }

        let range_label = format!("{}!{}", worksheet.name, format_range_ref(sr, sc, er, ec));
        let mut diagnostics = vec![Diagnostic {
            level: "info".to_string(),
            message: format!(
                "Dataset mode derived from {range_label} (read-only view; workbook unchanged)"
            ),
            line: None,
        }];
        let overlapping_merges = worksheet
            .merged_regions
            .iter()
            .filter(|m| m.intersects(sr, sc, er, ec))
            .count();
        if overlapping_merges > 0 {
            diagnostics.push(Diagnostic {
                level: "warn".to_string(),
                message: format!(
                    "Range overlaps {overlapping_merges} merged cell region(s); merged values appear on their top-left anchor cell"
                ),
                line: None,
            });
        }

        Ok(Self {
            source,
            worksheet,
            start_row: sr,
            start_col: sc,
            end_row: er,
            end_col: ec,
            has_header,
            data_start_row,
            columns,
            diagnostics,
            sampled_rows,
        })
    }

    pub fn row_count(&self) -> usize {
        if self.data_start_row <= self.end_row {
            self.end_row - self.data_start_row + 1
        } else {
            0
        }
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
            delimiter: format!(
                "{}!{}",
                self.worksheet.name,
                format_range_ref(self.start_row, self.start_col, self.end_row, self.end_col)
            ),
            has_header: self.has_header,
            had_bom: false,
            sampled_rows: self.sampled_rows,
            ragged_rows: 0,
        }
    }

    pub fn source_location(&self, record_index: usize) -> Option<SourceLocation> {
        if record_index >= self.row_count() {
            return None;
        }
        let abs_row = self.data_start_row + record_index;
        Some(SourceLocation {
            path: self.source.path().map(|p| p.to_string_lossy().to_string()),
            line: (abs_row + 1) as u64, // True 1-based Excel row number!
            byte_offset: 0,
        })
    }

    pub fn read_row(&self, record_index: usize) -> Result<Vec<CellValue>> {
        if record_index >= self.row_count() {
            return Err(SpecioError::OutOfRange(format!(
                "dataset row {record_index} out of range"
            )));
        }
        let abs_row = self.data_start_row + record_index;
        Ok((self.start_col..=self.end_col)
            .map(|abs_col| self.worksheet.cell_value_at(abs_row, abs_col))
            .collect())
    }

    pub fn read_rows(
        &self,
        record_indices: &[usize],
    ) -> Result<Vec<(RowLocation, Vec<CellValue>)>> {
        let mut out = Vec::with_capacity(record_indices.len());
        for &rec_idx in record_indices {
            let cells = self.read_row(rec_idx)?;
            let abs_row = self.data_start_row + rec_idx;
            out.push((
                RowLocation {
                    byte_offset: 0,
                    byte_len: 0,
                    line: (abs_row + 1) as u64,
                    record_index: rec_idx as u64,
                },
                cells,
            ));
        }
        Ok(out)
    }

    pub fn read_cell(&self, record_index: usize, col_index: usize) -> CellValue {
        if record_index >= self.row_count() || col_index >= self.col_count() {
            return blank_cell();
        }
        self.worksheet.cell_value_at(
            self.data_start_row + record_index,
            self.start_col + col_index,
        )
    }
}

pub fn blank_cell() -> CellValue {
    CellValue {
        kind: CellKind::Blank,
        raw: String::new(),
        int_val: None,
        float_val: None,
        bool_val: None,
        diagnostic: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_excel_column_letters_and_refs_accurately() {
        assert_eq!(col_index_to_letters(0), "A");
        assert_eq!(col_index_to_letters(2), "C");
        assert_eq!(col_index_to_letters(25), "Z");
        assert_eq!(col_index_to_letters(26), "AA");
        assert_eq!(col_index_to_letters(701), "ZZ");
        assert_eq!(col_index_to_letters(702), "AAA");

        assert_eq!(letters_to_col_index("A"), Some(0));
        assert_eq!(letters_to_col_index("aa"), Some(26));
        assert_eq!(letters_to_col_index("ZZ"), Some(701));
        assert_eq!(letters_to_col_index("AAA"), Some(702));

        assert_eq!(format_cell_ref(4, 3), "D5");
        assert_eq!(parse_cell_ref("D5"), Some((4, 3)));
        assert_eq!(parse_cell_ref("$C$4"), Some((3, 2)));
        assert_eq!(parse_range_ref("B2:E10"), Some((1, 1, 9, 4)));
        assert_eq!(parse_range_ref("E10:B2"), Some((1, 1, 9, 4)));
    }

    fn sheet(index: usize, cells: usize) -> Arc<WorksheetData> {
        let cells = (0..cells)
            .map(|r| {
                (
                    (r, 0),
                    WorksheetCell {
                        value: blank_cell(),
                        formula: None,
                    },
                )
            })
            .collect();
        Arc::new(WorksheetData {
            index,
            name: format!("S{index}"),
            is_empty: false,
            start_row: 0,
            start_col: 0,
            end_row: 0,
            end_col: 0,
            cells,
            col_widths: HashMap::new(),
            merged_regions: Vec::new(),
            formula_count: 0,
            layout: SheetLayout::default(),
            style_runs: StyleRuns::default(),
            merge_index: MergeIndex::default(),
            styles: Arc::new(StyleRegistry::default()),
        })
    }

    fn workbook(sheets: usize) -> WorkbookDocument {
        WorkbookDocument {
            source: DataSource::Buffer {
                name: "t.xlsx".into(),
                path: None,
                bytes: Arc::from(Vec::new()),
            },
            sheet_names: (0..sheets).map(|i| format!("S{i}")).collect(),
            active_sheet: 0,
            loaded_sheets: HashMap::from([(0, sheet(0, 1))]),
            sheet_lru: vec![0],
            diagnostics: Vec::new(),
            styles: Arc::new(StyleRegistry::default()),
            sheet_visibility: Vec::new(),
        }
    }

    #[test]
    fn keeps_at_most_max_loaded_sheets_dropping_the_least_recent() {
        let mut wb = workbook(MAX_LOADED_SHEETS + 2);
        for i in 1..MAX_LOADED_SHEETS {
            assert!(wb.select_sheet(i, Some(sheet(i, 1))).is_empty());
        }
        // Back to sheet 0: it becomes the most recent, so sheet 1 goes first.
        assert!(wb.select_sheet(0, None).is_empty());
        let n = MAX_LOADED_SHEETS;
        assert_eq!(wb.select_sheet(n, Some(sheet(n, 1))), vec![1]);
        assert_eq!(wb.select_sheet(n + 1, Some(sheet(n + 1, 1))), vec![2]);
        assert_eq!(wb.loaded_sheets.len(), MAX_LOADED_SHEETS);
        assert!(wb.loaded_sheets.contains_key(&0));
        assert_eq!(wb.active_sheet, n + 1);
        assert_eq!(wb.metadata().sheets[1].range_ref, "(not loaded)");
    }

    #[test]
    fn bounds_the_cells_of_inactive_sheets_but_never_drops_the_active_one() {
        let big = INACTIVE_SHEET_CELL_BUDGET / 2 + 1;
        let mut wb = workbook(4);
        assert!(wb.select_sheet(1, Some(sheet(1, big))).is_empty());
        // Sheet 1 is now inactive, within the budget.
        assert!(wb.select_sheet(2, Some(sheet(2, big))).is_empty());
        // Sheets 1 and 2 together are past it: the least recent go, in order, until within it
        // (sheet 0 first; reloading a small sheet is cheap).
        assert_eq!(wb.select_sheet(3, Some(sheet(3, 1))), vec![0, 1]);
        assert!(wb.loaded_sheets.contains_key(&2));
        // An active sheet past the budget stays.
        let mut wb = workbook(2);
        wb.select_sheet(1, Some(sheet(1, INACTIVE_SHEET_CELL_BUDGET + 5)));
        assert!(wb.loaded_sheets.contains_key(&1));
        // Leaving it makes it inactive, and it is dropped.
        assert_eq!(wb.select_sheet(0, None), vec![1]);
        assert_eq!(wb.sheet_lru, vec![0]);
    }

    #[test]
    fn makes_room_before_a_load_without_dropping_the_active_sheet() {
        let big = INACTIVE_SHEET_CELL_BUDGET / 2 + 1;
        let mut wb = workbook(4);
        wb.select_sheet(1, Some(sheet(1, big)));
        wb.select_sheet(2, Some(sheet(2, big)));
        // Sheets 0, 1 and 2 would all be inactive after loading sheet 3: 0 and 1 go now, and
        // the active sheet 2 stays even though it alone is most of the budget.
        assert_eq!(wb.make_room_for_load(), vec![0, 1]);
        assert_eq!(wb.loaded_sheets.len(), 1);
        assert!(wb.loaded_sheets.contains_key(&2));
        // Already within: nothing goes.
        let mut wb = workbook(3);
        wb.select_sheet(1, Some(sheet(1, 10)));
        assert!(wb.make_room_for_load().is_empty());
    }
}
