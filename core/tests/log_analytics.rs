use std::fs::OpenOptions;
use std::io::Write;

use specio_core::adapters::logs::EventStream;
use specio_core::models::events::{
    EventFacet, EventFilterSpec, EventHour, EventNumericRange, EventTime, EventTimeRange, TimeBasis,
};
use specio_core::operations::analytics::AnalyticsOptions;
use specio_core::sessions::cancel::CancelToken;
use specio_core::sources::{DataSource, SourceSpec};

const LOG: &str = concat!(
    "{\"ts\":\"2026-12-16T19:00:00Z\",\"level\":\"info\",\"msg\":\"request\",\"status\":200,\"duration_ms\":10}\n",
    "{\"ts\":\"2026-12-16T15:00:00-04:00\",\"level\":\"error\",\"msg\":\"timeout 500\",\"status\":503,\"duration_ms\":55}\n",
    "time=2026-12-16T19:00:12Z level=error msg=\"timeout 600\" status=503 duration_ms=105\n",
    "19:00:15 WARN clock only\n",
    "ERROR time is unavailable\n",
);

fn options() -> AnalyticsOptions {
    AnalyticsOptions {
        buckets: Some(20),
        interval: Some(10),
        field: Some("status".into()),
        metric: Some("duration_ms".into()),
        patterns: Some(true),
    }
}

#[test]
fn aggregates_structured_logs_and_drills_into_the_original_events() {
    let cancel = CancelToken::new();
    let stream = EventStream::open(
        DataSource::from_spec(SourceSpec::Buffer {
            name: "analytics.log".into(),
            content: LOG.into(),
            path: None,
        })
        .unwrap(),
        &cancel,
        |_, _, _| {},
    )
    .unwrap();
    let chart = stream
        .analytics(options(), &EventFilterSpec::default(), None, &cancel)
        .unwrap();
    assert_eq!(chart.events, 5);
    assert_eq!(chart.timed, 3);
    assert_eq!(chart.basis, Some(TimeBasis::Utc));
    assert_eq!(chart.counts.error, 3);
    assert_eq!(
        chart.timeline.iter().map(|b| b.count).collect::<Vec<_>>(),
        [2, 1]
    );
    assert_eq!(chart.timeline[0].preview_rows, [0, 1]);
    assert_eq!(chart.timeline[1].preview_rows, [2]);
    assert_eq!(chart.categories[0].value, "503");
    assert_eq!(chart.categories[0].count, 2);
    assert_eq!(chart.errors[0].value, "timeout #");
    assert_eq!(chart.errors[0].count, 2);
    let metric = chart.metric.unwrap();
    assert_eq!(
        (metric.min, metric.max, metric.p50, metric.p95),
        (10.0, 105.0, 55.0, 105.0)
    );
    assert_eq!(chart.histogram.iter().map(|b| b.count).sum::<usize>(), 3);
    assert_eq!(chart.heatmap[2][19], 3); // Dec 16, 2026 was a Wednesday.

    let select = EventFilterSpec {
        time_range: Some(EventTimeRange {
            basis: TimeBasis::Utc,
            start: chart.timeline[0].start,
            end: chart.timeline[0].end,
        }),
        facets: vec![EventFacet {
            field: None,
            value: "timeout #".into(),
            pattern: true,
        }],
        numeric: vec![EventNumericRange {
            field: "duration_ms".into(),
            min: 50.0,
            max: 60.0,
            inclusive: false,
        }],
        ..EventFilterSpec::default()
    };
    let rows = stream.apply_filter(&select, &cancel).unwrap().unwrap();
    assert_eq!(rows, [1]);
    assert_eq!(
        stream
            .analytics(options(), &select, Some(&rows), &cancel)
            .unwrap()
            .events,
        1
    );

    let hour = EventFilterSpec {
        hour: Some(EventHour {
            basis: TimeBasis::Clock,
            weekday: None,
            hour: 19,
        }),
        ..EventFilterSpec::default()
    };
    assert_eq!(stream.apply_filter(&hour, &cancel).unwrap().unwrap(), [3]);
    assert!(EventTime::parse("2026-02-30T08:00:00Z").is_none());
    assert_eq!(
        EventTime::parse("2026-12-16T19:00:00.123Z"),
        EventTime::parse("2026-12-16T15:00:00,123-0400")
    );
}

#[test]
fn same_aggregation_accepts_appends_and_discards_rotated_data() {
    let mut file = tempfile::NamedTempFile::new().unwrap();
    file.write_all(LOG.as_bytes()).unwrap();
    file.flush().unwrap();
    let cancel = CancelToken::new();
    let mut stream = EventStream::open(
        DataSource::from_spec(SourceSpec::File {
            path: file.path().to_str().unwrap().into(),
        })
        .unwrap(),
        &cancel,
        |_, _, _| {},
    )
    .unwrap();
    let filter = EventFilterSpec::default();
    assert_eq!(
        stream
            .analytics(options(), &filter, None, &cancel)
            .unwrap()
            .events,
        5
    );
    writeln!(
        file,
        r#"{{"ts":"2026-12-16T20:00:00Z","level":"error","msg":"timeout 900","duration_ms":500}}"#
    )
    .unwrap();
    file.flush().unwrap();
    assert_eq!(stream.poll_append(&cancel).unwrap().new_events, 1);
    let chart = stream.analytics(options(), &filter, None, &cancel).unwrap();
    assert_eq!(chart.events, 6);
    assert_eq!(chart.errors[0].count, 3);
    assert!(chart.timeline.len() <= 20);
    assert_eq!(
        chart
            .timeline
            .iter()
            .map(|bucket| bucket.count)
            .sum::<usize>(),
        4
    );
    let canceled = CancelToken::new();
    canceled.cancel();
    assert!(stream
        .analytics(options(), &filter, None, &canceled)
        .is_err());

    let mut truncated = OpenOptions::new()
        .write(true)
        .truncate(true)
        .open(file.path())
        .unwrap();
    writeln!(truncated, "00:02:00 INFO replaced").unwrap();
    truncated.flush().unwrap();
    assert!(stream.poll_append(&cancel).unwrap().rotated_or_truncated);
    let chart = stream.analytics(options(), &filter, None, &cancel).unwrap();
    assert_eq!(chart.events, 1);
    assert_eq!(chart.timed, 1);
    assert_eq!(chart.basis, Some(TimeBasis::Clock));
    assert!(chart.errors.is_empty());
}
