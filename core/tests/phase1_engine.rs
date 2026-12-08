use std::fs;

use specio_core::adapters::delimited::DelimitedOptions;
use specio_core::models::CellKind;
use specio_core::operations::export::{export_selection, ExportFormat, ExportRequest};
use specio_core::operations::filter::{FilterCondition, FilterOp, FilterSpec, LogicalCombinator};
use specio_core::operations::search::{search_table, SearchMode, SearchQuery};
use specio_core::operations::sort::{NullOrder, SortDirection, SortKey};
use specio_core::sessions::cancel::CancelToken;
use specio_core::sessions::SessionManager;
use specio_core::sources::SourceSpec;
use tempfile::tempdir;

#[test]
fn opens_csv_with_adversarial_filename_and_preserves_original_file_untouched() {
    let dir = tempdir().unwrap();
    let file_path = dir.path().join("sales '2026' $(echo hi) 日本語.csv");
    let content = "sku,product,stock,price,notes\n00101,Laptop,120,999.00,\n00102,Monitor,84,249.50,null\n00103,Mouse,0,39.00,\"quoted \"\"null\"\"\"\n00104,Cable,25,12.00\n";
    fs::write(&file_path, content).unwrap();
    let before_bytes = fs::read(&file_path).unwrap();

    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::File {
                path: file_path.to_string_lossy().to_string(),
            },
            None,
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

    let tm = snap.table_meta.as_ref().unwrap();
    assert_eq!(snap.format, "csv");
    assert_eq!(tm.total_rows, 4);
    assert_eq!(tm.total_cols, 5);
    assert!(!snap.source_info.stale);

    // Filter + sort + export
    let filtered = mgr
        .update_filters(
            &snap.session_id,
            FilterSpec {
                combinator: LogicalCombinator::And,
                filters: vec![FilterCondition {
                    column: 2,
                    op: FilterOp::Gte,
                    value: Some("25".into()),
                    case_sensitive: false,
                }],
            },
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(filtered.table_meta.as_ref().unwrap().filtered_rows, 3);
    assert_eq!(filtered.view_revision, 2);

    let sorted = mgr
        .update_sort(
            &snap.session_id,
            vec![SortKey {
                column: 3,
                direction: SortDirection::Asc,
                nulls: NullOrder::Last,
            }],
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(sorted.view_revision, 3);

    let state = mgr.get_clone(&snap.session_id).unwrap();
    let table = state.require_table().unwrap();
    let rows = state.all_view_rows();
    // Filtered rows (stock >= 25) sorted by price ASC: Cable(12.00)=3, Monitor(249.50)=1, Laptop(999.00)=0
    assert_eq!(rows, vec![3, 1, 0]);

    // Refuse overwriting the source file on export
    let overwrite_err = export_selection(
        table,
        &rows,
        &ExportRequest {
            format: ExportFormat::Csv,
            row_start: 0,
            row_end: 2,
            cols: None,
            include_header: true,
            destination: Some(file_path.to_string_lossy().to_string()),
        },
    )
    .unwrap_err();
    assert_eq!(overwrite_err.code(), "PERMISSION_DENIED");

    // Export JSON inline preserves distinct types
    let json_export = export_selection(
        table,
        &rows,
        &ExportRequest {
            format: ExportFormat::Json,
            row_start: 0,
            row_end: 2,
            cols: Some(vec![0, 1, 4]),
            include_header: true,
            destination: None,
        },
    )
    .unwrap();
    let parsed_json: serde_json::Value =
        serde_json::from_str(json_export.content.as_deref().unwrap()).unwrap();
    assert_eq!(parsed_json[0]["sku"], "00104"); // leading zeros preserved!
    assert_eq!(parsed_json[0]["notes"], serde_json::Value::Null); // missing -> null
    assert_eq!(parsed_json[1]["notes"], serde_json::Value::Null); // null -> null
    assert_eq!(parsed_json[2]["notes"], ""); // empty -> ""

    // Verify original file is byte-for-byte unchanged!
    let after_bytes = fs::read(&file_path).unwrap();
    assert_eq!(before_bytes, after_bytes);
}

#[test]
fn detects_file_staleness_and_refreshes_session() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("mutable.tsv");
    fs::write(&path, "a\tb\n1\talpha\n2\tbeta\n").unwrap();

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
    assert_eq!(snap.format, "tsv");
    assert_eq!(snap.table_meta.as_ref().unwrap().total_rows, 2);
    assert!(!snap.source_info.stale);

    // Mutate file externally
    fs::write(&path, "a\tb\n1\talpha\n2\tbeta\n3\tgamma\n").unwrap();
    let meta = mgr.get_clone(&snap.session_id).unwrap().snapshot();
    assert!(meta.source_info.stale);

    // Refresh updates rows & increments source_revision
    let refreshed = mgr
        .refresh_session(&snap.session_id, None, &CancelToken::new(), |_, _, _| {})
        .unwrap();
    assert_eq!(refreshed.source_revision, 2);
    assert_eq!(refreshed.table_meta.as_ref().unwrap().total_rows, 3);
    assert!(!refreshed.source_info.stale);
}

#[test]
fn cancellation_stops_open_cleanly() {
    let cancel = CancelToken::new();
    cancel.cancel();

    let mgr = SessionManager::new();
    let err = mgr
        .open_session(
            SourceSpec::Buffer {
                name: "cancelled.csv".into(),
                content: "a,b\n1,2\n3,4\n".into(),
                path: None,
            },
            Some("csv".into()),
            DelimitedOptions::default(),
            &cancel,
            |_, _, _| {},
        )
        .unwrap_err();
    assert_eq!(err.code(), "CANCELLED");
}

#[test]
fn search_supports_plain_regex_and_column_scope() {
    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::Buffer {
                name: "search.csv".into(),
                content: "id,city,note\n1,Boston,red box\n2,Austin,blue Box\n3,Chicago,green\n"
                    .into(),
                path: None,
            },
            Some("csv".into()),
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

    let state = mgr.get_clone(&snap.session_id).unwrap();
    let table = state.require_table().unwrap();
    let rows = state.all_view_rows();

    // Case-insensitive plain search
    let res = search_table(
        table,
        &rows,
        &SearchQuery {
            query: "box".into(),
            mode: SearchMode::Plain,
            case_sensitive: false,
            column: None,
            max_matches: None,
        },
        &CancelToken::new(),
    )
    .unwrap();
    assert_eq!(res.total_matches, 2);
    assert_eq!(res.matches[0].view_row, 0);
    assert_eq!(res.matches[0].col_index, 2);
    assert_eq!(res.matches[1].view_row, 1);

    // Column-scoped regex search
    let re_res = search_table(
        table,
        &rows,
        &SearchQuery {
            query: "^(Bos|Aus)".into(),
            mode: SearchMode::Regex,
            case_sensitive: true,
            column: Some(1),
            max_matches: None,
        },
        &CancelToken::new(),
    )
    .unwrap();
    assert_eq!(re_res.total_matches, 2);

    // Headerless CSV override works
    let headerless = mgr
        .open_session(
            SourceSpec::Buffer {
                name: "noheader.csv".into(),
                content: "10,20,30\n40,50,60\n".into(),
                path: None,
            },
            Some("csv".into()),
            DelimitedOptions {
                delimiter: None,
                has_header: Some(false),
            },
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();
    let hl_meta = headerless.table_meta.as_ref().unwrap();
    assert!(!hl_meta.has_header);
    assert_eq!(hl_meta.total_rows, 2);
    assert_eq!(hl_meta.columns[0].name, "col_1");
    let r0 = mgr
        .get_clone(&headerless.session_id)
        .unwrap()
        .require_table()
        .unwrap()
        .read_row(0)
        .unwrap();
    assert_eq!(r0[0].kind, CellKind::Integer);
    assert_eq!(r0[0].int_val, Some(10));
}
