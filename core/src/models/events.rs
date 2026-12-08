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

/// Compact per-event index entry (~32 bytes) keeping memory bounded on 500 MB+ log files.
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

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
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
}

impl EventFilterSpec {
    pub fn is_empty(&self) -> bool {
        self.severities.is_empty() && self.query.as_deref().map(|q| q.is_empty()).unwrap_or(true)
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
