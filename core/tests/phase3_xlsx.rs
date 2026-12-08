use std::fs;

use specio_core::adapters::delimited::DelimitedOptions;
use specio_core::models::workbook::{WorkbookSearchMode, WorkbookSearchQuery};
use specio_core::models::CellKind;
use specio_core::operations::export::ExportFormat;
use specio_core::operations::filter::{FilterCondition, FilterOp, FilterSpec, LogicalCombinator};
use specio_core::operations::sort::{NullOrder, SortDirection, SortKey};
use specio_core::sessions::cancel::CancelToken;
use specio_core::sessions::SessionManager;
use specio_core::sources::SourceSpec;
use tempfile::tempdir;

/// Minimal pure-Rust uncompressed ZIP writer (method 0 = STORE) for deterministic `.xlsx` fixtures.
fn build_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut central = Vec::new();

    for &(name, data) in entries {
        let crc = crc32(data);
        let offset = out.len() as u32;
        let name_bytes = name.as_bytes();
        let len = data.len() as u32;

        // Local file header
        out.extend_from_slice(b"PK\x03\x04");
        out.extend_from_slice(&20u16.to_le_bytes()); // version needed
        out.extend_from_slice(&0u16.to_le_bytes()); // flags
        out.extend_from_slice(&0u16.to_le_bytes()); // compression = STORE
        out.extend_from_slice(&0u16.to_le_bytes()); // mod time
        out.extend_from_slice(&0u16.to_le_bytes()); // mod date
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes()); // extra len
        out.extend_from_slice(name_bytes);
        out.extend_from_slice(data);

        // Central directory header
        central.extend_from_slice(b"PK\x01\x02");
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&crc.to_le_bytes());
        central.extend_from_slice(&len.to_le_bytes());
        central.extend_from_slice(&len.to_le_bytes());
        central.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes()); // extra
        central.extend_from_slice(&0u16.to_le_bytes()); // comment
        central.extend_from_slice(&0u16.to_le_bytes()); // disk
        central.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
        central.extend_from_slice(&0u32.to_le_bytes()); // external attrs
        central.extend_from_slice(&offset.to_le_bytes());
        central.extend_from_slice(name_bytes);
    }

    let cd_offset = out.len() as u32;
    let cd_size = central.len() as u32;
    out.extend_from_slice(&central);

    // End of central directory
    out.extend_from_slice(b"PK\x05\x06");
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&cd_size.to_le_bytes());
    out.extend_from_slice(&cd_offset.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

fn crc32(bytes: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in bytes {
        crc ^= b as u32;
        for _ in 0..8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ 0xEDB8_8320;
            } else {
                crc >>= 1;
            }
        }
    }
    !crc
}

/// Build a 2-sheet `.xlsx`:
/// - Sheet 1 ("Sales"): starts at A1, contains strings, integers, floats, booleans, formulas + cached values, and an Excel #DIV/0! error.
/// - Sheet 2 ("OffsetNotes"): sparse offset range starting at C4 (NEVER shifted to A1!) with a formula that has NO cached value.
fn sample_xlsx_bytes() -> Vec<u8> {
    let content_types = r#"<?xml version="1.0" encoding="UTF-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
</Types>"#;

    let root_rels = r#"<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>"#;

    let workbook = r#"<?xml version="1.0" encoding="UTF-8"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Sales" sheetId="1" r:id="rId1"/>
    <sheet name="OffsetNotes" sheetId="2" r:id="rId2"/>
  </sheets>
</workbook>"#;

    let wb_rels = r#"<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>
  <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>"#;

    let styles = r#"<?xml version="1.0" encoding="UTF-8"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <fonts count="1"><font><name val="Calibri"/></font></fonts>
  <fills count="1"><fill><patternFill patternType="none"/></fill></fills>
  <borders count="1"><border/></borders>
  <cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellXfs>
</styleSheet>"#;

    let sheet1 = r#"<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetData>
    <row r="1">
      <c r="A1" t="inlineStr"><is><t>Product</t></is></c>
      <c r="B1" t="inlineStr"><is><t>Units</t></is></c>
      <c r="C1" t="inlineStr"><is><t>Price</t></is></c>
      <c r="D1" t="inlineStr"><is><t>Revenue</t></is></c>
      <c r="E1" t="inlineStr"><is><t>Active</t></is></c>
    </row>
    <row r="2">
      <c r="A2" t="inlineStr"><is><t>Laptop</t></is></c>
      <c r="B2"><v>120</v></c>
      <c r="C2"><v>999</v></c>
      <c r="D2"><f>B2*C2</f><v>119880</v></c>
      <c r="E2" t="b"><v>1</v></c>
    </row>
    <row r="3">
      <c r="A3" t="inlineStr"><is><t>Monitor</t></is></c>
      <c r="B3"><v>84</v></c>
      <c r="C3"><v>249.5</v></c>
      <c r="D3"><f>B3*C3</f><v>20958</v></c>
      <c r="E3" t="b"><v>0</v></c>
    </row>
    <row r="4">
      <c r="A4" t="inlineStr"><is><t>BrokenRatio</t></is></c>
      <c r="B4"><v>0</v></c>
      <c r="D4" t="e"><f>10/B4</f><v>#DIV/0!</v></c>
    </row>
  </sheetData>
</worksheet>"#;

    // Offset sheet starting at C4 with horizontal merge (C4:D4), sparse gap, and formula-only cell at E6
    let sheet2 = r#"<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetData>
    <row r="4">
      <c r="C4" t="inlineStr"><is><t>Metric</t></is></c>
      <c r="E4" t="inlineStr"><is><t>Value</t></is></c>
    </row>
    <row r="6">
      <c r="C6" t="inlineStr"><is><t>UncachedTotal</t></is></c>
      <c r="E6"><f>SUM(Sales!D2:D3)</f></c>
    </row>
  </sheetData>
  <mergeCells count="1">
    <mergeCell ref="C4:D4"/>
  </mergeCells>
</worksheet>"#;

    build_zip(&[
        ("[Content_Types].xml", content_types.as_bytes()),
        ("_rels/.rels", root_rels.as_bytes()),
        ("xl/workbook.xml", workbook.as_bytes()),
        ("xl/_rels/workbook.xml.rels", wb_rels.as_bytes()),
        ("xl/styles.xml", styles.as_bytes()),
        ("xl/worksheets/sheet1.xml", sheet1.as_bytes()),
        ("xl/worksheets/sheet2.xml", sheet2.as_bytes()),
    ])
}

#[test]
fn opens_multi_sheet_xlsx_preserves_offset_coords_formulas_and_projects_dataset() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("financial_report.xlsx");
    let raw_bytes = sample_xlsx_bytes();
    fs::write(&path, &raw_bytes).unwrap();

    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::File {
                path: path.to_string_lossy().to_string(),
            },
            None,
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

    assert_eq!(snap.format, "xlsx");
    assert_eq!(snap.default_view, "workbook");
    let wb_meta = snap.workbook_meta.as_ref().unwrap();
    assert_eq!(wb_meta.sheet_count, 2);
    assert_eq!(wb_meta.sheets[0].name, "Sales");
    assert!(wb_meta.sheets[0].loaded);
    assert_eq!(wb_meta.sheets[1].name, "OffsetNotes");
    assert!(
        !wb_meta.sheets[1].loaded,
        "sheet 2 must load lazily on demand"
    );

    // Inspect formula cell D2 (row 1, col 3): formula =B2*C2 + cached value 119880
    let state = mgr.get_clone(&snap.session_id).unwrap();
    let ws1 = state.require_active_worksheet().unwrap();
    let d2 = ws1.inspect_cell(1, 3, None);
    assert_eq!(d2.full_ref, "Sales!D2");
    assert_eq!(d2.formula.as_deref(), Some("=B2*C2"));
    assert!(d2.is_cached_formula_result);
    assert!(d2.has_cached_value);
    assert_eq!(d2.cell.raw, "119880");

    // Inspect Excel error cell D4 (#DIV/0!)
    let d4 = ws1.inspect_cell(3, 3, None);
    assert_eq!(d4.cell.kind, CellKind::Invalid);
    assert_eq!(d4.formula.as_deref(), Some("=10/B4"));

    // Blank sparse cell C4 is Blank (NOT Empty string)
    let c4 = ws1.inspect_cell(3, 2, None);
    assert_eq!(c4.cell.kind, CellKind::Blank);

    // Search formulas finds B2*C2
    let fsearch = ws1
        .search(
            &WorkbookSearchQuery {
                query: "B2*C2".into(),
                mode: WorkbookSearchMode::Plain,
                case_sensitive: false,
                include_formulas: true,
                max_matches: None,
            },
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(fsearch.total_matches, 1);
    assert_eq!(fsearch.matches[0].cell_ref, "D2");
    assert_eq!(fsearch.matches[0].matched_on, "formula");

    // Project Dataset Mode on A1:E3 (header row 1, data rows 2..3) -> filter & sort without changing workbook!
    let ds_snap = mgr
        .project_workbook_dataset(
            &snap.session_id,
            Some("A1:E3"),
            None,
            None,
            None,
            None,
            Some(true),
        )
        .unwrap();
    assert_eq!(ds_snap.table_meta.as_ref().unwrap().total_rows, 2);
    assert_eq!(
        ds_snap.table_meta.as_ref().unwrap().columns[0].name,
        "Product"
    );
    assert_eq!(
        ds_snap.table_meta.as_ref().unwrap().columns[3].name,
        "Revenue"
    );

    let filt = mgr
        .update_filters(
            &snap.session_id,
            FilterSpec {
                combinator: LogicalCombinator::And,
                filters: vec![FilterCondition {
                    column: 3,
                    op: FilterOp::Gt,
                    value: Some("50000".into()),
                    case_sensitive: false,
                }],
            },
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(filt.table_meta.as_ref().unwrap().filtered_rows, 1);

    mgr.update_sort(
        &snap.session_id,
        vec![SortKey {
            column: 1,
            direction: SortDirection::Desc,
            nulls: NullOrder::Last,
        }],
        &CancelToken::new(),
    )
    .unwrap();

    // Switch to Sheet 2 ("OffsetNotes") -> loads lazily and preserves C4:E6 coordinates WITHOUT shifting to A1!
    let s2_snap = mgr
        .select_workbook_sheet(&snap.session_id, Some(1), None, &CancelToken::new())
        .unwrap();
    let s2_meta = &s2_snap.workbook_meta.as_ref().unwrap().sheets[1];
    assert!(s2_meta.loaded);
    assert_eq!(s2_meta.range_ref, "C4:E6");
    assert_eq!(s2_meta.start_row, 3); // 0-based row 3 = Excel row 4!
    assert_eq!(s2_meta.start_col, 2); // 0-based col 2 = Excel col C!

    let ws2 = mgr
        .get_clone(&snap.session_id)
        .unwrap()
        .require_active_worksheet()
        .unwrap();
    let vp2 = ws2.viewport(0, 10, 0, 10, 128);
    assert_eq!(vp2.columns[0].letters, "C");
    assert_eq!(vp2.rows[0].excel_row, 4);
    assert_eq!(vp2.rows[0].cells[0].cell_ref, "C4");
    assert_eq!(vp2.rows[0].cells[0].cell.display, "Metric");
    assert_eq!(vp2.rows[0].cells[1].cell.kind, CellKind::Blank); // D4 covered cell is Blank
    let d4_merge = vp2.rows[0].cells[1]
        .merge
        .as_ref()
        .expect("D4 should report merged cell info");
    assert_eq!(d4_merge.range_ref, "C4:D4");
    assert_eq!(d4_merge.anchor_ref, "C4");
    assert!(!d4_merge.is_anchor);
    assert_eq!(d4_merge.role, "horizontal");
    assert_eq!(d4_merge.anchor_preview.as_deref(), Some("Metric"));

    // Inspecting covered cell D4 resolves its anchor's value ("Metric") alongside merge metadata
    let d4_insp = ws2.inspect_cell(3, 3, None);
    assert_eq!(d4_insp.cell.raw, "Metric");
    assert_eq!(d4_insp.merge.as_ref().unwrap().range_ref, "C4:D4");

    // Formula-only cell E6 has formula =SUM(Sales!D2:D3) and has_cached_value = false
    let e6 = ws2.inspect_cell(5, 4, None);
    assert_eq!(e6.cell_ref, "E6");
    assert_eq!(e6.formula.as_deref(), Some("=SUM(Sales!D2:D3)"));
    assert!(!e6.has_cached_value);

    // Export refuses overwriting the workbook itself
    let overwrite_err = ws1
        .export_range(
            &state.source,
            ExportFormat::Csv,
            (0, 0, 2, 3),
            false,
            Some(&path.to_string_lossy()),
        )
        .unwrap_err();
    assert_eq!(overwrite_err.code(), "PERMISSION_DENIED");

    // Original workbook remains byte-for-byte untouched!
    assert_eq!(fs::read(&path).unwrap(), raw_bytes);
}

#[test]
fn rejects_encrypted_ole2_and_corrupt_xlsx_gracefully() {
    let dir = tempdir().unwrap();
    let mgr = SessionManager::new();

    // Encrypted / legacy OLE2 header
    let enc_path = dir.path().join("secret.xlsx");
    fs::write(
        &enc_path,
        b"\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1fake encrypted payload",
    )
    .unwrap();
    let err = mgr
        .open_session(
            SourceSpec::File {
                path: enc_path.to_string_lossy().to_string(),
            },
            None,
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap_err();
    assert_eq!(err.code(), "PERMISSION_DENIED");

    // Corrupt non-ZIP payload
    let bad_path = dir.path().join("corrupt.xlsx");
    fs::write(&bad_path, b"not a zip archive at all").unwrap();
    let err2 = mgr
        .open_session(
            SourceSpec::File {
                path: bad_path.to_string_lossy().to_string(),
            },
            None,
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap_err();
    assert_eq!(err2.code(), "PARSE_ERROR");
}
