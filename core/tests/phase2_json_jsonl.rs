use specio_core::adapters::delimited::DelimitedOptions;
use specio_core::models::tree::{JsonNodeKind, TreeSearchMode, TreeSearchQuery, TreeSearchTarget};
use specio_core::models::CellKind;
use specio_core::operations::filter::{FilterCondition, FilterOp, FilterSpec, LogicalCombinator};
use specio_core::operations::sort::{NullOrder, SortDirection, SortKey};
use specio_core::sessions::cancel::CancelToken;
use specio_core::sessions::SessionManager;
use specio_core::sources::SourceSpec;

#[test]
fn opens_nested_json_with_lazy_children_search_and_pointer_escaping() {
    let json = r#"{
  "user": {
    "id": 1024,
    "name": "Alice",
    "a/b~c": "escaped-key",
    "active": true
  },
  "permissions": ["read", "write", "admin"],
  "metadata": {
    "big_id": 9007199254740999
  }
}"#;

    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::Buffer {
                name: "response.json".into(),
                content: json.into(),
                path: None,
            },
            Some("json".into()),
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

    assert_eq!(snap.format, "json");
    assert_eq!(snap.default_view, "tree");
    assert_eq!(snap.available_views, vec!["tree", "raw"]);
    assert!(snap.table_meta.is_none());

    let state = mgr.get_clone(&snap.session_id).unwrap();
    let tree = state.require_tree().unwrap();

    let root_children = tree.children_page(0, 0, 10, 128).unwrap();
    assert_eq!(root_children.total_children, 3);
    assert_eq!(root_children.children[0].label, "user");
    assert_eq!(root_children.children[1].label, "permissions");
    assert_eq!(root_children.children[2].label, "metadata");

    // Search for escaped key value and verify RFC 6901 pointer & ancestor chain
    let found = tree
        .search(
            &TreeSearchQuery {
                query: "escaped-key".into(),
                mode: TreeSearchMode::Plain,
                target: TreeSearchTarget::Values,
                case_sensitive: false,
                max_matches: None,
            },
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(found.total_matches, 1);
    assert_eq!(found.matches[0].pointer, "/user/a~1b~0c");
    assert_eq!(found.matches[0].jsonpath, "$.user[\"a/b~c\"]");
    assert_eq!(found.matches[0].ancestor_ids.len(), 2); // root -> user

    // Large integer (> 2^53) preserved losslessly with precision warning
    assert_eq!(tree.precision_warning_count, 1);
    let big_found = tree
        .search(
            &TreeSearchQuery {
                query: "big_id".into(),
                mode: TreeSearchMode::Plain,
                target: TreeSearchTarget::Keys,
                case_sensitive: false,
                max_matches: None,
            },
            &CancelToken::new(),
        )
        .unwrap();
    let insp = tree.inspect_node(big_found.matches[0].node_id).unwrap();
    assert_eq!(insp.raw_value, "9007199254740999");
    assert!(insp.node.precision_warning);
}

#[test]
fn projects_json_array_of_objects_to_filterable_sortable_table() {
    let json = r#"[
  { "id": 1, "name": "Laptop", "price": 1200.0, "tags": ["pro", "14in"] },
  { "id": 2, "name": "Mouse", "price": 40.0, "notes": null },
  { "id": 3, "name": "Monitor", "price": 350.0, "notes": "" }
]"#;

    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::Buffer {
                name: "products.json".into(),
                content: json.into(),
                path: None,
            },
            Some("json".into()),
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

    assert_eq!(snap.default_view, "tree");
    assert_eq!(snap.available_views, vec!["tree", "table", "raw"]);
    let tm = snap.table_meta.as_ref().expect("should project table");
    assert_eq!(tm.total_rows, 3);
    assert_eq!(tm.total_cols, 5); // id, name, price, tags, notes

    // Filter price > 100 and sort DESC
    let filt = mgr
        .update_filters(
            &snap.session_id,
            FilterSpec {
                combinator: LogicalCombinator::And,
                filters: vec![FilterCondition {
                    column: 2,
                    op: FilterOp::Gt,
                    value: Some("100".into()),
                    case_sensitive: false,
                }],
            },
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(filt.table_meta.as_ref().unwrap().filtered_rows, 2);

    mgr.update_sort(
        &snap.session_id,
        vec![SortKey {
            column: 2,
            direction: SortDirection::Desc,
            nulls: NullOrder::Last,
        }],
        &CancelToken::new(),
    )
    .unwrap();

    let state = mgr.get_clone(&snap.session_id).unwrap();
    assert_eq!(state.all_view_rows(), vec![0, 2]);
    let row0 = state.require_table().unwrap().read_row(0).unwrap();
    assert_eq!(row0[3].kind, CellKind::Json); // nested array preserved as Json cell
    let row1 = state.require_table().unwrap().read_row(1).unwrap();
    assert_eq!(row1[3].kind, CellKind::Missing); // absent key is Missing
    assert_eq!(row1[4].kind, CellKind::Null); // explicit null is Null
    let row2 = state.require_table().unwrap().read_row(2).unwrap();
    assert_eq!(row2[4].kind, CellKind::Empty); // "" is Empty
}

#[test]
fn isolates_malformed_jsonl_records_and_inspects_individual_records_as_tree() {
    let jsonl = concat!(
        "{\"id\": 1, \"level\": \"INFO\", \"meta\": {\"region\": \"us-east\"}}\n",
        "{broken json line here\n",
        "{\"id\": 3, \"level\": \"ERROR\", \"retries\": 0, \"ok\": false}\n"
    );

    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::Buffer {
                name: "events.jsonl".into(),
                content: jsonl.into(),
                path: None,
            },
            Some("jsonl".into()),
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

    assert_eq!(snap.format, "jsonl");
    assert_eq!(snap.default_view, "table");
    assert_eq!(
        snap.available_views,
        vec!["table", "tree", "events", "analytics", "raw"]
    );
    let tm = snap.table_meta.as_ref().unwrap();
    assert_eq!(tm.total_rows, 3);
    assert_eq!(tm.ragged_rows, 1); // 1 malformed record

    // Valid record 0 and record 2 are fully readable; malformed record 1 is isolated in `_error`
    let state = mgr.get_clone(&snap.session_id).unwrap();
    let table = state.require_table().unwrap();
    let r1 = table.read_row(1).unwrap();
    assert!(r1.iter().any(|c| c.kind == CellKind::Invalid));
    let r2 = table.read_row(2).unwrap();
    assert_eq!(r2[0].int_val, Some(3));

    // Switch JSONL Tree view to inspect record 1 (malformed) -> Invalid tree node with diagnostic
    let bad_snap = mgr
        .select_jsonl_record(&snap.session_id, 1, &CancelToken::new())
        .unwrap();
    assert_eq!(
        bad_snap.tree_meta.as_ref().unwrap().root_kind,
        JsonNodeKind::Invalid
    );

    // Switch JSONL Tree view to inspect record 0 -> full nested Object tree!
    let rec0_snap = mgr
        .select_jsonl_record(&snap.session_id, 0, &CancelToken::new())
        .unwrap();
    assert_eq!(
        rec0_snap.tree_meta.as_ref().unwrap().root_kind,
        JsonNodeKind::Object
    );
    assert_eq!(rec0_snap.tree_meta.as_ref().unwrap().root_child_count, 3);
}
