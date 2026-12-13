//! Worksheet presentation pass (ADR-008 §4.2).
//!
//! calamine resolves the `cellXfs` style palette but not sheet layout. This module streams one
//! worksheet part once and collects what calamine leaves out: the sheet view (gridlines, panes),
//! default dimensions, `<cols>`, row attributes, per-cell style ids, merged ranges and the
//! presence of conditional formatting. Cell values stay with calamine.
//!
//! Every input is untrusted. Parts are located through package relationships, reads are capped
//! with `Read::take`, DTD entities are never expanded, and each collection is bounded. Malformed
//! attributes are dropped with a diagnostic; they never fail the sheet load.

use std::collections::HashMap;
use std::io::{BufReader, Read, Seek};

use calamine::{
    BorderStyle, Color, FillPattern, FontStyle, FontWeight, HorizontalAlignment, Style,
    TextRotation, UnderlineStyle, VerticalAlignment,
};
use quick_xml::events::{BytesStart, Event};
use zip::ZipArchive;

use crate::adapters::xlsx_guard::MAX_XLSX_UNCOMPRESSED_BYTES;
use crate::errors::{Result, SpecioError};
use crate::models::presentation::{
    BorderEdge, ColumnSpec, PaneKind, PresentationStyle, RowSpec, SheetLayout, StyleRegistry,
    StyleRun, StyleRuns, MAX_COLUMN_SPECS, MAX_COL_WIDTH, MAX_EXCEL_COLS, MAX_EXCEL_ROWS,
    MAX_MERGES, MAX_ROW_HEIGHT_PT, MAX_ROW_SPECS, MAX_STYLE_RUNS,
};
use crate::models::workbook::{
    format_cell_ref, format_range_ref, letters_to_col_index, parse_range_ref, MergedRegion,
};
use crate::models::Diagnostic;
use crate::sessions::cancel::CancelToken;

/// Small package parts (relationships, workbook.xml) are read whole, up to this size.
const MAX_SMALL_PART_BYTES: u64 = 8 * 1024 * 1024;
/// Excel's default row height for an 11-point Calibri Normal style, in points.
const EXCEL_DEFAULT_ROW_HEIGHT_PT: f64 = 15.0;
/// Diagnostics of one kind are reported once, with a count.
const CANCEL_CHECK_EVENTS: usize = 65_536;

const REL_OFFICE_DOCUMENT: &str = "/officeDocument";
const REL_WORKSHEET: &str = "/worksheet";
const REL_THEME: &str = "/theme";

/// Visibility of a sheet tab, from `workbook.xml` `<sheet state>`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SheetVisibility {
    #[default]
    Visible,
    Hidden,
    VeryHidden,
}

impl From<&calamine::SheetVisible> for SheetVisibility {
    fn from(v: &calamine::SheetVisible) -> Self {
        match v {
            calamine::SheetVisible::Hidden => Self::Hidden,
            calamine::SheetVisible::VeryHidden => Self::VeryHidden,
            _ => Self::Visible,
        }
    }
}

/// Package locations resolved through relationships.
#[derive(Debug, Clone, Default)]
pub struct PackageParts {
    /// Sheet name → worksheet part path, in workbook order.
    pub sheets: Vec<(String, Option<String>)>,
    pub theme_part: Option<String>,
}

impl PackageParts {
    pub fn sheet_part(&self, name: &str) -> Option<&str> {
        self.sheets
            .iter()
            .find(|(n, _)| n == name)
            .and_then(|(_, p)| p.as_deref())
    }
}

/// Everything the presentation pass collects for one sheet.
#[derive(Debug, Clone, Default)]
pub struct SheetPresentation {
    pub layout: SheetLayout,
    pub runs: StyleRuns,
    pub merges: Vec<MergedRegion>,
}

fn diag(level: &str, message: String) -> Diagnostic {
    Diagnostic {
        level: level.to_string(),
        message,
        line: None,
    }
}

// ------------------------------------------------------------------------------------------------
// Style palette conversion
// ------------------------------------------------------------------------------------------------

fn hex(c: &Color) -> String {
    format!("#{:02X}{:02X}{:02X}", c.red, c.green, c.blue)
}

fn border_style_name(style: &BorderStyle) -> Option<&'static str> {
    Some(match style {
        BorderStyle::None => return None,
        BorderStyle::Thin => "thin",
        BorderStyle::Medium => "medium",
        BorderStyle::Thick => "thick",
        BorderStyle::Double => "double",
        BorderStyle::Hair => "hair",
        BorderStyle::Dashed => "dashed",
        BorderStyle::Dotted => "dotted",
        BorderStyle::MediumDashed => "medium_dashed",
        BorderStyle::DashDot => "dash_dot",
        BorderStyle::MediumDashDot => "medium_dash_dot",
        BorderStyle::DashDotDot => "dash_dot_dot",
        BorderStyle::MediumDashDotDot => "medium_dash_dot_dot",
        BorderStyle::SlantDashDot => "slant_dash_dot",
        _ => "thin",
    })
}

fn border_edge(b: &calamine::Border) -> Option<BorderEdge> {
    border_style_name(&b.style).map(|style| BorderEdge {
        style: style.to_string(),
        color: b.color.as_ref().map(hex),
    })
}

fn pattern_name(p: &FillPattern) -> &'static str {
    match p {
        FillPattern::None => "none",
        FillPattern::Solid => "solid",
        FillPattern::DarkGray => "dark_gray",
        FillPattern::MediumGray => "medium_gray",
        FillPattern::LightGray => "light_gray",
        FillPattern::Gray125 => "gray125",
        FillPattern::Gray0625 => "gray0625",
        _ => "pattern",
    }
}

/// The Normal style's font: name, size and color (`cellXfs[0]`).
pub fn default_font(palette: &[Style]) -> (Option<String>, Option<f64>, Option<String>) {
    let font = palette.first().and_then(|s| s.font.as_ref());
    (
        font.and_then(|f| f.name.clone()),
        font.and_then(|f| f.size),
        font.and_then(|f| f.color.as_ref()).map(hex),
    )
}

/// Convert one calamine `cellXfs` entry to its terminal-relevant subset.
///
/// A font color equal to the Normal style's color is treated as automatic: workbooks written by
/// Excel store black for "Automatic", which would be unreadable on a dark terminal background.
pub fn convert_style(
    style: &Style,
    default_name: Option<&str>,
    default_size: Option<f64>,
    default_fg: Option<&str>,
) -> PresentationStyle {
    let mut out = PresentationStyle::default();
    if let Some(font) = &style.font {
        out.fg = font
            .color
            .as_ref()
            .map(hex)
            .filter(|c| Some(c.as_str()) != default_fg);
        out.bold = matches!(font.weight, FontWeight::Bold);
        out.italic = matches!(font.style, FontStyle::Italic);
        out.underline = match font.underline {
            UnderlineStyle::None => None,
            UnderlineStyle::Single => Some("single"),
            UnderlineStyle::Double => Some("double"),
            UnderlineStyle::SingleAccounting => Some("single_accounting"),
            UnderlineStyle::DoubleAccounting => Some("double_accounting"),
            _ => Some("single"),
        }
        .map(str::to_string);
        out.strike = font.strikethrough;
        out.font_name = font
            .name
            .clone()
            .filter(|n| Some(n.as_str()) != default_name);
        out.font_size = font
            .size
            .filter(|s| s.is_finite() && *s > 0.0 && *s <= 409.0)
            .filter(|s| default_size.is_none_or(|d| (d - s).abs() > 1e-9));
    }
    if let Some(fill) = &style.fill {
        match fill.pattern {
            FillPattern::None => {}
            FillPattern::Solid => out.bg = fill.get_color().as_ref().map(hex),
            ref other => {
                // Patterned fills render with the pattern's foreground color; the reserved
                // `gray125` fill without colors stays transparent.
                out.bg = fill.foreground_color.as_ref().map(hex);
                if out.bg.is_some() {
                    out.pattern = Some(pattern_name(other).to_string());
                }
            }
        }
    }
    if let Some(b) = &style.borders {
        out.border_left = border_edge(&b.left);
        out.border_right = border_edge(&b.right);
        out.border_top = border_edge(&b.top);
        out.border_bottom = border_edge(&b.bottom);
        out.border_diagonal = border_edge(&b.diagonal_down).or_else(|| border_edge(&b.diagonal_up));
    }
    if let Some(a) = &style.alignment {
        out.halign = match a.horizontal {
            HorizontalAlignment::General => None,
            HorizontalAlignment::Left => Some("left"),
            HorizontalAlignment::Center => Some("center"),
            HorizontalAlignment::CenterContinuous => Some("center_continuous"),
            HorizontalAlignment::Right => Some("right"),
            HorizontalAlignment::Justify => Some("justify"),
            HorizontalAlignment::Distributed => Some("distributed"),
            HorizontalAlignment::Fill => Some("fill"),
            _ => None,
        }
        .map(str::to_string);
        out.valign = match a.vertical {
            VerticalAlignment::Bottom => None,
            VerticalAlignment::Top => Some("top"),
            VerticalAlignment::Center => Some("center"),
            VerticalAlignment::Justify => Some("justify"),
            VerticalAlignment::Distributed => Some("distributed"),
            _ => None,
        }
        .map(str::to_string);
        out.wrap = a.wrap_text;
        out.indent = a.indent.unwrap_or(0).min(250);
        out.shrink = a.shrink_to_fit;
        out.rotation = match a.text_rotation {
            TextRotation::None => None,
            TextRotation::Degrees(0) => None,
            TextRotation::Degrees(d) => Some(d.min(180).to_string()),
            TextRotation::Stacked => Some("stacked".to_string()),
            _ => None,
        };
    }
    if let Some(nf) = &style.number_format {
        let general = nf.format_id.unwrap_or(0) == 0
            && (nf.format_code.is_empty() || nf.format_code.eq_ignore_ascii_case("general"));
        if !general {
            out.num_fmt_id = nf.format_id;
            if !nf.format_code.is_empty() {
                // Codes are short; cap a hostile one so it cannot bloat every viewport.
                out.num_fmt = Some(nf.format_code.chars().take(255).collect());
            }
        }
    }
    out
}

/// Build the workbook style registry from calamine's `cellXfs` palette.
pub fn build_registry(palette: &[Style]) -> StyleRegistry {
    let (name, size, fg) = default_font(palette);
    let converted = palette
        .iter()
        .take(crate::models::presentation::MAX_STYLE_PALETTE)
        .map(|s| convert_style(s, name.as_deref(), size, fg.as_deref()))
        .collect();
    StyleRegistry::from_palette(converted, name, size, fg)
}

// ------------------------------------------------------------------------------------------------
// Package resolution
// ------------------------------------------------------------------------------------------------

/// Find an archive entry by OPC part path: fast exact lookup first, then matching `\` as `/`
/// and ASCII case-insensitively for Windows exporters and mixed-case packages.
fn find_zip_entry<R: Read + Seek>(zip: &ZipArchive<R>, path: &str) -> Option<usize> {
    if let Some(idx) = zip.index_for_name(path) {
        return Some(idx);
    }
    let needle = path.trim_start_matches('/');
    zip.file_names().enumerate().find_map(|(idx, raw)| {
        let raw = raw.ok()?;
        let trimmed = raw.trim_start_matches(['/', '\\']);
        let normalized;
        let cand = if trimmed.contains('\\') {
            normalized = trimmed.replace('\\', "/");
            normalized.as_str()
        } else {
            trimmed
        };
        cand.eq_ignore_ascii_case(needle).then_some(idx)
    })
}

fn read_small_part<R: Read + Seek>(zip: &mut ZipArchive<R>, path: &str) -> Option<String> {
    let idx = find_zip_entry(zip, path)?;
    let entry = zip.by_index(idx).ok()?;
    let mut out = String::new();
    entry
        .take(MAX_SMALL_PART_BYTES)
        .read_to_string(&mut out)
        .ok()?;
    Some(out)
}

/// Directory of a part path (`xl/workbook.xml` → `xl`).
fn part_dir(path: &str) -> &str {
    path.rfind('/').map(|i| &path[..i]).unwrap_or("")
}

/// Resolve a relationship target against the source part's directory, per OPC rules.
pub fn resolve_target(base_dir: &str, target: &str) -> Option<String> {
    let normalized;
    let target = if target.contains('\\') {
        normalized = target.replace('\\', "/");
        normalized.as_str()
    } else {
        target
    };
    let mut parts: Vec<&str> = if let Some(abs) = target.strip_prefix('/') {
        return normalize(abs.split('/'));
    } else {
        base_dir.split('/').filter(|s| !s.is_empty()).collect()
    };
    for seg in target.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            s => parts.push(s),
        }
    }
    Some(parts.join("/"))
}

fn normalize<'a>(segments: impl Iterator<Item = &'a str>) -> Option<String> {
    let mut parts: Vec<&str> = Vec::new();
    for seg in segments {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            s => parts.push(s),
        }
    }
    Some(parts.join("/"))
}

fn rels_path(part: &str) -> String {
    let dir = part_dir(part);
    let file = part.rsplit('/').next().unwrap_or(part);
    if dir.is_empty() {
        format!("_rels/{file}.rels")
    } else {
        format!("{dir}/_rels/{file}.rels")
    }
}

/// Parse a relationships part into `(id, type, target)` triples.
fn parse_rels(xml: &str) -> Vec<(String, String, String)> {
    let mut reader = quick_xml::Reader::from_str(xml);
    let mut out = Vec::new();
    loop {
        match reader.read_event() {
            Ok(Event::Start(e)) | Ok(Event::Empty(e))
                if e.local_name().as_ref() == "Relationship" =>
            {
                let a = attrs(&e);
                if let (Some(id), Some(target)) = (a.get("Id"), a.get("Target")) {
                    let typ = a.get("Type").cloned().unwrap_or_default();
                    out.push((id.clone(), typ, target.clone()));
                }
                if out.len() >= 100_000 {
                    break;
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
    out
}

fn attrs(e: &BytesStart) -> HashMap<String, String> {
    e.attributes()
        .flatten()
        .map(|a| (a.key.local_name().as_ref().to_string(), a.value.to_string()))
        .collect()
}

/// Locate worksheet and theme parts through package relationships.
pub fn resolve_package<R: Read + Seek>(zip: &mut ZipArchive<R>) -> PackageParts {
    let root_rels = read_small_part(zip, "_rels/.rels")
        .map(|x| parse_rels(&x))
        .unwrap_or_default();
    let workbook_part = root_rels
        .iter()
        .find(|(_, t, _)| t.ends_with(REL_OFFICE_DOCUMENT))
        .and_then(|(_, _, target)| resolve_target("", target))
        .unwrap_or_else(|| "xl/workbook.xml".to_string());
    let wb_dir = part_dir(&workbook_part).to_string();
    let wb_rels = read_small_part(zip, &rels_path(&workbook_part))
        .map(|x| parse_rels(&x))
        .unwrap_or_default();
    let by_id: HashMap<&str, (&str, &str)> = wb_rels
        .iter()
        .map(|(id, t, target)| (id.as_str(), (t.as_str(), target.as_str())))
        .collect();

    let mut parts = PackageParts {
        theme_part: wb_rels
            .iter()
            .find(|(_, t, _)| t.ends_with(REL_THEME))
            .and_then(|(_, _, target)| resolve_target(&wb_dir, target)),
        ..Default::default()
    };
    let Some(workbook_xml) = read_small_part(zip, &workbook_part) else {
        return parts;
    };
    let mut reader = quick_xml::Reader::from_str(&workbook_xml);
    loop {
        match reader.read_event() {
            Ok(Event::Start(e)) | Ok(Event::Empty(e)) if e.local_name().as_ref() == "sheet" => {
                let a = attrs(&e);
                let Some(name) = a.get("name") else { continue };
                let name = unescape_attr(name);
                let path = a
                    .get("id")
                    .and_then(|id| by_id.get(id.as_str()))
                    .filter(|(t, _)| t.ends_with(REL_WORKSHEET))
                    .and_then(|(_, target)| resolve_target(&wb_dir, target));
                parts.sheets.push((name, path));
                if parts.sheets.len() >= 100_000 {
                    break;
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
    parts
}

/// Unescape the five predefined XML entities and numeric references; anything else stays raw.
/// Custom (DTD) entities are never expanded.
fn unescape_attr(raw: &str) -> String {
    quick_xml::escape::unescape(raw)
        .map(|c| c.into_owned())
        .unwrap_or_else(|_| raw.to_string())
}

// ------------------------------------------------------------------------------------------------
// Worksheet presentation pass
// ------------------------------------------------------------------------------------------------

/// `A1`-style reference → 0-based `(row, col)`; the row part is optional (`col_of("C")`).
fn parse_ref(r: &str) -> (Option<usize>, Option<usize>) {
    let split = r.find(|ch: char| ch.is_ascii_digit()).unwrap_or(r.len());
    let (letters, digits) = r.split_at(split);
    let col = if letters.is_empty() || letters.len() > 3 {
        None
    } else {
        letters_to_col_index(letters).filter(|&c| c < MAX_EXCEL_COLS)
    };
    let row = digits
        .parse::<usize>()
        .ok()
        .filter(|&n| (1..=MAX_EXCEL_ROWS).contains(&n))
        .map(|n| n - 1);
    (row, col)
}

fn parse_bool(v: &str) -> Option<bool> {
    match v {
        "1" | "true" => Some(true),
        "0" | "false" => Some(false),
        _ => None,
    }
}

fn parse_f64_in(v: &str, max: f64) -> Option<f64> {
    v.parse::<f64>()
        .ok()
        .filter(|x| x.is_finite() && *x >= 0.0 && *x <= max)
}

/// Counts malformed items per category so each is reported once.
#[derive(Default)]
struct Problems {
    counts: Vec<(&'static str, usize)>,
}

impl Problems {
    fn note(&mut self, what: &'static str) {
        match self.counts.iter_mut().find(|(w, _)| *w == what) {
            Some((_, n)) => *n += 1,
            None => self.counts.push((what, 1)),
        }
    }

    fn into_diagnostics(self, sheet: &str, out: &mut Vec<Diagnostic>) {
        for (what, n) in self.counts {
            out.push(diag(
                "warn",
                format!("Sheet '{sheet}': ignored {n} malformed {what}"),
            ));
        }
    }
}

struct PassState<'r> {
    registry: &'r StyleRegistry,
    out: SheetPresentation,
    runs: Vec<StyleRun>,
    problems: Problems,
    in_sheet_data: bool,
    seen_sheet_view: bool,
    in_first_view: bool,
    row: Option<usize>,
    next_col: usize,
    row_style: u32,
    has_col_styles: bool,
    default_row_height: f64,
    runs_capped: bool,
    rows_capped: bool,
    merges_capped: bool,
}

impl<'r> PassState<'r> {
    fn sheet_view(&mut self, e: &BytesStart) {
        if self.seen_sheet_view {
            return;
        }
        self.seen_sheet_view = true;
        self.in_first_view = true;
        let layout = &mut self.out.layout;
        for a in e.attributes().flatten() {
            let v = a.value.as_ref();
            match a.key.local_name().as_ref() {
                "showGridLines" => match parse_bool(v) {
                    Some(b) => layout.show_grid_lines = b,
                    None => self.problems.note("sheet view attribute(s)"),
                },
                "rightToLeft" => layout.right_to_left = parse_bool(v).unwrap_or(false),
                "topLeftCell" => match parse_ref(v) {
                    (Some(r), Some(c)) => {
                        layout.pane.origin_row = r;
                        layout.pane.origin_col = c;
                    }
                    _ => self.problems.note("sheet view attribute(s)"),
                },
                _ => {}
            }
        }
    }

    fn pane(&mut self, e: &BytesStart) {
        if !self.in_first_view {
            return;
        }
        let a = attrs(e);
        let state = a.get("state").map(String::as_str).unwrap_or("split");
        let split = |key: &str| -> Option<f64> {
            a.get(key).map_or(Some(0.0), |v| {
                v.parse::<f64>().ok().filter(|x| x.is_finite() && *x >= 0.0)
            })
        };
        let pane = &mut self.out.layout.pane;
        let (x, y) = (split("xSplit"), split("ySplit"));
        if x.is_none() || y.is_none() {
            self.problems.note("pane definition(s)");
        }
        let (x, y) = (x.unwrap_or(0.0), y.unwrap_or(0.0));
        if x == 0.0 && y == 0.0 {
            return;
        }
        if state == "frozen" || state == "frozenSplit" {
            // Frozen splits count columns and rows from the view origin.
            let max_cols = (MAX_EXCEL_COLS - pane.origin_col) as f64;
            let max_rows = (MAX_EXCEL_ROWS - pane.origin_row) as f64;
            if x.fract() != 0.0 || y.fract() != 0.0 || x >= max_cols || y >= max_rows {
                self.problems.note("pane definition(s)");
                return;
            }
            pane.kind = PaneKind::Frozen;
            pane.frozen_cols = x as usize;
            pane.frozen_rows = y as usize;
            pane.scroll_row = pane.origin_row + pane.frozen_rows;
            pane.scroll_col = pane.origin_col + pane.frozen_cols;
        } else {
            // Split panes measure in twips; Specio shows them as one pane.
            pane.kind = PaneKind::SplitUnsupported;
        }
        match a.get("topLeftCell").map(|v| parse_ref(v)) {
            Some((Some(r), Some(c))) => {
                if pane.kind == PaneKind::Frozen {
                    pane.scroll_row = r.max(pane.origin_row + pane.frozen_rows);
                    pane.scroll_col = c.max(pane.origin_col + pane.frozen_cols);
                }
            }
            Some(_) => self.problems.note("pane definition(s)"),
            None => {}
        }
    }

    fn sheet_format(&mut self, e: &BytesStart) {
        let layout = &mut self.out.layout;
        for a in e.attributes().flatten() {
            let v = a.value.as_ref();
            let (slot, max) = match a.key.local_name().as_ref() {
                "defaultColWidth" => (&mut layout.default_col_width, MAX_COL_WIDTH),
                "baseColWidth" => (&mut layout.base_col_width, MAX_COL_WIDTH),
                "defaultRowHeight" => (&mut layout.default_row_height, MAX_ROW_HEIGHT_PT),
                _ => continue,
            };
            match parse_f64_in(v, max) {
                Some(x) => *slot = Some(x),
                None => self.problems.note("default dimension(s)"),
            }
        }
        if let Some(h) = layout.default_row_height {
            self.default_row_height = h;
        }
    }

    fn col(&mut self, e: &BytesStart) {
        if self.out.layout.columns.len() >= MAX_COLUMN_SPECS {
            self.problems.note("column range(s) past the cap");
            return;
        }
        let a = attrs(e);
        let bound = |k: &str| {
            a.get(k)
                .and_then(|v| v.parse::<usize>().ok())
                .filter(|&n| (1..=MAX_EXCEL_COLS).contains(&n))
        };
        let (Some(min), Some(max)) = (bound("min"), bound("max")) else {
            self.problems.note("column range(s)");
            return;
        };
        if min > max {
            self.problems.note("column range(s)");
            return;
        }
        let width = match a.get("width") {
            None => None,
            Some(v) => match v.parse::<f64>().ok().filter(|x| x.is_finite()) {
                Some(x) if x < 0.0 => {
                    self.problems.note("column width(s)");
                    None
                }
                Some(x) => Some(x.min(MAX_COL_WIDTH)),
                None => {
                    self.problems.note("column width(s)");
                    None
                }
            },
        };
        let flag = |k: &str| a.get(k).and_then(|v| parse_bool(v)).unwrap_or(false);
        let style_id = a
            .get("style")
            .and_then(|v| v.parse::<u32>().ok())
            .map(|xf| self.registry.id_for_xf(xf))
            .unwrap_or(0);
        if style_id != 0 {
            self.has_col_styles = true;
        }
        self.out.layout.columns.push(ColumnSpec {
            start_col: min - 1,
            end_col: max - 1,
            width,
            custom_width: flag("customWidth"),
            hidden: flag("hidden"),
            style_id,
        });
    }

    fn row(&mut self, e: &BytesStart) {
        let mut r: Option<usize> = None;
        let mut bad_r = false;
        let (mut ht, mut custom_height, mut hidden) = (None, false, false);
        let (mut s, mut custom_format) = (0u32, false);
        for a in e.attributes().flatten() {
            let v = a.value.as_ref();
            match a.key.local_name().as_ref() {
                "r" => match v.parse::<usize>() {
                    Ok(n) if (1..=MAX_EXCEL_ROWS).contains(&n) => r = Some(n - 1),
                    _ => bad_r = true,
                },
                "ht" => match parse_f64_in(v, MAX_ROW_HEIGHT_PT) {
                    Some(h) => ht = Some(h),
                    None => self.problems.note("row height(s)"),
                },
                "customHeight" => custom_height = parse_bool(v).unwrap_or(false),
                "hidden" => hidden = parse_bool(v).unwrap_or(false),
                "s" => s = v.parse::<u32>().unwrap_or(0),
                "customFormat" => custom_format = parse_bool(v).unwrap_or(false),
                _ => {}
            }
        }
        if bad_r {
            self.problems.note("row number(s)");
            self.row = None;
            return;
        }
        let row = r.unwrap_or_else(|| self.row.map_or(0, |p| p + 1));
        if row >= MAX_EXCEL_ROWS {
            self.row = None;
            return;
        }
        self.row = Some(row);
        self.next_col = 0;
        self.row_style = if custom_format {
            self.registry.id_for_xf(s)
        } else {
            0
        };
        let height_differs = ht.is_some_and(|h| (h - self.default_row_height).abs() > 0.01);
        if hidden || self.row_style != 0 || custom_height || height_differs {
            if self.out.layout.rows.len() >= MAX_ROW_SPECS {
                self.rows_capped = true;
                return;
            }
            self.out.layout.rows.push(RowSpec {
                row,
                height_pt: ht.filter(|_| custom_height || height_differs),
                custom_height,
                hidden,
                style_id: self.row_style,
            });
        }
    }

    fn cell(&mut self, e: &BytesStart) {
        let mut pos: (Option<usize>, Option<usize>) = (None, None);
        let mut had_ref = false;
        let mut xf: u32 = 0;
        for a in e.attributes().flatten() {
            let v = a.value.as_ref();
            match a.key.local_name().as_ref() {
                "r" => {
                    had_ref = true;
                    pos = parse_ref(v);
                }
                "s" => xf = v.parse::<u32>().unwrap_or(0),
                _ => {}
            }
        }
        let row = pos.0.or(self.row);
        let col = if had_ref { pos.1 } else { Some(self.next_col) };
        let (Some(row), Some(col)) = (row, col) else {
            self.problems.note("cell reference(s)");
            return;
        };
        if col >= MAX_EXCEL_COLS {
            self.problems.note("cell reference(s)");
            return;
        }
        self.next_col = col + 1;
        let id = self.registry.id_for_xf(xf);
        // An explicit cell with the default style still overrides a row or column style.
        if id == 0 && self.row_style == 0 && !self.has_col_styles {
            return;
        }
        let (row32, col32) = (row as u32, col as u32);
        if let Some(last) = self.runs.last_mut() {
            if last.row == row32 && last.end_col + 1 == col32 && last.style_id == id {
                last.end_col = col32;
                return;
            }
        }
        if self.runs.len() >= MAX_STYLE_RUNS {
            self.runs_capped = true;
            return;
        }
        self.runs.push(StyleRun {
            row: row32,
            start_col: col32,
            end_col: col32,
            style_id: id,
        });
    }

    fn merge(&mut self, e: &BytesStart) {
        if self.out.merges.len() >= MAX_MERGES {
            self.merges_capped = true;
            return;
        }
        let Some(r) = attrs(e).remove("ref") else {
            self.problems.note("merged range(s)");
            return;
        };
        match parse_range_ref(&r) {
            Some((r1, c1, r2, c2)) if r2 < MAX_EXCEL_ROWS && c2 < MAX_EXCEL_COLS => {
                if r1 == r2 && c1 == c2 {
                    return;
                }
                self.out.merges.push(MergedRegion {
                    start_row: r1,
                    start_col: c1,
                    end_row: r2,
                    end_col: c2,
                    range_ref: format_range_ref(r1, c1, r2, c2),
                    anchor_ref: format_cell_ref(r1, c1),
                });
            }
            _ => self.problems.note("merged range(s)"),
        }
    }
}

/// Stream one worksheet part and collect its presentation metadata.
///
/// XML errors stop the pass but keep what was collected, with a diagnostic; only cancellation
/// is an error.
pub fn read_sheet_presentation<R: Read>(
    part: R,
    sheet_name: &str,
    registry: &StyleRegistry,
    cancel: &CancelToken,
) -> Result<SheetPresentation> {
    let bounded = part.take(MAX_XLSX_UNCOMPRESSED_BYTES);
    let mut xml = quick_xml::Reader::from_reader(BufReader::with_capacity(64 * 1024, bounded));
    xml.config_mut().trim_text(false);
    let mut buf = Vec::with_capacity(4096);
    let mut st = PassState {
        registry,
        out: SheetPresentation::default(),
        runs: Vec::new(),
        problems: Problems::default(),
        in_sheet_data: false,
        seen_sheet_view: false,
        in_first_view: false,
        row: None,
        next_col: 0,
        row_style: 0,
        has_col_styles: false,
        default_row_height: EXCEL_DEFAULT_ROW_HEIGHT_PT,
        runs_capped: false,
        rows_capped: false,
        merges_capped: false,
    };
    let mut events = 0usize;
    let mut xml_error: Option<String> = None;
    loop {
        events += 1;
        if events.is_multiple_of(CANCEL_CHECK_EVENTS) && cancel.is_cancelled() {
            return Err(SpecioError::Cancelled);
        }
        buf.clear();
        let event = match xml.read_event_into(&mut buf) {
            Ok(ev) => ev,
            Err(e) => {
                xml_error = Some(e.to_string());
                break;
            }
        };
        match event {
            Event::Start(ref e) | Event::Empty(ref e) => {
                let is_start = matches!(event, Event::Start(_));
                match e.local_name().as_ref() {
                    "c" if st.in_sheet_data => st.cell(e),
                    "row" if st.in_sheet_data => st.row(e),
                    "sheetData" => st.in_sheet_data = is_start,
                    "sheetView" => {
                        st.sheet_view(e);
                        if !is_start {
                            st.in_first_view = false;
                        }
                    }
                    "pane" => st.pane(e),
                    "sheetFormatPr" => st.sheet_format(e),
                    "col" if !st.in_sheet_data => st.col(e),
                    "mergeCell" => st.merge(e),
                    "conditionalFormatting" => st.out.layout.conditional_formatting = true,
                    _ => {}
                }
            }
            Event::End(ref e) => match e.local_name().as_ref() {
                "sheetData" => st.in_sheet_data = false,
                "sheetView" => st.in_first_view = false,
                _ => {}
            },
            Event::Eof => break,
            _ => {}
        }
    }

    let PassState {
        mut out,
        runs,
        problems,
        runs_capped,
        rows_capped,
        merges_capped,
        ..
    } = st;
    out.runs = StyleRuns::from_runs(runs);
    finish_layout(&mut out.layout);
    let diags = &mut out.layout.diagnostics;
    problems.into_diagnostics(sheet_name, diags);
    for (capped, what) in [
        (runs_capped, "cell styles"),
        (rows_capped, "row attributes"),
        (merges_capped, "merged ranges"),
    ] {
        if capped {
            diags.push(diag(
                "warn",
                format!("Sheet '{sheet_name}': too many {what}; the rest use defaults"),
            ));
        }
    }
    if let Some(err) = xml_error {
        diags.push(diag(
            "warn",
            format!("Sheet '{sheet_name}': presentation metadata incomplete ({err})"),
        ));
    }
    if out.layout.pane.kind == PaneKind::SplitUnsupported {
        diags.push(diag(
            "info",
            format!("Sheet '{sheet_name}' uses split panes; Specio shows a single pane"),
        ));
    }
    if out.layout.right_to_left {
        diags.push(diag(
            "info",
            format!("Sheet '{sheet_name}' is right-to-left; Specio shows it left-to-right"),
        ));
    }
    if out.layout.conditional_formatting {
        diags.push(diag(
            "info",
            format!(
                "Sheet '{sheet_name}' has conditional formatting, which Specio does not render"
            ),
        ));
    }
    Ok(out)
}

/// Sort column ranges, drop overlaps (first wins) and sort row specs.
fn finish_layout(layout: &mut SheetLayout) {
    layout.columns.sort_by_key(|c| c.start_col);
    let mut kept: Vec<ColumnSpec> = Vec::with_capacity(layout.columns.len());
    for c in layout.columns.drain(..) {
        if kept.last().is_none_or(|p| c.start_col > p.end_col) {
            kept.push(c);
        }
    }
    layout.columns = kept;
    if !layout.rows.windows(2).all(|w| w[0].row < w[1].row) {
        layout.rows.sort_by_key(|r| r.row);
        layout.rows.dedup_by_key(|r| r.row);
    }
    layout.rows.shrink_to_fit();
}

/// Open the worksheet part for `sheet_name` and run the presentation pass over it.
pub fn load_sheet_presentation<R: Read + Seek>(
    zip: &mut ZipArchive<R>,
    parts: &PackageParts,
    sheet_name: &str,
    registry: &StyleRegistry,
    cancel: &CancelToken,
) -> Result<SheetPresentation> {
    let Some(path) = parts.sheet_part(sheet_name) else {
        let mut out = SheetPresentation::default();
        out.layout.diagnostics.push(diag(
            "warn",
            format!("Sheet '{sheet_name}': worksheet part not found; presentation unavailable"),
        ));
        return Ok(out);
    };
    let Some(idx) = find_zip_entry(zip, path) else {
        return Err(SpecioError::ParseError(format!(
            "failed to open worksheet part '{path}': not found in archive"
        )));
    };
    let entry = zip.by_index(idx).map_err(|e| {
        SpecioError::ParseError(format!("failed to open worksheet part '{path}': {e}"))
    })?;
    read_sheet_presentation(entry, sheet_name, registry, cancel)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pass(xml: &str) -> SheetPresentation {
        let palette: Vec<PresentationStyle> = (0..8)
            .map(|i| PresentationStyle {
                indent: i as u8,
                ..Default::default()
            })
            .collect();
        let reg = StyleRegistry::from_palette(palette, None, None, None);
        read_sheet_presentation(xml.as_bytes(), "S", &reg, &CancelToken::new()).unwrap()
    }

    fn sheet(body: &str) -> String {
        format!(
            "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">\
             {body}</worksheet>"
        )
    }

    #[test]
    fn resolves_targets_relative_and_absolute() {
        assert_eq!(
            resolve_target("xl", "worksheets/sheet1.xml").as_deref(),
            Some("xl/worksheets/sheet1.xml")
        );
        assert_eq!(
            resolve_target("xl", "/xl/worksheets/s.xml").as_deref(),
            Some("xl/worksheets/s.xml")
        );
        assert_eq!(
            resolve_target("xl/sub", "../theme/theme2.xml").as_deref(),
            Some("xl/theme/theme2.xml")
        );
        assert_eq!(resolve_target("", "../../x.xml"), None);
        assert_eq!(rels_path("xl/workbook.xml"), "xl/_rels/workbook.xml.rels");
    }

    #[test]
    fn reads_view_pane_dimensions_rows_cells_and_merges() {
        let xml = sheet(
            r#"<sheetViews><sheetView showGridLines="0" topLeftCell="C5" workbookViewId="0">
                 <pane xSplit="1" ySplit="2" topLeftCell="D9" state="frozen"/></sheetView>
               <sheetView workbookViewId="1" showGridLines="1"/></sheetViews>
               <sheetFormatPr defaultColWidth="12.5" defaultRowHeight="15"/>
               <cols><col min="3" max="4" width="20" customWidth="1" style="2"/>
                     <col min="1" max="1" width="5" hidden="1"/></cols>
               <sheetData>
                 <row r="1" ht="30" customHeight="1"><c r="A1" s="1"><v>1</v></c>
                   <c r="B1" s="1"/><c r="C1" s="3"/></row>
                 <row r="3" hidden="1"><c r="A3"/></row>
                 <row r="4" ht="15"><c r="B4" s="0"><v>2</v></c></row>
               </sheetData>
               <mergeCells><mergeCell ref="A1:B2"/><mergeCell ref="C3"/></mergeCells>
               <conditionalFormatting sqref="A1"/>"#,
        );
        let p = pass(&xml);
        let l = &p.layout;
        assert!(!l.show_grid_lines);
        assert_eq!(l.pane.kind, PaneKind::Frozen);
        assert_eq!((l.pane.origin_row, l.pane.origin_col), (4, 2));
        assert_eq!((l.pane.frozen_rows, l.pane.frozen_cols), (2, 1));
        assert_eq!((l.pane.scroll_row, l.pane.scroll_col), (8, 3));
        assert_eq!(l.default_col_width, Some(12.5));
        assert_eq!(l.columns.len(), 2);
        assert_eq!(l.columns[0].start_col, 0);
        assert!(l.columns[0].hidden);
        assert_eq!(l.columns[1].width, Some(20.0));
        assert_ne!(l.columns[1].style_id, 0);
        assert_eq!(l.rows.len(), 2);
        assert_eq!(l.rows[0].height_pt, Some(30.0));
        assert!(l.rows[1].hidden);
        // Column styles exist, so explicit default-style cells are recorded too.
        assert_eq!(p.runs.style_at(0, 0), p.runs.style_at(0, 1));
        assert_ne!(p.runs.style_at(0, 2), p.runs.style_at(0, 0));
        assert_eq!(p.runs.style_at(3, 1), Some(0));
        assert_eq!(p.runs.style_at(1, 0), None);
        assert_eq!(p.merges.len(), 1);
        assert_eq!(p.merges[0].range_ref, "A1:B2");
        assert!(l.conditional_formatting);
    }

    #[test]
    fn split_panes_are_reported_not_frozen() {
        let p = pass(&sheet(
            r#"<sheetViews><sheetView workbookViewId="0">
               <pane xSplit="2000" ySplit="1500" topLeftCell="C4"/></sheetView></sheetViews>
               <sheetData/>"#,
        ));
        assert_eq!(p.layout.pane.kind, PaneKind::SplitUnsupported);
        assert_eq!(p.layout.pane.frozen_rows, 0);
        assert!(p
            .layout
            .diagnostics
            .iter()
            .any(|d| d.message.contains("split panes")));
    }

    #[test]
    fn malformed_metadata_degrades_with_diagnostics() {
        let p = pass(&sheet(
            r#"<sheetViews><sheetView showGridLines="maybe" topLeftCell="ZZZZZ0">
                 <pane xSplit="-3" ySplit="99999999" state="frozen"/></sheetView></sheetViews>
               <sheetFormatPr defaultColWidth="NaN" defaultRowHeight="-5"/>
               <cols><col min="0" max="99999" width="100000"/><col min="5" max="3"/>
                     <col min="7" max="7" width="-4"/><col min="9" max="9" width="1e9"/></cols>
               <sheetData><row r="1" ht="99999"><c r="A1" s="999"/></row>
                 <row r="0"><c r="C1"/></row><row r="2" ht="abc" hidden="1">
                 <c r="ZZZZZZ2"/><c s="2"/></row></sheetData>
               <mergeCells><mergeCell ref="D4:B2"/><mergeCell ref="nonsense"/>
                 <mergeCell ref="A1:XFE2"/></mergeCells>"#,
        ));
        let l = &p.layout;
        assert!(l.show_grid_lines, "invalid flag keeps the default");
        assert_eq!(l.pane.kind, PaneKind::None);
        assert_eq!(l.default_col_width, None);
        assert_eq!(l.default_row_height, None);
        assert_eq!(
            l.columns.len(),
            2,
            "only min=7 (no width) and min=9 survive"
        );
        assert_eq!(l.columns[1].width, Some(MAX_COL_WIDTH));
        assert_eq!(l.rows.len(), 1);
        assert!(l.rows[0].hidden && l.rows[0].height_pt.is_none());
        // Unknown xf 999 maps to the default style; the ref-less cell follows ZZZZZZ2's row.
        assert_eq!(p.runs.style_at(0, 0), None);
        assert_eq!(p.merges.len(), 1);
        assert_eq!(p.merges[0].range_ref, "B2:D4");
        assert!(l.diagnostics.len() >= 5, "{:?}", l.diagnostics);
    }

    #[test]
    fn entity_definitions_are_not_expanded() {
        let lol: String = (1..10)
            .map(|i| {
                format!(
                    "<!ENTITY lol{i} \"{}\">",
                    format!("&lol{};", i - 1).repeat(10)
                )
            })
            .collect();
        let xml = format!(
            "<?xml version=\"1.0\"?><!DOCTYPE worksheet [<!ENTITY lol0 \"lol\">{lol}]>\
             <worksheet><sheetViews><sheetView topLeftCell=\"&lol9;\"/></sheetViews>\
             <sheetData><row r=\"1\"><c r=\"A1\" s=\"1\"><v>&lol9;</v></c></row></sheetData>\
             <mergeCells><mergeCell ref=\"&lol9;\"/></mergeCells></worksheet>"
        );
        let p = pass(&xml);
        assert_eq!(p.layout.pane.origin_row, 0);
        assert!(p.merges.is_empty());
        assert_eq!(p.runs.style_at(0, 0), Some(1));
    }

    #[test]
    fn truncated_xml_keeps_partial_results() {
        let p = pass(
            "<worksheet><sheetViews><sheetView showGridLines=\"0\"/></sheetViews><sheetData>\
             <row r=\"1\"><c r=\"A1\" s=\"1\"/></row><row r=\"2\"><c r=\"A2\" s=\"2\"></x>",
        );
        assert!(!p.layout.show_grid_lines);
        assert_eq!(p.runs.style_at(0, 0), Some(1));
        assert!(p
            .layout
            .diagnostics
            .iter()
            .any(|d| d.message.contains("incomplete")));
    }

    #[test]
    fn resolves_backslash_and_mixed_case_zip_parts() {
        use std::io::{Cursor, Write};
        use zip::write::SimpleFileOptions;

        let mut buf = Cursor::new(Vec::new());
        {
            let mut zw = zip::ZipWriter::new(&mut buf);
            let opts = SimpleFileOptions::default();
            for (name, body) in [
                (
                    "_rels\\.rels",
                    r#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                         <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl\workbook.xml"/>
                       </Relationships>"#,
                ),
                (
                    "xl\\workbook.xml",
                    r#"<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
                                 xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
                         <sheets><sheet name="Summary" sheetId="1" r:id="rId1"/></sheets>
                       </workbook>"#,
                ),
                (
                    "xl\\_rels\\workbook.xml.rels",
                    r#"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                         <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets\sheet1.xml"/>
                       </Relationships>"#,
                ),
                (
                    "XL\\WorkSheets\\Sheet1.XML",
                    r#"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
                         <sheetViews><sheetView showGridLines="0"><pane xSplit="1" ySplit="2" topLeftCell="B3" state="frozen"/></sheetView></sheetViews>
                         <cols><col min="1" max="1" width="18" customWidth="1"/></cols>
                         <sheetData><row r="1"><c r="A1" s="1"><v>1</v></c></row></sheetData>
                       </worksheet>"#,
                ),
            ] {
                zw.start_file(name, opts).unwrap();
                zw.write_all(body.as_bytes()).unwrap();
            }
            zw.finish().unwrap();
        }
        buf.set_position(0);
        let mut archive = ZipArchive::new(buf).unwrap();
        let parts = resolve_package(&mut archive);
        assert_eq!(
            parts.sheet_part("Summary"),
            Some("xl/worksheets/sheet1.xml")
        );
        let reg =
            StyleRegistry::from_palette(vec![PresentationStyle::default(); 4], None, None, None);
        let p = load_sheet_presentation(&mut archive, &parts, "Summary", &reg, &CancelToken::new())
            .unwrap();
        assert!(!p.layout.show_grid_lines);
        assert_eq!(p.layout.pane.kind, PaneKind::Frozen);
        assert_eq!(
            (p.layout.pane.frozen_rows, p.layout.pane.frozen_cols),
            (2, 1)
        );
        assert_eq!(p.layout.columns.len(), 1);
        assert!(p.layout.diagnostics.is_empty());
    }
}
