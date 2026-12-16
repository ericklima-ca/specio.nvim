use std::collections::{BTreeMap, BinaryHeap, HashMap};
use std::sync::OnceLock;

use chrono::{DateTime, Datelike, Timelike};
use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::adapters::logs::EventStream;
use crate::errors::{Result, SpecioError};
use crate::models::events::{
    EventFacet, EventFilterSpec, EventIndexEntry, EventNumericRange, EventTime, ParsedLogLine,
    SeverityCounts, TimeBasis,
};
use crate::models::sanitize_single_line;
use crate::sessions::cancel::CancelToken;

const CATEGORY_LIMIT: usize = 128;
const FIELD_LIMIT: usize = 64;
const SAMPLE_LIMIT: usize = 4096;
const BUCKET_SAMPLE_LIMIT: usize = 96;
const HISTOGRAM_BINS: usize = 12;
const VALUE_LIMIT: usize = 256;
const RANK_LIMIT: usize = 8;
const PREVIEW_LIMIT: usize = 3;

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct AnalyticsOptions {
    pub buckets: Option<usize>,
    pub interval: Option<u64>,
    pub field: Option<String>,
    pub metric: Option<String>,
    pub patterns: Option<bool>,
}

impl AnalyticsOptions {
    pub fn normalize(mut self) -> Self {
        self.buckets = Some(self.buckets.unwrap_or(36).clamp(8, 120));
        self.interval = self.interval.filter(|&n| n > 0).map(|n| n.min(86400));
        self
    }
}

#[derive(Debug, Serialize)]
pub struct AnalyticsResult {
    pub events: usize,
    pub counts: SeverityCounts,
    pub basis: Option<TimeBasis>,
    pub timed: usize,
    pub from: Option<i64>,
    pub to: Option<i64>,
    pub interval: i64,
    pub timeline: Vec<TimeBucket>,
    pub heatmap: Vec<Vec<usize>>,
    pub errors: Vec<Rank>,
    pub categories: Vec<Rank>,
    pub fields: Vec<Field>,
    pub metric: Option<MetricSummary>,
    pub histogram: Vec<HistogramBin>,
}

#[derive(Debug, Serialize)]
pub struct TimeBucket {
    pub start: i64,
    pub end: i64,
    pub count: usize,
    pub counts: SeverityCounts,
    pub preview_rows: Vec<usize>,
    pub metric: Option<MetricSummary>,
}

#[derive(Debug, Serialize)]
pub struct HistogramBin {
    pub min: f64,
    pub max: f64,
    pub count: usize,
    pub inclusive: bool,
}

#[derive(Debug, Serialize)]
pub struct Rank {
    pub value: String,
    pub label: String,
    pub count: usize,
    pub approximate: bool,
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct Field {
    pub name: String,
    pub count: usize,
    pub numeric: usize,
}

#[derive(Debug, Serialize)]
pub struct MetricSummary {
    pub count: usize,
    pub min: f64,
    pub max: f64,
    pub mean: f64,
    pub p50: f64,
    pub p95: f64,
    pub p99: f64,
    pub samples: usize,
}

// A repeatable, uniformly distributed priority lets samples merge when time buckets widen.
#[derive(Debug)]
struct Sample {
    priority: u64,
    value: f64,
}

impl PartialEq for Sample {
    fn eq(&self, other: &Self) -> bool {
        self.priority == other.priority
    }
}
impl Eq for Sample {}
impl PartialOrd for Sample {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for Sample {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.priority.cmp(&other.priority)
    }
}

fn priority(index: u64) -> u64 {
    let mut bits = index.wrapping_add(0x9e3779b97f4a7c15);
    bits = (bits ^ (bits >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    bits = (bits ^ (bits >> 27)).wrapping_mul(0x94d049bb133111eb);
    bits ^ (bits >> 31)
}

#[derive(Debug, Default)]
struct Metric {
    count: usize,
    min: f64,
    max: f64,
    mean: f64,
    sample: BinaryHeap<Sample>,
}

impl Metric {
    fn keep(&mut self, item: Sample, limit: usize) {
        if self.sample.len() < limit {
            self.sample.push(item);
        } else if self
            .sample
            .peek()
            .is_some_and(|last| last.priority > item.priority)
        {
            self.sample.pop();
            self.sample.push(item);
        }
    }

    fn record(&mut self, value: f64, index: u64, limit: usize) {
        self.merge_stats(1, value, value, value);
        self.keep(
            Sample {
                priority: priority(index),
                value,
            },
            limit,
        );
    }

    fn merge_stats(&mut self, count: usize, min: f64, max: f64, mean: f64) {
        if count == 0 {
            return;
        }
        if self.count == 0 {
            self.min = min;
            self.max = max;
            self.mean = mean;
        } else {
            self.min = self.min.min(min);
            self.max = self.max.max(max);
            let portion = count as f64 / (self.count + count) as f64;
            self.mean = self.mean * (1.0 - portion) + mean * portion;
        }
        self.count += count;
    }

    fn merge(&mut self, source: Self, limit: usize) {
        self.merge_stats(source.count, source.min, source.max, source.mean);
        for item in source.sample {
            self.keep(item, limit);
        }
    }

    fn summary(&self) -> Option<MetricSummary> {
        if self.count == 0 {
            return None;
        }
        let mut values: Vec<_> = self.sample.iter().map(|item| item.value).collect();
        values.sort_unstable_by(f64::total_cmp);
        let percentile =
            |fraction: f64| values[(fraction * values.len() as f64).ceil() as usize - 1];
        Some(MetricSummary {
            count: self.count,
            min: self.min,
            max: self.max,
            mean: self.mean,
            p50: percentile(0.50),
            p95: percentile(0.95),
            p99: percentile(0.99),
            samples: values.len(),
        })
    }

    fn histogram(&self, bin_count: usize) -> Vec<HistogramBin> {
        if self.count == 0 {
            return Vec::new();
        }
        let mut bins = Vec::new();
        // Weighted endpoints avoid overflow for a range near the full finite f64 range.
        let edge = |i: usize| {
            let fraction = i as f64 / bin_count as f64;
            self.min * (1.0 - fraction) + self.max * fraction
        };
        for i in 0..bin_count {
            let (min, max) = (edge(i), edge(i + 1));
            if min < max {
                bins.push(HistogramBin {
                    min,
                    max,
                    count: 0,
                    inclusive: false,
                });
            }
        }
        if let Some(last) = bins.last_mut() {
            last.inclusive = true;
        } else {
            bins.push(HistogramBin {
                min: self.min,
                max: self.max,
                count: 0,
                inclusive: true,
            });
        }
        for item in &self.sample {
            let at = bins.partition_point(|bin| bin.max <= item.value && !bin.inclusive);
            bins[at].count += 1;
        }
        bins
    }
}

#[derive(Debug, Default)]
struct Ranking(HashMap<String, (usize, usize)>);

impl Ranking {
    fn record(&mut self, value: String) {
        if value.is_empty() || value.len() > VALUE_LIMIT {
            return;
        }
        if let Some((count, _)) = self.0.get_mut(&value) {
            *count += 1;
            return;
        }
        let missing = if self.0.len() >= CATEGORY_LIMIT {
            let (smallest, (count, _)) = self
                .0
                .iter()
                .min_by(|a, b| (a.1 .0, a.0).cmp(&(b.1 .0, b.0)))
                .expect("full ranking");
            let (smallest, count) = (smallest.clone(), *count);
            self.0.remove(&smallest);
            count
        } else {
            0
        };
        self.0.insert(value, (missing + 1, missing));
    }

    fn top(&self) -> Vec<Rank> {
        let mut ranks: Vec<_> = self
            .0
            .iter()
            .map(|(value, &(count, missing))| Rank {
                value: value.clone(),
                label: sanitize_single_line(value, VALUE_LIMIT).0,
                count,
                approximate: missing > 0,
            })
            .collect();
        ranks.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.value.cmp(&b.value)));
        ranks.truncate(RANK_LIMIT);
        ranks
    }
}

#[derive(Debug, Default)]
struct Bucket {
    count: usize,
    counts: SeverityCounts,
    metric: Metric,
    preview_rows: Vec<usize>,
}

impl Bucket {
    fn merge(&mut self, source: Self) {
        self.count += source.count;
        self.counts.trace += source.counts.trace;
        self.counts.debug += source.counts.debug;
        self.counts.info += source.counts.info;
        self.counts.warn += source.counts.warn;
        self.counts.error += source.counts.error;
        self.counts.fatal += source.counts.fatal;
        self.counts.unknown += source.counts.unknown;
        self.metric.merge(source.metric, BUCKET_SAMPLE_LIMIT);
        self.preview_rows.extend(source.preview_rows);
        self.preview_rows.sort_unstable();
        self.preview_rows.truncate(PREVIEW_LIMIT);
    }
}

#[derive(Debug)]
struct Timeline {
    min: i64,
    max: i64,
    timed: usize,
    interval: i64,
    buckets: BTreeMap<i64, Bucket>,
    heatmap: Vec<Vec<usize>>,
}

impl Timeline {
    fn new(interval: i64, days: usize) -> Self {
        Self {
            min: i64::MAX,
            max: i64::MIN,
            timed: 0,
            interval,
            buckets: BTreeMap::new(),
            heatmap: vec![vec![0; 24]; days],
        }
    }

    fn record(
        &mut self,
        time: EventTime,
        entry: EventIndexEntry,
        view_row: usize,
        value: Option<f64>,
        limit: usize,
    ) {
        self.timed += 1;
        self.min = self.min.min(time.second);
        self.max = self.max.max(time.second);
        let before = self.interval;
        while self.max.div_euclid(self.interval) - self.min.div_euclid(self.interval)
            >= limit as i64
        {
            self.interval *= 2;
        }
        if before != self.interval {
            for (start, bucket) in std::mem::take(&mut self.buckets) {
                self.buckets
                    .entry(start.div_euclid(self.interval) * self.interval)
                    .or_default()
                    .merge(bucket);
            }
        }
        if let Some((weekday, hour)) = hour_of(time) {
            self.heatmap[weekday.unwrap_or(0) as usize][hour as usize] += 1;
        }
        let start = time.second.div_euclid(self.interval) * self.interval;
        let bucket = self.buckets.entry(start).or_default();
        bucket.count += 1;
        bucket.counts.inc(entry.severity);
        if bucket.preview_rows.len() < PREVIEW_LIMIT {
            bucket.preview_rows.push(view_row);
        }
        if let Some(value) = value {
            bucket
                .metric
                .record(value, entry.event_index, BUCKET_SAMPLE_LIMIT);
        }
    }

    fn output(&self, basis: Option<TimeBasis>) -> Vec<TimeBucket> {
        if self.timed == 0 {
            return Vec::new();
        }
        (self.min.div_euclid(self.interval)..=self.max.div_euclid(self.interval))
            .map(|unit| {
                let start = unit * self.interval;
                let bucket = self.buckets.get(&start);
                TimeBucket {
                    start,
                    end: if basis == Some(TimeBasis::Clock) {
                        (start + self.interval).min(86400)
                    } else {
                        start + self.interval
                    },
                    count: bucket.map_or(0, |b| b.count),
                    counts: bucket.map_or_else(SeverityCounts::default, |b| b.counts.clone()),
                    preview_rows: bucket.map_or_else(Vec::new, |b| b.preview_rows.clone()),
                    metric: bucket.and_then(|b| b.metric.summary()),
                }
            })
            .collect()
    }
}

pub(crate) fn hour_of(time: EventTime) -> Option<(Option<u8>, u8)> {
    match time.basis {
        TimeBasis::Clock => Some((None, (time.second / 3600) as u8)),
        TimeBasis::Utc => {
            let value = DateTime::from_timestamp(time.second, 0)?;
            Some((
                Some(value.weekday().num_days_from_monday() as u8),
                value.hour() as u8,
            ))
        }
    }
}

pub(crate) fn numeric_value(value: &str) -> Option<f64> {
    value.trim().parse::<f64>().ok().filter(|n| n.is_finite())
}

fn error_key(message: &str, pattern: bool) -> String {
    if !pattern {
        return capped_value(message).to_owned();
    }
    static VARIABLE: OnceLock<Regex> = OnceLock::new();
    let pattern = VARIABLE
        .get_or_init(|| {
            Regex::new(r"(?i)[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|0x[0-9a-f]+|[0-9]+")
                .expect("valid log pattern")
        })
        .replace_all(capped_value(message), "#");
    pattern.into_owned()
}

fn capped_value(value: &str) -> &str {
    let mut end = value.len().min(VALUE_LIMIT);
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    &value[..end]
}

pub(crate) fn matches_facet(
    spec: &EventFacet,
    entry: EventIndexEntry,
    parsed: &ParsedLogLine,
) -> bool {
    if let Some(field) = &spec.field {
        parsed
            .fields
            .get(field)
            .is_some_and(|value| capped_value(value) == spec.value)
    } else {
        entry.severity.is_error_like() && error_key(&parsed.message, spec.pattern) == spec.value
    }
}

pub(crate) fn matches_numeric(spec: &EventNumericRange, parsed: &ParsedLogLine) -> bool {
    parsed
        .fields
        .get(&spec.field)
        .and_then(|v| numeric_value(v))
        .is_some_and(|n| n >= spec.min && (n < spec.max || (spec.inclusive && n <= spec.max)))
}

#[derive(Debug)]
pub struct AnalyticsCache {
    options: AnalyticsOptions,
    filter: EventFilterSpec,
    cursor: usize,
    last_index: Option<usize>,
    events: usize,
    counts: SeverityCounts,
    utc: Timeline,
    clock: Timeline,
    fields: BTreeMap<String, Field>,
    errors: Ranking,
    categories: Ranking,
    metric: Metric,
}

impl AnalyticsCache {
    pub fn new(options: AnalyticsOptions, filter: EventFilterSpec) -> Self {
        let interval = options.interval.unwrap_or(1) as i64;
        Self {
            options,
            filter,
            cursor: 0,
            last_index: None,
            events: 0,
            counts: SeverityCounts::default(),
            utc: Timeline::new(interval, 7),
            clock: Timeline::new(interval, 1),
            fields: BTreeMap::new(),
            errors: Ranking::default(),
            categories: Ranking::default(),
            metric: Metric::default(),
        }
    }

    pub fn matches(
        &self,
        options: &AnalyticsOptions,
        filter: &EventFilterSpec,
        indices: Option<&[usize]>,
        entries: usize,
    ) -> bool {
        &self.options == options
            && &self.filter == filter
            && self.cursor <= indices.map_or(entries, |v| v.len())
            && self
                .last_index
                .is_none_or(|last| last == indices.map_or(self.cursor - 1, |v| v[self.cursor - 1]))
    }

    pub fn update(
        &mut self,
        stream: &EventStream,
        indices: Option<&[usize]>,
        cancel: &CancelToken,
    ) -> Result<()> {
        if cancel.is_cancelled() {
            return Err(SpecioError::Cancelled);
        }
        let end = indices.map_or(stream.entries.len(), |v| v.len());
        if self.cursor >= end {
            return Ok(());
        }
        let structured = matches!(
            stream.detected_format.as_str(),
            "json" | "logfmt" | "syslog"
        ) || stream.has_structured_fields();
        let mut reader = None;
        let mut bytes = Vec::new();
        while self.cursor < end {
            if self.cursor.is_multiple_of(256) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            let index = indices.map_or(self.cursor, |v| v[self.cursor]);
            let Some(&entry) = stream.entries.get(index) else {
                break;
            };
            let mut value = None;
            if structured || entry.severity.is_error_like() {
                if reader.is_none() {
                    reader = Some(stream.source.open_reader()?);
                }
                let parsed = stream.analytics_line(
                    reader.as_mut().expect("reader initialized"),
                    entry,
                    &mut bytes,
                )?;
                if entry.severity.is_error_like() {
                    self.errors.record(error_key(
                        &parsed.message,
                        self.options.patterns.unwrap_or(false),
                    ));
                }
                for (key, raw) in &parsed.fields {
                    if key.len() <= VALUE_LIMIT
                        && (self.fields.len() < FIELD_LIMIT || self.fields.contains_key(key))
                    {
                        let stats = self.fields.entry(key.clone()).or_insert_with(|| Field {
                            name: key.clone(),
                            ..Field::default()
                        });
                        stats.count += 1;
                        stats.numeric += usize::from(numeric_value(raw).is_some());
                    }
                }
                if let Some(raw) = self
                    .options
                    .field
                    .as_ref()
                    .and_then(|field| parsed.fields.get(field))
                {
                    self.categories.record(capped_value(raw).to_owned());
                }
                value = self
                    .options
                    .metric
                    .as_ref()
                    .and_then(|field| parsed.fields.get(field))
                    .and_then(|raw| numeric_value(raw));
                if let Some(metric) = value {
                    self.metric.record(metric, entry.event_index, SAMPLE_LIMIT);
                }
            }
            self.events += 1;
            self.counts.inc(entry.severity);
            if let Some(time) = entry.time {
                let timeline = match time.basis {
                    TimeBasis::Utc => &mut self.utc,
                    TimeBasis::Clock => &mut self.clock,
                };
                timeline.record(
                    time,
                    entry,
                    self.cursor,
                    value,
                    self.options.buckets.unwrap_or(36),
                );
            }
            self.cursor += 1;
            self.last_index = Some(index);
        }
        Ok(())
    }

    pub fn result(&self) -> AnalyticsResult {
        let (timeline, basis) = if self.utc.timed > 0 {
            (&self.utc, Some(TimeBasis::Utc))
        } else if self.clock.timed > 0 {
            (&self.clock, Some(TimeBasis::Clock))
        } else {
            (&self.utc, None)
        };
        AnalyticsResult {
            events: self.events,
            counts: self.counts.clone(),
            basis,
            timed: timeline.timed,
            from: basis.map(|_| timeline.min),
            to: basis.map(|_| timeline.max),
            interval: timeline.interval,
            timeline: timeline.output(basis),
            heatmap: if basis.is_some() {
                timeline.heatmap.clone()
            } else {
                Vec::new()
            },
            errors: self.errors.top(),
            categories: self.categories.top(),
            fields: self.fields.values().cloned().collect(),
            metric: self.metric.summary(),
            histogram: self
                .metric
                .histogram(self.options.buckets.unwrap_or(36).min(HISTOGRAM_BINS)),
        }
    }
}
