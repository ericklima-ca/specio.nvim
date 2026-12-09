//! Source presentation metadata for workbook sheets (ADR-009).
//!
//! These types carry facts read from the workbook, in source units: column widths in Excel
//! character units, row heights in points, colors as `#RRGGBB`. Terminal geometry is computed by
//! the frontend. Nothing here changes a cell value, so copy, search and export never see it.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::models::workbook::MergedRegion;
use crate::models::Diagnostic;

/// Excel sheet limits; coordinates beyond them are malformed input and are dropped.
pub const MAX_EXCEL_ROWS: usize = 1_048_576;
pub const MAX_EXCEL_COLS: usize = 16_384;
/// Excel caps `cellXfs` at 64,000 entries; anything above this cap maps to the default style.
pub const MAX_STYLE_PALETTE: usize = 65_536;
/// Per-sheet cap on style runs (populated plus styled blank cells, run-length encoded per row).
pub const MAX_STYLE_RUNS: usize = 3_000_000;
pub const MAX_COLUMN_SPECS: usize = MAX_EXCEL_COLS;
pub const MAX_ROW_SPECS: usize = MAX_EXCEL_ROWS;
pub const MAX_MERGES: usize = 1_000_000;
pub const MAX_HIDDEN_ROW_RUNS: usize = 100_000;
/// Excel's own limits: 255 characters of width and 409 points of height.
pub const MAX_COL_WIDTH: f64 = 255.0;
pub const MAX_ROW_HEIGHT_PT: f64 = 409.0;

/// Rows per merge-index bucket, and the tallest merge (in buckets) indexed per bucket.
const MERGE_BLOCK_ROWS: usize = 64;
const MAX_MERGE_BLOCK_SPAN: usize = 16;

fn is_false(v: &bool) -> bool {
    !*v
}

fn is_zero_u8(v: &u8) -> bool {
    *v == 0
}

fn is_zero_u32(v: &u32) -> bool {
    *v == 0
}

/// One border edge: an OOXML style name (`thin`, `medium`, `double`...) and an optional color.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct BorderEdge {
    pub style: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
}

/// Terminal-relevant subset of one `cellXfs` entry. Fields at their default are omitted on the
/// wire, so the default style serializes as `{}`.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct PresentationStyle {
    /// Font color; `None` means automatic (the workbook's default text color).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fg: Option<String>,
    /// Fill color of a solid or patterned fill.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bg: Option<String>,
    /// Fill pattern name when it is not `solid` (rendered with the pattern's foreground color).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pattern: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub bold: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub italic: bool,
    /// `single`, `double`, `single_accounting` or `double_accounting`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub underline: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub strike: bool,
    /// `left`, `center`, `right`, `fill`, `justify`, `distributed` or `center_continuous`;
    /// `None` is Excel's General alignment (text left, numbers right).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub halign: Option<String>,
    /// `top`, `center`, `justify` or `distributed`; `None` is bottom.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub valign: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub wrap: bool,
    #[serde(default, skip_serializing_if = "is_zero_u8")]
    pub indent: u8,
    #[serde(default, skip_serializing_if = "is_false")]
    pub shrink: bool,
    /// Text rotation in degrees (`"90"`) or `"stacked"`; rendered horizontally.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rotation: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub border_left: Option<BorderEdge>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub border_right: Option<BorderEdge>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub border_top: Option<BorderEdge>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub border_bottom: Option<BorderEdge>,
    /// Diagonal borders are not drawn; the Inspector reports them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub border_diagonal: Option<BorderEdge>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub num_fmt_id: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub num_fmt: Option<String>,
    /// Font family and size, only when they differ from the workbook default (Inspector only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_size: Option<f64>,
}

impl PresentationStyle {
    pub fn is_default(&self) -> bool {
        *self == PresentationStyle::default()
    }

    /// Whether a General-format numeric value in this style should render as a date.
    pub fn has_number_format(&self) -> bool {
        self.num_fmt_id.is_some_and(|id| id != 0) || self.num_fmt.is_some()
    }
}

/// Workbook-level style registry: `cellXfs` entries deduplicated by visual content.
///
/// `style_id` 0 is the default style. Ids are stable for one source revision because the
/// registry is rebuilt deterministically from the same palette.
#[derive(Debug, Clone, Default)]
pub struct StyleRegistry {
    styles: Vec<PresentationStyle>,
    xf_to_id: Vec<u32>,
    /// Font of `cellXfs[0]`, the workbook's Normal style.
    pub default_font_name: Option<String>,
    pub default_font_size: Option<f64>,
    /// Text color of the Normal style; cells with this color are treated as automatic.
    pub default_fg: Option<String>,
}

impl StyleRegistry {
    /// Build from converted palette entries in `cellXfs` order. Entries past
    /// [`MAX_STYLE_PALETTE`] map to the default style.
    pub fn from_palette(
        palette: Vec<PresentationStyle>,
        default_font_name: Option<String>,
        default_font_size: Option<f64>,
        default_fg: Option<String>,
    ) -> Self {
        let mut styles = vec![PresentationStyle::default()];
        let mut index: HashMap<String, u32> = HashMap::new();
        index.insert(format!("{:?}", styles[0]), 0);
        let mut xf_to_id = Vec::with_capacity(palette.len().min(MAX_STYLE_PALETTE));
        for style in palette.into_iter().take(MAX_STYLE_PALETTE) {
            let key = format!("{style:?}");
            let id = *index.entry(key).or_insert_with(|| {
                styles.push(style);
                (styles.len() - 1) as u32
            });
            xf_to_id.push(id);
        }
        Self {
            styles,
            xf_to_id,
            default_font_name,
            default_font_size,
            default_fg,
        }
    }

    /// Registry style id for a raw `cellXfs` index; unknown or malformed indices map to 0.
    pub fn id_for_xf(&self, xf: u32) -> u32 {
        self.xf_to_id.get(xf as usize).copied().unwrap_or(0)
    }

    pub fn get(&self, id: u32) -> Option<&PresentationStyle> {
        self.styles.get(id as usize)
    }

    pub fn len(&self) -> usize {
        self.styles.len()
    }

    pub fn is_empty(&self) -> bool {
        self.styles.len() <= 1
    }

    pub fn palette_len(&self) -> usize {
        self.xf_to_id.len()
    }
}

/// A run of cells in one row sharing a style (`start_col..=end_col`, 0-based).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StyleRun {
    pub row: u32,
    pub start_col: u32,
    pub end_col: u32,
    pub style_id: u32,
}

/// Explicit cell style ids of one sheet, run-length encoded per row and sorted by position.
/// Covers populated cells and styled blank cells (fills on empty cells, merge interiors).
#[derive(Debug, Clone, Default)]
pub struct StyleRuns {
    runs: Vec<StyleRun>,
}

impl StyleRuns {
    /// Build from runs in any order; sorts them by `(row, start_col)`.
    pub fn from_runs(mut runs: Vec<StyleRun>) -> Self {
        if !runs
            .windows(2)
            .all(|w| (w[0].row, w[0].start_col) <= (w[1].row, w[1].start_col))
        {
            runs.sort_by_key(|r| (r.row, r.start_col));
        }
        runs.shrink_to_fit();
        Self { runs }
    }

    /// The explicit style of a cell element at `(row, col)`, if the sheet has one.
    pub fn style_at(&self, row: usize, col: usize) -> Option<u32> {
        let (row, col) = (u32::try_from(row).ok()?, u32::try_from(col).ok()?);
        let idx = self
            .runs
            .partition_point(|r| (r.row, r.start_col) <= (row, col));
        let run = self.runs.get(idx.checked_sub(1)?)?;
        (run.row == row && col <= run.end_col).then_some(run.style_id)
    }

    /// Last row and column holding an explicit non-default style, for the sheet extent.
    pub fn extent(&self) -> Option<(usize, usize)> {
        let mut out: Option<(usize, usize)> = None;
        for r in self.runs.iter().filter(|r| r.style_id != 0) {
            let (mr, mc) = out.unwrap_or((0, 0));
            out = Some((mr.max(r.row as usize), mc.max(r.end_col as usize)));
        }
        out
    }

    pub fn len(&self) -> usize {
        self.runs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.runs.is_empty()
    }
}

/// One `<col>` range, 0-based inclusive, with its width in Excel character units.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ColumnSpec {
    pub start_col: usize,
    pub end_col: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<f64>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub custom_width: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub hidden: bool,
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub style_id: u32,
}

/// Row attributes that differ from the sheet default (0-based row).
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct RowSpec {
    pub row: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height_pt: Option<f64>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub custom_height: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub hidden: bool,
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub style_id: u32,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PaneKind {
    #[default]
    None,
    Frozen,
    /// A split (non-frozen) pane: shown as a single pane with a diagnostic.
    SplitUnsupported,
}

/// Source pane state. Coordinates are absolute and 0-based.
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct PaneSpec {
    pub kind: PaneKind,
    /// Number of frozen rows and columns, counted from the origin.
    pub frozen_rows: usize,
    pub frozen_cols: usize,
    /// `sheetView@topLeftCell`: first row and column of the top-left pane.
    pub origin_row: usize,
    pub origin_col: usize,
    /// `pane@topLeftCell`: first visible row and column of the scrollable pane.
    pub scroll_row: usize,
    pub scroll_col: usize,
}

/// Sheet-level presentation facts read from the worksheet part.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SheetLayout {
    pub show_grid_lines: bool,
    pub right_to_left: bool,
    /// `sheetFormatPr@defaultColWidth`, Excel character units.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_col_width: Option<f64>,
    /// `sheetFormatPr@baseColWidth`, characters.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_col_width: Option<f64>,
    /// `sheetFormatPr@defaultRowHeight`, points.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_row_height: Option<f64>,
    pub columns: Vec<ColumnSpec>,
    /// Rows with non-default attributes, sorted; sent per viewport row, not in the layout.
    #[serde(skip)]
    pub rows: Vec<RowSpec>,
    pub pane: PaneSpec,
    pub conditional_formatting: bool,
    pub diagnostics: Vec<Diagnostic>,
}

impl Default for SheetLayout {
    fn default() -> Self {
        Self {
            show_grid_lines: true,
            right_to_left: false,
            default_col_width: None,
            base_col_width: None,
            default_row_height: None,
            columns: Vec::new(),
            rows: Vec::new(),
            pane: PaneSpec::default(),
            conditional_formatting: false,
            diagnostics: Vec::new(),
        }
    }
}

impl SheetLayout {
    pub fn row_spec(&self, row: usize) -> Option<&RowSpec> {
        self.rows
            .binary_search_by_key(&row, |r| r.row)
            .ok()
            .map(|i| &self.rows[i])
    }

    pub fn column_spec(&self, col: usize) -> Option<&ColumnSpec> {
        let idx = self.columns.partition_point(|c| c.start_col <= col);
        let spec = self.columns.get(idx.checked_sub(1)?)?;
        (col <= spec.end_col).then_some(spec)
    }

    /// Hidden rows as inclusive runs, at most [`MAX_HIDDEN_ROW_RUNS`]; the flag reports a cut.
    pub fn hidden_row_runs(&self) -> (Vec<[usize; 2]>, bool) {
        let mut runs: Vec<[usize; 2]> = Vec::new();
        for spec in self.rows.iter().filter(|r| r.hidden) {
            match runs.last_mut() {
                Some(last) if last[1] + 1 == spec.row => last[1] = spec.row,
                _ => {
                    if runs.len() >= MAX_HIDDEN_ROW_RUNS {
                        return (runs, true);
                    }
                    runs.push([spec.row, spec.row]);
                }
            }
        }
        (runs, false)
    }

    /// Last row and column that carry layout facts (row attributes, column ranges, panes).
    pub fn extent(&self) -> (usize, usize) {
        let last_row = self.rows.last().map(|r| r.row).unwrap_or(0);
        let p = &self.pane;
        let pane_row = (p.origin_row + p.frozen_rows).max(p.scroll_row);
        let pane_col = (p.origin_col + p.frozen_cols).max(p.scroll_col);
        (last_row.max(pane_row), pane_col)
    }
}

/// Merged regions bucketed by 64-row blocks so a cell lookup scans only nearby merges.
/// Merges taller than 16 blocks are kept in a short list scanned on every lookup.
#[derive(Debug, Clone, Default)]
pub struct MergeIndex {
    blocks: HashMap<usize, Vec<u32>>,
    tall: Vec<u32>,
}

impl MergeIndex {
    pub fn build(regions: &[MergedRegion]) -> Self {
        let mut index = Self::default();
        for (i, m) in regions.iter().enumerate() {
            let (b1, b2) = (m.start_row / MERGE_BLOCK_ROWS, m.end_row / MERGE_BLOCK_ROWS);
            if b2 - b1 >= MAX_MERGE_BLOCK_SPAN {
                index.tall.push(i as u32);
                continue;
            }
            for b in b1..=b2 {
                index.blocks.entry(b).or_default().push(i as u32);
            }
        }
        index
    }

    /// Index of the region containing `(row, col)`.
    pub fn find(&self, regions: &[MergedRegion], row: usize, col: usize) -> Option<usize> {
        let block = self.blocks.get(&(row / MERGE_BLOCK_ROWS));
        block
            .into_iter()
            .flatten()
            .chain(self.tall.iter())
            .map(|&i| i as usize)
            .find(|&i| regions.get(i).is_some_and(|m| m.contains(row, col)))
    }

    /// Indices of regions intersecting a rectangle, in ascending order.
    pub fn intersecting(
        &self,
        regions: &[MergedRegion],
        r1: usize,
        c1: usize,
        r2: usize,
        c2: usize,
    ) -> Vec<usize> {
        let mut out: Vec<usize> = Vec::new();
        let (b1, b2) = (r1 / MERGE_BLOCK_ROWS, r2 / MERGE_BLOCK_ROWS);
        for b in b1..=b2 {
            if let Some(ids) = self.blocks.get(&b) {
                out.extend(ids.iter().map(|&i| i as usize));
            }
        }
        out.extend(self.tall.iter().map(|&i| i as usize));
        out.sort_unstable();
        out.dedup();
        out.retain(|&i| regions.get(i).is_some_and(|m| m.intersects(r1, c1, r2, c2)));
        out
    }
}

/// Wire form of a merged region inside a viewport: 0-based inclusive absolute bounds.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MergeRectDto {
    pub r1: usize,
    pub c1: usize,
    pub r2: usize,
    pub c2: usize,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::workbook::{format_cell_ref, format_range_ref};

    fn region(r1: usize, c1: usize, r2: usize, c2: usize) -> MergedRegion {
        MergedRegion {
            start_row: r1,
            start_col: c1,
            end_row: r2,
            end_col: c2,
            range_ref: format_range_ref(r1, c1, r2, c2),
            anchor_ref: format_cell_ref(r1, c1),
        }
    }

    #[test]
    fn registry_deduplicates_by_visual_content_and_maps_unknown_xf_to_default() {
        let bold = PresentationStyle {
            bold: true,
            ..Default::default()
        };
        let palette = vec![
            PresentationStyle::default(),
            bold.clone(),
            bold.clone(),
            PresentationStyle {
                bg: Some("#FFFF00".into()),
                ..Default::default()
            },
        ];
        let reg = StyleRegistry::from_palette(palette, None, None, None);
        assert_eq!(reg.len(), 3);
        assert_eq!(reg.id_for_xf(0), 0);
        assert_eq!(reg.id_for_xf(1), reg.id_for_xf(2));
        assert_ne!(reg.id_for_xf(1), reg.id_for_xf(3));
        assert_eq!(reg.id_for_xf(999), 0);
        assert!(reg.get(reg.id_for_xf(2)).unwrap().bold);
    }

    #[test]
    fn registry_caps_palette() {
        let palette: Vec<PresentationStyle> = (0..MAX_STYLE_PALETTE + 10)
            .map(|i| PresentationStyle {
                indent: (i % 250) as u8,
                ..Default::default()
            })
            .collect();
        let reg = StyleRegistry::from_palette(palette, None, None, None);
        assert_eq!(reg.palette_len(), MAX_STYLE_PALETTE);
        assert_eq!(reg.id_for_xf((MAX_STYLE_PALETTE + 5) as u32), 0);
    }

    #[test]
    fn style_runs_lookup_handles_unsorted_input_and_gaps() {
        let runs = StyleRuns::from_runs(vec![
            StyleRun {
                row: 5,
                start_col: 2,
                end_col: 4,
                style_id: 7,
            },
            StyleRun {
                row: 1,
                start_col: 0,
                end_col: 0,
                style_id: 3,
            },
            StyleRun {
                row: 5,
                start_col: 8,
                end_col: 8,
                style_id: 0,
            },
        ]);
        assert_eq!(runs.style_at(1, 0), Some(3));
        assert_eq!(runs.style_at(1, 1), None);
        assert_eq!(runs.style_at(5, 1), None);
        assert_eq!(runs.style_at(5, 2), Some(7));
        assert_eq!(runs.style_at(5, 4), Some(7));
        assert_eq!(runs.style_at(5, 5), None);
        assert_eq!(runs.style_at(5, 8), Some(0));
        assert_eq!(runs.style_at(0, 0), None);
        assert_eq!(runs.extent(), Some((5, 4)));
    }

    #[test]
    fn merge_index_finds_short_and_tall_regions() {
        let regions = vec![
            region(0, 0, 0, 3),
            region(60, 1, 70, 2),
            region(0, 5, 5000, 5),
            region(200, 0, 201, 0),
        ];
        let idx = MergeIndex::build(&regions);
        assert_eq!(idx.find(&regions, 0, 2), Some(0));
        assert_eq!(idx.find(&regions, 65, 2), Some(1));
        assert_eq!(idx.find(&regions, 63, 1), Some(1));
        assert_eq!(idx.find(&regions, 4000, 5), Some(2));
        assert_eq!(idx.find(&regions, 4000, 4), None);
        assert_eq!(idx.find(&regions, 201, 0), Some(3));
        assert_eq!(idx.intersecting(&regions, 0, 0, 99, 9), vec![0, 1, 2]);
        assert_eq!(idx.intersecting(&regions, 150, 0, 300, 0), vec![3]);
    }

    #[test]
    fn layout_lookups_and_hidden_runs() {
        let layout = SheetLayout {
            columns: vec![
                ColumnSpec {
                    start_col: 1,
                    end_col: 3,
                    width: Some(20.0),
                    custom_width: true,
                    hidden: false,
                    style_id: 0,
                },
                ColumnSpec {
                    start_col: 5,
                    end_col: 5,
                    width: None,
                    custom_width: false,
                    hidden: true,
                    style_id: 0,
                },
            ],
            rows: [2usize, 3, 4, 9]
                .iter()
                .map(|&row| RowSpec {
                    row,
                    height_pt: None,
                    custom_height: false,
                    hidden: true,
                    style_id: 0,
                })
                .collect(),
            ..Default::default()
        };
        assert!(layout.column_spec(0).is_none());
        assert_eq!(layout.column_spec(2).unwrap().width, Some(20.0));
        assert!(layout.column_spec(4).is_none());
        assert!(layout.column_spec(5).unwrap().hidden);
        assert!(layout.row_spec(3).unwrap().hidden);
        assert!(layout.row_spec(5).is_none());
        assert_eq!(layout.hidden_row_runs(), (vec![[2, 4], [9, 9]], false));
    }
}
