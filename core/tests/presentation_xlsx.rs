//! Source presentation metadata (ADR-008, Delivery A3) over the generated fixtures in
//! `tests/fixtures/xlsx/` (see `scripts/generate_presentation_fixtures.py`).

use std::sync::Arc;
use std::time::{Duration, Instant};

use specio_core::adapters::delimited::DelimitedOptions;
use specio_core::adapters::xlsx::reader_parity_report;
use specio_core::adapters::xlsx_layout::SheetVisibility;
use specio_core::models::presentation::PaneKind;
use specio_core::models::workbook::WorksheetData;
use specio_core::models::CellKind;
use specio_core::protocol::types::{Capabilities, PRESENTATION_VERSION};
use specio_core::sessions::cancel::CancelToken;
use specio_core::sessions::SessionManager;
use specio_core::sources::{DataSource, SourceSpec};

fn fixture(name: &str) -> String {
    format!(
        "{}/../tests/fixtures/xlsx/{name}",
        env!("CARGO_MANIFEST_DIR")
    )
}

fn open(name: &str) -> (SessionManager, String) {
    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::File {
                path: fixture(name),
            },
            None,
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap_or_else(|e| panic!("open {name}: {e}"));
    (mgr, snap.session_id)
}

fn sheet(mgr: &SessionManager, id: &str, name: &str) -> Arc<WorksheetData> {
    mgr.select_workbook_sheet(id, None, Some(name), &CancelToken::new())
        .unwrap_or_else(|e| panic!("select {name}: {e}"));
    mgr.get_clone(id)
        .unwrap()
        .require_active_worksheet()
        .unwrap()
}

/// `A1` → 0-based `(row, col)`.
fn at(cell_ref: &str) -> (usize, usize) {
    specio_core::models::workbook::parse_cell_ref(cell_ref).unwrap()
}

fn style(
    ws: &WorksheetData,
    cell_ref: &str,
) -> specio_core::models::presentation::PresentationStyle {
    let (r, c) = at(cell_ref);
    ws.styles
        .get(ws.style_id_at(r, c))
        .cloned()
        .unwrap_or_else(|| panic!("no style for {cell_ref}"))
}

#[test]
fn capability_advertises_presentation() {
    let caps = Capabilities::current();
    assert_eq!(caps.presentation_version, PRESENTATION_VERSION);
    assert!(caps.operations.iter().any(|o| o == "workbook.presentation"));
    assert!(caps.operations.iter().any(|o| o == "workbook.sheet_layout"));
}

#[test]
fn plain_sheet_has_no_invented_presentation() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Plain");
    assert!(ws.layout.show_grid_lines);
    assert_eq!(ws.layout.pane.kind, PaneKind::None);
    assert!(ws.layout.columns.is_empty());
    assert!(ws.layout.rows.is_empty());
    assert!(ws.style_runs.is_empty());
    let vp = ws.viewport_abs(0, 10, 0, 10, 64, None);
    assert!(
        vp.styles.is_empty(),
        "unformatted sheet must not carry styles"
    );
    assert!(vp.merges.is_empty());
    assert!(vp
        .rows
        .iter()
        .all(|r| r.cells.iter().all(|c| c.style_id == 0)));
    assert!(vp.rows.iter().all(|r| r.height_pt.is_none() && !r.hidden));
}

#[test]
fn gridline_flag_is_read() {
    let (mgr, id) = open("presentation.xlsx");
    assert!(!sheet(&mgr, &id, "NoGrid").layout.show_grid_lines);
}

#[test]
fn fonts_fills_and_colors_resolve() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Fills");
    assert_eq!(ws.styles.default_fg.as_deref(), Some("#000000"));

    let header = style(&ws, "A1");
    assert!(header.bold);
    assert_eq!(header.fg.as_deref(), Some("#FFFFFF"));
    assert_eq!(header.bg.as_deref(), Some("#243447"));
    assert_eq!(header.halign.as_deref(), Some("center"));

    let bold = style(&ws, "A2");
    assert!(bold.bold && bold.fg.is_none(), "default black is automatic");
    assert!(style(&ws, "A3").italic);
    assert_eq!(style(&ws, "A4").underline.as_deref(), Some("single"));
    assert_eq!(style(&ws, "A5").underline.as_deref(), Some("double"));
    assert!(style(&ws, "A6").strike);
    assert_eq!(style(&ws, "A7").fg.as_deref(), Some("#FF0000"));
    assert_eq!(
        style(&ws, "A8").fg.as_deref(),
        Some("#4472C4"),
        "theme accent1"
    );
    let tinted = style(&ws, "A9").fg.unwrap();
    assert_ne!(tinted, "#4472C4", "tint lightens the theme color");
    assert_eq!(
        style(&ws, "A10").fg.as_deref(),
        Some("#FF0000"),
        "indexed 10"
    );
    let auto = style(&ws, "A11");
    assert!(auto.fg.is_none(), "auto color stays automatic");
    assert_eq!(auto.bg.as_deref(), Some("#1F3864"));
    assert_eq!(style(&ws, "A12").bg.as_deref(), Some("#D9E1F2"));
    assert!(style(&ws, "A13").bg.is_some(), "theme fill with tint");

    // Styled blank cells keep their fill.
    let (r, c) = at("B14");
    assert!(!ws.cells.contains_key(&(r, c)));
    assert_eq!(style(&ws, "B14").bg.as_deref(), Some("#FFFF00"));

    let pattern = style(&ws, "A15");
    assert_eq!(pattern.bg.as_deref(), Some("#00B050"));
    assert!(pattern.pattern.is_some());
    let big = style(&ws, "A17");
    assert_eq!(big.font_name.as_deref(), Some("Arial"));
    assert_eq!(big.font_size, Some(18.0));
    assert!(
        style(&ws, "A2").font_name.is_none(),
        "default font is omitted"
    );
}

#[test]
fn borders_resolve_per_edge() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Borders");
    let thin = style(&ws, "B2");
    for edge in [
        &thin.border_left,
        &thin.border_right,
        &thin.border_top,
        &thin.border_bottom,
    ] {
        let e = edge.as_ref().unwrap();
        assert_eq!(e.style, "thin");
        assert_eq!(e.color.as_deref(), Some("#C00000"));
    }
    assert_eq!(style(&ws, "B4").border_top.unwrap().style, "medium");
    assert_eq!(style(&ws, "B8").border_top.unwrap().style, "double");
    assert_eq!(
        style(&ws, "B26").border_top.unwrap().style,
        "slant_dash_dot"
    );
    let a_right = style(&ws, "A30").border_right.unwrap();
    assert_eq!(
        (a_right.style.as_str(), a_right.color.as_deref()),
        ("thin", Some("#000000"))
    );
    let b_left = style(&ws, "B30").border_left.unwrap();
    assert_eq!(
        (b_left.style.as_str(), b_left.color.as_deref()),
        ("double", Some("#0000FF"))
    );
    assert!(style(&ws, "C32").border_diagonal.is_some());
}

#[test]
fn source_dimensions_are_reported_in_source_units() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Dims");
    let l = &ws.layout;
    assert_eq!(l.default_col_width, Some(12.7109375));
    assert_eq!(l.default_row_height, Some(15.0));
    let a = l.column_spec(0).unwrap();
    assert_eq!(a.width, Some(2.7109375));
    assert!(a.custom_width);
    assert_eq!(l.column_spec(1).unwrap().width, Some(20.7109375));
    assert_eq!(
        l.column_spec(3).unwrap().width,
        Some(50.0),
        "C:D share one range"
    );
    assert_eq!(l.column_spec(4).unwrap().width, Some(0.0));
    assert!(l.column_spec(5).is_none());
    let tall = l.row_spec(1).unwrap();
    assert_eq!((tall.height_pt, tall.custom_height), (Some(45.0), true));
    assert_eq!(l.row_spec(2).unwrap().height_pt, Some(0.0));

    let vp = ws.viewport_abs(0, 4, 0, 4, 64, None);
    assert_eq!(vp.rows[1].height_pt, Some(45.0));
    assert!(vp.rows[1].custom_height);
    assert_eq!(vp.rows[0].height_pt, None);
}

#[test]
fn wrap_and_alignment_resolve() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Wrap");
    let w = style(&ws, "A1");
    assert!(w.wrap);
    assert_eq!(w.valign.as_deref(), Some("top"));
    assert_eq!(ws.style_id_at(1, 0), 0, "A2 is unwrapped and unstyled");

    // Source windows carry multiline text for wrapped cells only.
    use specio_core::models::numfmt::Locale;
    let vp = ws.viewport_abs(0, 2, 0, 4, 256, Some(&Locale::EN_US));
    let b1 = &vp.rows[0].cells[1];
    assert_eq!(b1.text.as_deref(), Some("line one\nline two\nline three"));
    assert!(
        !b1.cell.display.contains('\n'),
        "the single-line display stays single-line"
    );
    assert!(vp.rows[1].cells[0].text.is_none(), "A2 does not wrap");
    let plain = ws.viewport_abs(0, 2, 0, 4, 256, None);
    assert!(plain.rows[0].cells.iter().all(|c| c.text.is_none()));
}

#[test]
fn panes_frozen_split_and_origin() {
    let (mgr, id) = open("presentation.xlsx");
    let p = sheet(&mgr, &id, "FreezeRows").layout.pane;
    assert_eq!(
        (p.kind, p.frozen_rows, p.frozen_cols, p.scroll_row),
        (PaneKind::Frozen, 2, 0, 2)
    );
    let p = sheet(&mgr, &id, "FreezeCols").layout.pane;
    assert_eq!((p.frozen_rows, p.frozen_cols, p.scroll_col), (0, 2, 2));
    let p = sheet(&mgr, &id, "FreezeBoth").layout.pane;
    assert_eq!((p.frozen_rows, p.frozen_cols), (1, 1));
    let p = sheet(&mgr, &id, "FreezeOrigin").layout.pane;
    assert_eq!(
        (p.origin_row, p.origin_col),
        (4, 2),
        "sheetView topLeftCell C5"
    );
    assert_eq!((p.frozen_rows, p.frozen_cols), (2, 1));
    assert_eq!((p.scroll_row, p.scroll_col), (8, 3), "pane topLeftCell D9");
    let split = sheet(&mgr, &id, "Split");
    assert_eq!(split.layout.pane.kind, PaneKind::SplitUnsupported);
    assert_eq!(split.layout.pane.frozen_rows, 0);
    assert!(split
        .layout
        .diagnostics
        .iter()
        .any(|d| d.message.contains("split panes")));
}

#[test]
fn hidden_rows_and_columns_keep_coordinates() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Hidden");
    assert!(ws.layout.column_spec(1).unwrap().hidden);
    assert!(ws.layout.column_spec(3).unwrap().hidden);
    assert!(ws.layout.column_spec(2).is_none());
    assert_eq!(ws.layout.hidden_row_runs(), (vec![[1, 1], [5, 6]], false));
    let vp = ws.viewport_abs(0, 8, 0, 6, 64, None);
    assert!(vp.rows[1].hidden && vp.rows[5].hidden && !vp.rows[4].hidden);
    assert_eq!(
        vp.rows[1].cells[2].cell_ref, "C2",
        "hidden rows keep their cells"
    );
}

#[test]
fn merges_are_indexed_and_reported_per_window() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Merges");
    assert_eq!(ws.merged_regions.len(), 4);
    let (r, c) = at("C1");
    let m = ws.merge_info_at(r, c).unwrap();
    assert_eq!(
        (m.anchor_ref.as_str(), m.role.as_str()),
        ("A1", "horizontal")
    );
    assert_eq!(ws.merge_info_at(4, 3).unwrap().range_ref, "C3:E5");
    assert!(ws.merge_info_at(6, 0).is_none());

    // A window starting inside A8:B10 still reports the region anchored outside it.
    let vp = ws.viewport_abs(8, 4, 1, 3, 64, None);
    assert_eq!(vp.merges.len(), 1);
    let m = &vp.merges[0];
    assert_eq!((m.r1, m.c1, m.r2, m.c2), (7, 0, 9, 1));
    // The merged title's interior cells carry the source style (bottom border) though blank.
    assert!(style(&ws, "D1").border_bottom.is_some());
}

#[test]
fn absolute_viewport_starts_at_a1_on_offset_sheets() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Sparse");
    assert_eq!((ws.start_row, ws.start_col), (19, 5));
    let (er, ec) = ws.sheet_extent();
    assert_eq!((er, ec), (199, 25));
    let vp = ws.viewport_abs(0, 25, 0, 8, 64, None);
    assert_eq!(vp.abs_row_offset, Some(0));
    assert_eq!(vp.extent_rows, Some(200));
    assert_eq!(vp.extent_cols, Some(26));
    assert_eq!(vp.rows.len(), 25);
    assert_eq!(vp.rows[19].cells[5].cell.display, "starts at F20");
    assert_eq!(vp.columns[0].letters, "A");
    // Offsets past the extent clamp instead of failing.
    let tail = ws.viewport_abs(10_000, 5, 10_000, 5, 64, None);
    assert!(tail.rows.is_empty() && tail.columns.is_empty());
    // The legacy relative viewport is unchanged.
    let legacy = ws.viewport(0, 2, 0, 2, 64);
    assert_eq!(legacy.rows[0].abs_row, 19);
    assert!(legacy.abs_row_offset.is_none());
}

#[test]
fn hidden_sheets_are_flagged_in_metadata() {
    let (mgr, id) = open("presentation.xlsx");
    let meta = mgr
        .get_clone(&id)
        .unwrap()
        .workbook
        .as_ref()
        .unwrap()
        .metadata();
    let secret = meta.sheets.iter().find(|s| s.name == "Secret").unwrap();
    assert_eq!(secret.visibility, SheetVisibility::Hidden);
    let plain = meta.sheets.iter().find(|s| s.name == "Plain").unwrap();
    assert_eq!(plain.visibility, SheetVisibility::Visible);
}

#[test]
fn number_formats_are_carried_but_values_stay_raw() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "NumFmt");
    let two = style(&ws, "B4");
    assert_eq!(
        (two.num_fmt_id, two.num_fmt.as_deref()),
        (Some(2), Some("0.00"))
    );
    assert_eq!(
        style(&ws, "B15").num_fmt.as_deref(),
        Some("\"R$\" #,##0.00;-\"R$\" #,##0.00;\"-\"")
    );
    assert_eq!(style(&ws, "B18").num_fmt.as_deref(), Some("dd/mm/yyyy"));
    assert_eq!(style(&ws, "B2").num_fmt, None, "General is the default");
    // Values are untouched: the R$ cell keeps its raw number.
    let (r, c) = at("B15");
    assert_eq!(ws.cells[&(r, c)].value.raw, "1234.5");
    let (r, c) = at("B18");
    assert_eq!(ws.cells[&(r, c)].value.kind, CellKind::Date);
}

#[test]
fn absolute_viewports_format_numbers_in_the_viewer_locale() {
    use specio_core::models::numfmt::Locale;
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "NumFmt");
    let fmt = |loc: &str| {
        let vp = ws.viewport_abs(0, 25, 1, 1, 64, Some(&Locale::parse(loc)));
        let mut out = std::collections::BTreeMap::new();
        for row in &vp.rows {
            let c = &row.cells[0];
            out.insert(
                c.cell_ref.clone(),
                (c.formatted.clone(), c.formatted_color.clone()),
            );
        }
        out
    };
    let en = fmt("en_US.UTF-8");
    let get = |m: &std::collections::BTreeMap<String, (Option<String>, Option<String>)>,
               r: &str| { m.get(r).and_then(|v| v.0.clone()) };
    assert_eq!(get(&en, "B2"), None, "General is left to the viewer");
    assert_eq!(get(&en, "B3").as_deref(), Some("1235"));
    assert_eq!(get(&en, "B4").as_deref(), Some("1234.50"));
    assert_eq!(get(&en, "B5").as_deref(), Some("1,234,568"));
    assert_eq!(get(&en, "B6").as_deref(), Some("-1,234,567.89"));
    assert_eq!(get(&en, "B7").as_deref(), Some("26%"));
    assert_eq!(get(&en, "B9").as_deref(), Some("1.23E+04"));
    assert_eq!(
        get(&en, "B10").as_deref(),
        Some("8/15/2026"),
        "id 14 is the short date"
    );
    assert_eq!(get(&en, "B11").as_deref(), Some("15-Aug-26"));
    assert_eq!(get(&en, "B12").as_deref(), Some("6:00 PM"));
    assert_eq!(get(&en, "B14").as_deref(), Some("text"));
    assert_eq!(get(&en, "B15").as_deref(), Some("R$ 1,234.50"));
    assert_eq!(get(&en, "B16").as_deref(), Some("-"));
    assert_eq!(
        en.get("B17").map(|v| (v.0.as_deref(), v.1.as_deref())),
        Some((Some("-R$ 42.10"), Some("#FF0000")))
    );
    assert_eq!(get(&en, "B18").as_deref(), Some("15/08/2026"));
    assert_eq!(get(&en, "B19").as_deref(), Some("Aug/26"));
    assert_eq!(get(&en, "B21").as_deref(), Some("Saturday, 15 August"));
    assert_eq!(get(&en, "B22").as_deref(), Some("12:30:00"));

    let pt = fmt("pt_BR");
    assert_eq!(get(&pt, "B10").as_deref(), Some("15/08/2026"));
    assert_eq!(get(&pt, "B15").as_deref(), Some("R$ 1.234,50"));
    assert_eq!(get(&pt, "B19").as_deref(), Some("ago/26"));
    assert_eq!(get(&pt, "B21").as_deref(), Some("sábado, 15 agosto"));

    // Without a locale (semantic view) nothing is formatted, and stored values never change.
    let plain = ws.viewport_abs(0, 25, 1, 1, 64, None);
    assert!(plain.rows.iter().all(|r| r.cells[0].formatted.is_none()));
    let (r, c) = at("B15");
    assert_eq!(ws.cells[&(r, c)].value.raw, "1234.5");
}

#[test]
fn styles_in_a_viewport_are_limited_to_referenced_ids() {
    let (mgr, id) = open("presentation.xlsx");
    let ws = sheet(&mgr, &id, "Fills");
    let vp = ws.viewport_abs(0, 2, 0, 1, 64, None);
    let ids: std::collections::BTreeSet<u32> = vp
        .rows
        .iter()
        .flat_map(|r| r.cells.iter().map(|c| c.style_id))
        .filter(|&i| i != 0)
        .collect();
    let keys: std::collections::BTreeSet<u32> = vp.styles.keys().copied().collect();
    assert_eq!(ids, keys);
    assert!(ws.styles.len() > keys.len() + 5);
}

#[test]
fn malformed_presentation_degrades_without_losing_values() {
    let (mgr, id) = open("malformed.xlsx");
    let ws = mgr
        .get_clone(&id)
        .unwrap()
        .require_active_worksheet()
        .unwrap();
    assert_eq!(ws.cells.len(), 4, "every value still loads");
    assert_eq!(ws.layout.pane.kind, PaneKind::None);
    assert!(ws.layout.show_grid_lines);
    assert!(ws
        .layout
        .columns
        .iter()
        .all(|c| c.width.unwrap_or(0.0) <= 255.0));
    assert!(ws
        .layout
        .rows
        .iter()
        .all(|r| r.height_pt.unwrap_or(0.0) <= 409.0));
    assert_eq!(
        ws.style_id_at(0, 0),
        0,
        "unknown style index maps to the default"
    );
    assert!(ws.style_id_at(0, 1) != 0);
    assert!(ws.layout.diagnostics.len() >= 5);
    assert!(ws.merged_regions.iter().any(|m| m.range_ref == "B2:D4"));
}

#[test]
fn entity_expansion_is_rejected_quickly() {
    let t = Instant::now();
    let mgr = SessionManager::new();
    let res = mgr.open_session(
        SourceSpec::File {
            path: fixture("entities.xlsx"),
        },
        None,
        DelimitedOptions::default(),
        &CancelToken::new(),
        |_, _, _| {},
    );
    assert!(t.elapsed() < Duration::from_secs(2));
    match res {
        Err(e) => assert!(e.to_string().len() < 4096, "error stays small"),
        Ok(snap) => {
            let ws = mgr
                .get_clone(&snap.session_id)
                .unwrap()
                .require_active_worksheet()
                .unwrap();
            assert!(ws.cells.values().all(|c| c.value.raw.len() < 4096));
        }
    }
}

#[test]
fn budget_report_layout_resolves() {
    let (mgr, id) = open("budget_report.xlsx");
    let ws = mgr
        .get_clone(&id)
        .unwrap()
        .require_active_worksheet()
        .unwrap();
    let l = &ws.layout;
    assert!(!l.show_grid_lines);
    assert_eq!(
        (l.pane.kind, l.pane.frozen_rows, l.pane.frozen_cols),
        (PaneKind::Frozen, 4, 3)
    );
    assert_eq!((l.pane.scroll_row, l.pane.scroll_col), (4, 3));
    assert_eq!(l.column_spec(2).unwrap().width, Some(38.0));
    let head = style(&ws, "A4");
    assert!(head.bold && head.wrap);
    assert_eq!(
        (head.fg.as_deref(), head.bg.as_deref()),
        (Some("#FFFFFF"), Some("#1F3864"))
    );
    assert_eq!(style(&ws, "A5").fg.as_deref(), Some("#0000FF"));
    assert!(style(&ws, "F5").num_fmt.as_deref().unwrap().contains("R$"));
    assert_eq!(style(&ws, "G4").num_fmt.as_deref(), Some("mmm/yy"));
    let sub = style(&ws, "B23");
    assert_eq!(sub.border_top.unwrap().style, "thin");
    assert_eq!(sub.bg.as_deref(), Some("#D9E1F2"));
    assert_eq!(l.row_spec(3).unwrap().height_pt, Some(30.0));
}

/// The one-pass reader must agree with the two-pass reader it replaced on every fixture sheet.
#[test]
fn one_pass_reader_matches_two_pass_reader() {
    let root = format!("{}/..", env!("CARGO_MANIFEST_DIR"));
    let files = [
        format!("{root}/tests/fixtures/xlsx/presentation.xlsx"),
        format!("{root}/tests/fixtures/xlsx/budget_report.xlsx"),
        format!("{root}/tests/fixtures/xlsx/malformed.xlsx"),
        format!("{root}/tests/fixtures/wide_600_cols.xlsx"),
        format!("{root}/examples/financial_report.xlsx"),
    ];
    let mut checked = 0;
    for path in files {
        let source = DataSource::from_spec(SourceSpec::File { path: path.clone() }).unwrap();
        let names = {
            use calamine::Reader;
            let f = std::io::BufReader::new(std::fs::File::open(&path).unwrap());
            calamine::Xlsx::new(f).unwrap().sheet_names()
        };
        for name in names {
            let diffs = reader_parity_report(&source, &name).unwrap();
            assert!(diffs.is_empty(), "{path} / {name}: {diffs:?}");
            checked += 1;
        }
    }
    assert!(checked >= 20);
}
