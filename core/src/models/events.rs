use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::models::{Diagnostic, SourceLocation};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum LogSeverity {
    Trace,
    Debug,
    Info,
    Warn,
    Error,
    Fatal,
    Unknown,
}

impl LogSeverity {
    pub fn label(self) -> &'static str {
        match self {
            Self::Trace => "TRACE",
            Self::Debug => "DEBUG",
            Self::Info => "INFO",
            Self::Warn => "WARN",
            Self::Error => "ERROR",
            Self::Fatal => "FATAL",
            Self::Unknown => "LOG",
        }
    }

    pub fn is_error_like(self) -> bool {
        matches!(self, Self::Error | Self::Fatal)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct SeverityCounts {
    pub trace: usize,
    pub debug: usize,
    pub info: usize,
    pub warn: usize,
    pub error: usize,
    pub fatal: usize,
    pub unknown: usize,
}

impl SeverityCounts {
    pub fn inc(&mut self, sev: LogSeverity) {
        match sev {
            LogSeverity::Trace => self.trace += 1,
            LogSeverity::Debug => self.debug += 1,
            LogSeverity::Info => self.info += 1,
            LogSeverity::Warn => self.warn += 1,
            LogSeverity::Error => self.error += 1,
            LogSeverity::Fatal => self.fatal += 1,
            LogSeverity::Unknown => self.unknown += 1,
        }
    }

    pub fn total_errors(&self) -> usize {
        self.error + self.fatal
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TimeBasis {
    Utc,
    Clock,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EventTime {
    pub basis: TimeBasis,
    pub second: i64,
}

impl EventTime {
    pub fn parse(raw: &str) -> Option<Self> {
        use chrono::{DateTime, NaiveDateTime, NaiveTime, Timelike};
        let raw = raw.trim();
        let decimal = raw.contains(',').then(|| raw.replace(',', "."));
        let raw = decimal.as_deref().unwrap_or(raw);
        if let Ok(value) = DateTime::parse_from_rfc3339(raw)
            .or_else(|_| DateTime::parse_from_str(raw, "%Y-%m-%d %H:%M:%S%.f%#z"))
            .or_else(|_| DateTime::parse_from_str(raw, "%Y-%m-%dT%H:%M:%S%.f%#z"))
        {
            return Some(Self {
                basis: TimeBasis::Utc,
                second: value.timestamp(),
            });
        }
        if let Ok(value) = NaiveDateTime::parse_from_str(raw, "%Y-%m-%d %H:%M:%S%.f")
            .or_else(|_| NaiveDateTime::parse_from_str(raw, "%Y-%m-%dT%H:%M:%S%.f"))
        {
            return Some(Self {
                basis: TimeBasis::Utc,
                second: value.and_utc().timestamp(),
            });
        }
        if let Ok(value) = NaiveTime::parse_from_str(raw, "%H:%M:%S%.f") {
            return Some(Self {
                basis: TimeBasis::Clock,
                second: i64::from(value.num_seconds_from_midnight()),
            });
        }
        if raw.len() == 10 || raw.len() == 13 {
            let value = raw.parse::<u64>().ok()?;
            if value >= 1_000_000_000 {
                return Some(Self {
                    basis: TimeBasis::Utc,
                    second: if raw.len() == 13 {
                        value / 1_000
                    } else {
                        value
                    } as i64,
                });
            }
        }
        None
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EventTimeRange {
    pub basis: TimeBasis,
    pub start: i64,
    /// Exclusive upper bound.
    pub end: i64,
}

impl EventTimeRange {
    pub fn contains(&self, time: EventTime) -> bool {
        self.basis == time.basis && time.second >= self.start && time.second < self.end
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EventFacet {
    /// A structured field name, or absent for error messages.
    pub field: Option<String>,
    pub value: String,
    #[serde(default)]
    pub pattern: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventNumericRange {
    pub field: String,
    pub min: f64,
    pub max: f64,
    #[serde(default)]
    pub inclusive: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EventHour {
    pub basis: TimeBasis,
    /// Monday is zero. A clock-only chart has no weekday.
    pub weekday: Option<u8>,
    pub hour: u8,
}

/// Per-event index entry with source offsets and a parsed timestamp for analytics.
#[derive(Debug, Clone, Copy)]
pub struct EventIndexEntry {
    pub event_index: u64,
    pub byte_offset: u64,
    pub byte_len: u64,
    /// 1-based starting line number in source file.
    pub start_line: u64,
    /// Number of raw lines grouped into this event (> 1 for multiline stack traces).
    pub line_count: u32,
    pub severity: LogSeverity,
    pub time: Option<EventTime>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventsMetadata {
    pub total_events: usize,
    pub filtered_events: usize,
    pub counts: SeverityCounts,
    pub detected_format: String,
    pub following: bool,
    pub paused: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventDto {
    pub view_index: usize,
    pub event_index: u64,
    pub start_line: u64,
    pub line_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp: Option<String>,
    pub severity: LogSeverity,
    pub severity_label: String,
    pub message_preview: String,
    pub truncated: bool,
    pub has_fields: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct EventInspection {
    pub view_index: usize,
    pub event_index: u64,
    pub start_line: u64,
    pub line_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp: Option<String>,
    pub severity: LogSeverity,
    pub severity_label: String,
    pub message_display: String,
    pub raw_display: String,
    pub raw_text: String,
    pub truncated: bool,
    pub byte_len: usize,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub fields: BTreeMap<String, String>,
    pub source: SourceLocation,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum EventSearchMode {
    #[default]
    Plain,
    Regex,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct EventFilterSpec {
    /// Empty means all severities are included.
    #[serde(default)]
    pub severities: Vec<LogSeverity>,
    #[serde(default)]
    pub query: Option<String>,
    #[serde(default)]
    pub mode: EventSearchMode,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub time_range: Option<EventTimeRange>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hour: Option<EventHour>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub facets: Vec<EventFacet>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub numeric: Vec<EventNumericRange>,
}

impl EventFilterSpec {
    pub fn is_empty(&self) -> bool {
        self.severities.is_empty()
            && self.query.as_deref().unwrap_or("").is_empty()
            && self.time_range.is_none()
            && self.hour.is_none()
            && self.facets.is_empty()
            && self.numeric.is_empty()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EventSearchMatch {
    pub view_index: usize,
    pub event_index: u64,
    pub start_line: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EventSearchOutcome {
    pub matches: Vec<EventSearchMatch>,
    pub total_matches: usize,
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ParsedLogLine {
    pub timestamp: Option<String>,
    #[serde(skip)]
    pub time: Option<EventTime>,
    pub severity: LogSeverity,
    pub message: String,
    pub fields: BTreeMap<String, String>,
    pub detected_kind: &'static str,
}

/// File identity used to detect log rotation (inode change on Unix) and truncation.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FileIdentity {
    pub dev: u64,
    pub ino: u64,
    pub size: u64,
}

/// Result of scanning appended bytes during live follow.
#[derive(Debug, Clone, Default)]
pub struct FollowUpdate {
    pub new_events: usize,
    pub updated_last_event: bool,
    pub rotated_or_truncated: bool,
    pub notice: Option<String>,
    pub diagnostics: Vec<Diagnostic>,
}
