use std::fs::{self, OpenOptions};
use std::io::Write;
use std::time::{SystemTime, UNIX_EPOCH};

use specio_core::adapters::delimited::DelimitedOptions;
use specio_core::models::events::{EventFilterSpec, EventSearchMode, LogSeverity};
use specio_core::sessions::cancel::CancelToken;
use specio_core::sessions::SessionManager;
use specio_core::sources::SourceSpec;

fn temp_log_path(tag: &str) -> std::path::PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("specio_phase4_{tag}_{nanos}"));
    fs::create_dir_all(&dir).unwrap();
    dir.join("service.log")
}

#[test]
fn opens_multiformat_log_with_stack_traces_sanitization_filters_and_search() {
    let content = concat!(
        "2026-12-05T14:20:01Z INFO Server booted on :8080\n",
        "2026-12-05T14:20:02Z WARN High memory usage (84%)\n",
        "2026-12-05T14:20:03Z ERROR \x1b[31mDatabase pool exhausted\x1b[0m\n",
        "  at db::pool::acquire (pool.rs:112)\n",
        "  at api::orders::create (orders.rs:48)\n",
        "Caused by: connection timeout after 5000ms\n",
        "{\"ts\":\"2026-12-05T14:20:04Z\",\"level\":\"fatal\",\"msg\":\"Worker crash — café\",\"worker\":7}\n",
        "time=2026-12-05T14:20:05Z level=debug msg=\"Heartbeat ok\" latency_ms=12\n",
        "plain unstructured diagnostic line without severity\n"
    );

    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::Buffer {
                name: "app.log".into(),
                content: content.into(),
                path: None,
            },
            Some("log".into()),
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

    assert_eq!(snap.format, "log");
    assert_eq!(snap.default_view, "events");
    assert_eq!(snap.available_views, vec!["events", "analytics", "raw"]);

    let meta = snap.events_meta.as_ref().unwrap();
    assert_eq!(meta.total_events, 6);
    assert_eq!(meta.filtered_events, 6);
    assert_eq!(meta.counts.info, 1);
    assert_eq!(meta.counts.warn, 1);
    assert_eq!(meta.counts.error, 1);
    assert_eq!(meta.counts.fatal, 1);
    assert_eq!(meta.counts.debug, 1);
    assert_eq!(meta.counts.unknown, 1);

    let state = mgr.get_clone(&snap.session_id).unwrap();
    let ev_arc = state.require_events().unwrap();
    let stream = ev_arc.read().unwrap();

    // ANSI sequences must be stripped in viewport and inspector
    let rows = stream.viewport(None, 0, 10, 200).unwrap();
    assert_eq!(rows.len(), 6);
    assert_eq!(rows[2].severity, LogSeverity::Error);
    assert_eq!(rows[2].line_count, 4);
    assert!(!rows[2].message_preview.contains('\x1b'));
    assert!(rows[2].message_preview.contains("Database pool exhausted"));

    // Inspect multiline event
    let insp = stream.inspect_event(2, 2).unwrap();
    assert_eq!(insp.start_line, 3);
    assert_eq!(insp.line_count, 4);
    assert!(insp
        .message_display
        .contains("Caused by: connection timeout"));
    assert!(!insp.message_display.contains('\x1b'));

    // Inspect JSON event with structured fields and multibyte UTF-8
    let insp_json = stream.inspect_event(3, 3).unwrap();
    assert_eq!(insp_json.severity, LogSeverity::Fatal);
    assert_eq!(
        insp_json.fields.get("worker").map(String::as_str),
        Some("7")
    );
    assert!(insp_json.message_display.contains("café"));

    // Severity jump forward & backward
    let next_err = stream.find_severity(None, 0, true, &[LogSeverity::Error, LogSeverity::Fatal]);
    assert_eq!(next_err, Some(2));
    let next_err2 = stream.find_severity(None, 2, true, &[LogSeverity::Error, LogSeverity::Fatal]);
    assert_eq!(next_err2, Some(3));
    let prev_err = stream.find_severity(None, 2, false, &[LogSeverity::Error, LogSeverity::Fatal]);
    assert_eq!(prev_err, Some(3)); // wraps cleanly

    // Search regex across multiline stack trace
    let search_out = stream
        .search(
            None,
            r"timeout after \d+ms",
            EventSearchMode::Regex,
            false,
            Some(100),
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(search_out.total_matches, 1);
    assert_eq!(search_out.matches[0].view_index, 2);
    drop(stream);

    // Filter by severity (ERROR + FATAL)
    let filtered = mgr
        .update_event_filter(
            &snap.session_id,
            EventFilterSpec {
                severities: vec![LogSeverity::Error, LogSeverity::Fatal],
                query: None,
                mode: EventSearchMode::Plain,
                case_sensitive: false,
                ..EventFilterSpec::default()
            },
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(filtered.events_meta.as_ref().unwrap().filtered_events, 2);

    // Invalid regex filter must fail gracefully
    let bad = mgr.update_event_filter(
        &snap.session_id,
        EventFilterSpec {
            severities: vec![],
            query: Some("[unclosed".into()),
            mode: EventSearchMode::Regex,
            case_sensitive: false,
            ..EventFilterSpec::default()
        },
        &CancelToken::new(),
    );
    assert!(bad.is_err());

    // Live follow on in-memory buffer returns CapabilityUnsupported cleanly
    let follow_err = mgr.start_events_follow(&snap.session_id, &CancelToken::new());
    assert!(follow_err.is_err());
}

#[test]
fn live_follow_handles_appends_partial_lines_continuations_truncation_and_rotation() {
    let path = temp_log_path("follow");
    let dir = path.parent().unwrap().to_path_buf();

    fs::write(
        &path,
        "2026-12-05T14:20:01Z INFO boot complete\n2026-12-05T14:20:02Z WARN warmup slow\n",
    )
    .unwrap();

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
    assert_eq!(snap.events_meta.as_ref().unwrap().total_events, 2);

    // Apply severity filter (WARN + ERROR) before following so we verify incremental O(delta) filtering!
    let f_snap = mgr
        .update_event_filter(
            &snap.session_id,
            EventFilterSpec {
                severities: vec![LogSeverity::Warn, LogSeverity::Error],
                query: None,
                mode: EventSearchMode::Plain,
                case_sensitive: false,
                ..EventFilterSpec::default()
            },
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(f_snap.events_meta.as_ref().unwrap().filtered_events, 1);

    let (_follow_snap, tok) = mgr
        .start_events_follow(&snap.session_id, &CancelToken::new())
        .unwrap();

    // 1. Write a partial line WITHOUT trailing newline -> must be deferred, not ingested half-written
    {
        let mut f = OpenOptions::new().append(true).open(&path).unwrap();
        write!(f, "2026-12-05T14:20:03Z ERROR Partial").unwrap();
        f.flush().unwrap();
    }
    let tick_partial = mgr.poll_events_tick(&snap.session_id, &tok).unwrap();
    assert!(
        tick_partial.is_none(),
        "partial line without newline must be deferred"
    );

    // 2. Finish the line + append an INFO line -> total becomes 4, filtered becomes 2 (only ERROR added to filtered!)
    {
        let mut f = OpenOptions::new().append(true).open(&path).unwrap();
        writeln!(f, " failure recovered").unwrap();
        writeln!(f, "2026-12-05T14:20:04Z INFO healthcheck ok").unwrap();
        f.flush().unwrap();
    }
    let tick1 = mgr
        .poll_events_tick(&snap.session_id, &tok)
        .unwrap()
        .expect("should observe 2 new events");
    assert_eq!(tick1.new_events, 2);
    assert_eq!(tick1.total_events, 4);
    assert_eq!(tick1.filtered_events, 2);
    assert!(!tick1.rotated_or_truncated);
    assert_eq!(tick1.counts.error, 1);

    // 3. Append a continuation line onto the previous event -> updated_last_event = true
    {
        let mut f = OpenOptions::new().append(true).open(&path).unwrap();
        writeln!(f, "  detail: latency=4ms").unwrap();
        f.flush().unwrap();
    }
    let tick_cont = mgr
        .poll_events_tick(&snap.session_id, &tok)
        .unwrap()
        .expect("continuation line should trigger refresh");
    assert_eq!(tick_cont.new_events, 0);
    assert!(tick_cont.updated_last_event);
    assert_eq!(tick_cont.total_events, 4);

    // 4. Truncate file and write 1 new ERROR line -> detected as truncation, reloaded cleanly
    {
        let mut f = OpenOptions::new()
            .write(true)
            .truncate(true)
            .open(&path)
            .unwrap();
        writeln!(f, "2026-12-05T14:25:00Z ERROR after truncation").unwrap();
        f.flush().unwrap();
    }
    let tick_trunc = mgr
        .poll_events_tick(&snap.session_id, &tok)
        .unwrap()
        .expect("truncation must trigger reload");
    assert!(tick_trunc.rotated_or_truncated);
    assert_eq!(tick_trunc.total_events, 1);
    assert_eq!(tick_trunc.filtered_events, 1);
    assert!(tick_trunc
        .notice
        .as_deref()
        .unwrap_or("")
        .contains("truncated"));

    // 5. Rotate file (rename old -> .1, create brand new file with new inode and LARGER size)
    let rotated_old = dir.join("service.log.1");
    fs::rename(&path, &rotated_old).unwrap();
    fs::write(
        &path,
        concat!(
            "2026-12-05T14:30:00Z INFO new rotated generation line 1\n",
            "2026-12-05T14:30:01Z WARN rotated warning line 2\n",
            "2026-12-05T14:30:02Z ERROR rotated error line 3\n"
        ),
    )
    .unwrap();
    let tick_rot = mgr
        .poll_events_tick(&snap.session_id, &tok)
        .unwrap()
        .expect("inode rotation must trigger reload");
    assert!(tick_rot.rotated_or_truncated);
    assert_eq!(tick_rot.total_events, 3);
    assert_eq!(tick_rot.filtered_events, 2); // WARN + ERROR
    assert!(tick_rot.notice.as_deref().unwrap_or("").contains("rotated"));

    // Pause stops ticks
    let paused = mgr.pause_events_follow(&snap.session_id).unwrap();
    assert!(paused.events_meta.as_ref().unwrap().paused);
    assert!(tok.is_cancelled());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn jsonl_session_lazily_opens_event_stream_with_structured_fields() {
    let jsonl = concat!(
        "{\"timestamp\":\"2026-12-05T10:00:00Z\",\"level\":\"info\",\"message\":\"User login\",\"user\":\"alice\"}\n",
        "{\"timestamp\":\"2026-12-05T10:00:05Z\",\"level\":\"error\",\"message\":\"Token expired\",\"code\":401}\n"
    );

    let mgr = SessionManager::new();
    let snap = mgr
        .open_session(
            SourceSpec::Buffer {
                name: "audit.jsonl".into(),
                content: jsonl.into(),
                path: None,
            },
            Some("jsonl".into()),
            DelimitedOptions::default(),
            &CancelToken::new(),
            |_, _, _| {},
        )
        .unwrap();

    // Events stream is lazily initialized for JSONL
    assert!(snap.events_meta.is_none());
    assert!(snap.available_views.contains(&"events".to_string()));

    let state = mgr
        .ensure_events(&snap.session_id, &CancelToken::new())
        .unwrap();
    let ev_arc = state.require_events().unwrap();
    let stream = ev_arc.read().unwrap();
    assert_eq!(stream.event_count(), 2);
    assert_eq!(stream.counts.info, 1);
    assert_eq!(stream.counts.error, 1);

    let insp = stream.inspect_event(1, 1).unwrap();
    assert_eq!(insp.severity, LogSeverity::Error);
    assert_eq!(insp.fields.get("code").map(String::as_str), Some("401"));
}
