use std::collections::BTreeMap;
use std::fs;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::Path;
use std::sync::{Mutex, OnceLock};

use regex::{Regex, RegexBuilder};

use crate::errors::{Result, SpecioError};
use crate::models::events::{
    EventDto, EventFilterSpec, EventIndexEntry, EventInspection, EventSearchMatch, EventSearchMode,
    EventSearchOutcome, EventTime, EventsMetadata, FileIdentity, FollowUpdate, LogSeverity,
    ParsedLogLine, SeverityCounts,
};
use crate::models::{sanitize_multiline, sanitize_single_line, Diagnostic, SourceLocation};
use crate::operations::analytics::{
    hour_of, matches_facet, matches_numeric, AnalyticsCache, AnalyticsOptions, AnalyticsResult,
};
use crate::sessions::cancel::CancelToken;
use crate::sources::DataSource;

const CANCEL_CHECK_INTERVAL: usize = 4_096;
const PROGRESS_REPORT_INTERVAL: usize = 50_000;
const MAX_CONTINUATION_LINES: u32 = 500;
const MAX_EVENT_INSPECT_BYTES: usize = 512 * 1024;
const MAX_SINGLE_EVENT_BYTES: u64 = 4 * 1024 * 1024;
const MAX_FOLLOW_CHUNK_BYTES: usize = 4 * 1024 * 1024;
const REGEX_SIZE_LIMIT: usize = 1 << 20;
const REGEX_DFA_LIMIT: usize = 2 << 20;

/// Byte-offset indexed event stream supporting static logs, multiline stack traces,
/// JSON/standard/syslog/logfmt/plain-text parsing, and incremental live follow with rotation detection.
#[derive(Debug)]
pub struct EventStream {
    pub source: DataSource,
    pub entries: Vec<EventIndexEntry>,
    pub counts: SeverityCounts,
    pub detected_format: String,
    /// Exact byte offset of the last complete newline-terminated line indexed so far.
    pub indexed_end_byte: u64,
    /// Next 1-based line number expected on append.
    pub next_line_number: u64,
    pub file_identity: Option<FileIdentity>,
    pub diagnostics: Vec<Diagnostic>,
    pub notice: Option<String>,
    structured_fields: bool,
    analytics: Mutex<Option<AnalyticsCache>>,
}

impl EventStream {
    pub fn open<F>(source: DataSource, cancel: &CancelToken, mut on_progress: F) -> Result<Self>
    where
        F: FnMut(u64, Option<u64>, &str),
    {
        let file_identity = source.path().and_then(read_file_identity);
        let mut stream = Self {
            source,
            entries: Vec::new(),
            counts: SeverityCounts::default(),
            detected_format: "plain".to_string(),
            indexed_end_byte: 0,
            next_line_number: 1,
            file_identity,
            diagnostics: Vec::new(),
            notice: None,
            structured_fields: false,
            analytics: Mutex::new(None),
        };

        stream.index_from_offset(0, false, cancel, &mut on_progress)?;
        Ok(stream)
    }

    /// Incrementally ingest newly appended complete lines (for live follow), or detect truncation / rotation.
    /// Partial lines lacking a trailing `\n` are deferred until flushed so half-written lines aren't split.
    pub fn poll_append(&mut self, cancel: &CancelToken) -> Result<FollowUpdate> {
        let DataSource::File { path, .. } = &self.source else {
            return Ok(FollowUpdate::default());
        };
        let path = path.clone();

        let Some(cur_id) = read_file_identity(&path) else {
            let notice =
                "Log file was removed or is temporarily unavailable (waiting for rotation)";
            if self.notice.as_deref() == Some(notice) {
                return Ok(FollowUpdate::default());
            }
            self.notice = Some(notice.to_string());
            return Ok(FollowUpdate {
                notice: Some(notice.to_string()),
                ..FollowUpdate::default()
            });
        };

        let inode_changed = self
            .file_identity
            .map(|prev| {
                prev.ino != 0
                    && cur_id.ino != 0
                    && (prev.ino != cur_id.ino || prev.dev != cur_id.dev)
            })
            .unwrap_or(false);
        let truncated = cur_id.size < self.indexed_end_byte;

        if inode_changed || truncated {
            let reason = if inode_changed {
                "Log file rotated (new inode detected); reloaded from beginning"
            } else {
                "Log file truncated; reloaded from beginning"
            };
            self.entries.clear();
            self.structured_fields = false;
            *self.analytics.get_mut().expect("analytics lock poisoned") = None;
            self.counts = SeverityCounts::default();
            self.indexed_end_byte = 0;
            self.next_line_number = 1;
            self.file_identity = Some(cur_id);
            self.notice = Some(reason.to_string());
            if let Ok(refreshed) = self.source.refreshed() {
                self.source = refreshed;
            }
            let (added, updated_last) =
                self.index_from_offset(0, true, cancel, &mut |_, _, _| {})?;
            return Ok(FollowUpdate {
                new_events: added,
                updated_last_event: updated_last,
                rotated_or_truncated: true,
                notice: Some(reason.to_string()),
                diagnostics: Vec::new(),
            });
        }

        if cur_id.size == self.indexed_end_byte {
            return Ok(FollowUpdate::default());
        }

        self.file_identity = Some(cur_id);
        if let Ok(refreshed) = self.source.refreshed() {
            self.source = refreshed;
        }
        let start_offset = self.indexed_end_byte;
        let (added, updated_last) =
            self.index_from_offset(start_offset, true, cancel, &mut |_, _, _| {})?;
        // Clear any temporary rotation-wait notice once new events stream in normally.
        if added > 0 || updated_last {
            self.notice = None;
        }
        Ok(FollowUpdate {
            new_events: added,
            updated_last_event: updated_last,
            rotated_or_truncated: false,
            notice: None,
            diagnostics: Vec::new(),
        })
    }

    fn index_from_offset<F>(
        &mut self,
        start_byte: u64,
        defer_partial_eof: bool,
        cancel: &CancelToken,
        on_progress: &mut F,
    ) -> Result<(usize, bool)>
    where
        F: FnMut(u64, Option<u64>, &str),
    {
        let mut reader = self.source.open_reader()?;
        reader
            .seek(SeekFrom::Start(start_byte))
            .map_err(|e| SpecioError::from_io(e, self.source.name()))?;

        let mut buf_reader = BufReader::with_capacity(64 * 1024, reader);
        let mut line_buf = Vec::new();
        let mut cursor = start_byte;
        let mut bytes_processed = 0usize;
        let mut added_events = 0usize;
        let mut updated_last_event = false;
        let mut format_votes: BTreeMap<&'static str, usize> = BTreeMap::new();
        let total_size = self.source.size_bytes();

        loop {
            if self.entries.len().is_multiple_of(CANCEL_CHECK_INTERVAL) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            if defer_partial_eof && bytes_processed >= MAX_FOLLOW_CHUNK_BYTES {
                // Bounded batch per follow tick so heavy log bursts never starve RPC!
                break;
            }

            line_buf.clear();
            let n = buf_reader
                .read_until(b'\n', &mut line_buf)
                .map_err(|e| SpecioError::from_io(e, self.source.name()))?;
            if n == 0 {
                break;
            }

            let has_newline = line_buf.ends_with(b"\n");
            if defer_partial_eof && !has_newline {
                // Incomplete line mid-write during live tail: wait for newline on next tick!
                break;
            }

            let line_start = cursor;
            cursor += n as u64;
            bytes_processed += n;

            let line_num = self.next_line_number;
            self.next_line_number += 1;

            let mut slice = line_buf.as_slice();
            if line_num == 1 && slice.starts_with(b"\xef\xbb\xbf") {
                slice = &slice[3..];
            }
            while slice.ends_with(b"\n") || slice.ends_with(b"\r") {
                slice = &slice[..slice.len() - 1];
            }

            if slice.is_empty() {
                self.indexed_end_byte = cursor;
                continue;
            }

            let lossy = String::from_utf8_lossy(slice);
            let is_continuation = !self.entries.is_empty() && looks_like_continuation(&lossy);

            if is_continuation {
                if let Some(last) = self.entries.last_mut() {
                    if last.line_count < MAX_CONTINUATION_LINES
                        && (cursor - last.byte_offset) <= MAX_SINGLE_EVENT_BYTES
                    {
                        last.byte_len = cursor - last.byte_offset;
                        last.line_count += 1;
                        self.indexed_end_byte = cursor;
                        if added_events == 0 {
                            updated_last_event = true;
                        }
                        continue;
                    }
                }
            }

            let parsed = parse_log_line(&lossy);
            if self.entries.len() < 200 {
                *format_votes.entry(parsed.detected_kind).or_insert(0) += 1;
            }

            let idx = self.entries.len() as u64;
            self.counts.inc(parsed.severity);
            self.structured_fields |= !parsed.fields.is_empty();
            self.entries.push(EventIndexEntry {
                event_index: idx,
                byte_offset: line_start,
                byte_len: cursor - line_start,
                start_line: line_num,
                line_count: 1,
                severity: parsed.severity,
                time: parsed.time,
            });
            added_events += 1;
            self.indexed_end_byte = cursor;

            if self.entries.len().is_multiple_of(PROGRESS_REPORT_INTERVAL) {
                on_progress(cursor.min(total_size), Some(total_size), "indexing");
            }
        }

        if start_byte == 0 {
            if let Some((&best_fmt, _)) = format_votes.iter().max_by_key(|&(_, count)| count) {
                self.detected_format = best_fmt.to_string();
            }
        }

        Ok((added_events, updated_last_event))
    }

    pub fn event_count(&self) -> usize {
        self.entries.len()
    }

    pub fn metadata(
        &self,
        filtered_events: usize,
        following: bool,
        paused: bool,
    ) -> EventsMetadata {
        EventsMetadata {
            total_events: self.entries.len(),
            filtered_events,
            counts: self.counts.clone(),
            detected_format: self.detected_format.clone(),
            following,
            paused,
            notice: self.notice.clone(),
        }
    }

    fn read_raw_event_bytes(
        &self,
        reader: &mut crate::sources::SourceReader,
        entry: EventIndexEntry,
    ) -> Result<Vec<u8>> {
        let len = entry.byte_len.min(MAX_SINGLE_EVENT_BYTES) as usize;
        reader
            .seek(SeekFrom::Start(entry.byte_offset))
            .map_err(|e| SpecioError::from_io(e, self.source.name()))?;
        let mut buf = vec![0u8; len];
        let mut total = 0usize;
        while total < len {
            let n = reader
                .read(&mut buf[total..])
                .map_err(|e| SpecioError::from_io(e, self.source.name()))?;
            if n == 0 {
                break;
            }
            total += n;
        }
        buf.truncate(total);
        Ok(buf)
    }

    pub(crate) fn has_structured_fields(&self) -> bool {
        self.structured_fields
    }

    pub(crate) fn analytics_line(
        &self,
        reader: &mut crate::sources::SourceReader,
        entry: EventIndexEntry,
        bytes: &mut Vec<u8>,
    ) -> Result<ParsedLogLine> {
        bytes.clear();
        reader
            .seek(SeekFrom::Start(entry.byte_offset))
            .map_err(|e| SpecioError::from_io(e, self.source.name()))?;
        reader
            .take(entry.byte_len.min(64 * 1024))
            .read_to_end(bytes)
            .map_err(|e| SpecioError::from_io(e, self.source.name()))?;
        let first = bytes.split(|&b| b == b'\n').next().unwrap_or_default();
        let first = first.strip_prefix(b"\xef\xbb\xbf").unwrap_or(first);
        Ok(parse_log_line(&String::from_utf8_lossy(first)))
    }

    pub fn analytics(
        &self,
        options: AnalyticsOptions,
        filter: &EventFilterSpec,
        indices: Option<&[usize]>,
        cancel: &CancelToken,
    ) -> Result<AnalyticsResult> {
        let options = options.normalize();
        if options
            .field
            .iter()
            .chain(options.metric.iter())
            .any(|field| field.len() > 256)
        {
            return Err(SpecioError::InvalidRequest(
                "analytic field name exceeds 256 bytes".into(),
            ));
        }
        let mut cache = self.analytics.lock().expect("analytics lock poisoned");
        if cache
            .as_ref()
            .is_none_or(|last| !last.matches(&options, filter, indices, self.entries.len()))
        {
            *cache = Some(AnalyticsCache::new(options, filter.clone()));
        }
        let agg = cache.as_mut().expect("analytics cache populated");
        agg.update(self, indices, cancel)?;
        Ok(agg.result())
    }

    pub fn viewport(
        &self,
        view_indices: Option<&[usize]>,
        offset: usize,
        limit: usize,
        max_message_chars: usize,
    ) -> Result<Vec<EventDto>> {
        let total = view_indices.map(|v| v.len()).unwrap_or(self.entries.len());
        if offset >= total || limit == 0 {
            return Ok(Vec::new());
        }
        let end = offset.saturating_add(limit).min(total);
        let mut reader = self.source.open_reader()?;
        let mut out = Vec::with_capacity(end - offset);

        for view_idx in offset..end {
            let event_idx = view_indices.map(|v| v[view_idx]).unwrap_or(view_idx);
            let Some(&entry) = self.entries.get(event_idx) else {
                continue;
            };
            let raw_bytes = self.read_raw_event_bytes(&mut reader, entry)?;
            let raw_str = String::from_utf8_lossy(&raw_bytes);
            let first_line = raw_str.lines().next().unwrap_or("");
            let parsed = parse_log_line(first_line);

            let (preview, truncated) = sanitize_single_line(&parsed.message, max_message_chars);

            out.push(EventDto {
                view_index: view_idx,
                event_index: entry.event_index,
                start_line: entry.start_line,
                line_count: entry.line_count,
                timestamp: parsed.timestamp,
                severity: entry.severity,
                severity_label: entry.severity.label().to_string(),
                message_preview: preview,
                truncated,
                has_fields: !parsed.fields.is_empty(),
            });
        }

        Ok(out)
    }

    pub fn inspect_event(&self, view_index: usize, event_index: usize) -> Result<EventInspection> {
        let &entry = self
            .entries
            .get(event_index)
            .ok_or_else(|| SpecioError::OutOfRange(format!("event {event_index} out of range")))?;
        let mut reader = self.source.open_reader()?;
        let raw_bytes = self.read_raw_event_bytes(&mut reader, entry)?;
        let raw_text = String::from_utf8_lossy(&raw_bytes)
            .trim_end_matches(['\r', '\n'])
            .to_string();

        let mut lines_iter = raw_text.lines();
        let first_line = lines_iter.next().unwrap_or("");
        let parsed = parse_log_line(first_line);

        let full_msg = if entry.line_count > 1 {
            let mut combined = parsed.message.clone();
            for cont in lines_iter {
                combined.push('\n');
                combined.push_str(cont);
            }
            combined
        } else {
            parsed.message
        };

        let byte_len = raw_text.len();
        let (msg_display, msg_trunc) = sanitize_multiline(&full_msg, MAX_EVENT_INSPECT_BYTES);
        let (raw_display, raw_trunc) = sanitize_multiline(&raw_text, MAX_EVENT_INSPECT_BYTES);
        let raw_bounded = if byte_len <= MAX_EVENT_INSPECT_BYTES {
            raw_text
        } else {
            let mut cut = MAX_EVENT_INSPECT_BYTES;
            while cut > 0 && !raw_text.is_char_boundary(cut) {
                cut -= 1;
            }
            raw_text[..cut].to_string()
        };

        Ok(EventInspection {
            view_index,
            event_index: entry.event_index,
            start_line: entry.start_line,
            line_count: entry.line_count,
            timestamp: parsed.timestamp,
            severity: entry.severity,
            severity_label: entry.severity.label().to_string(),
            message_display: msg_display,
            raw_display,
            raw_text: raw_bounded,
            truncated: msg_trunc || raw_trunc,
            byte_len,
            fields: parsed.fields,
            source: SourceLocation {
                path: self.source.path().map(|p| p.to_string_lossy().to_string()),
                line: entry.start_line,
                byte_offset: entry.byte_offset,
            },
        })
    }

    pub fn apply_filter(
        &self,
        spec: &EventFilterSpec,
        cancel: &CancelToken,
    ) -> Result<Option<Vec<usize>>> {
        if spec.is_empty() {
            return Ok(None);
        }
        self.filter_range(0, self.entries.len(), spec, cancel)
            .map(Some)
    }

    /// Filter a half-open range `start_idx..end_idx` of event indices (used for O(delta) live follow).
    pub fn filter_range(
        &self,
        start_idx: usize,
        end_idx: usize,
        spec: &EventFilterSpec,
        cancel: &CancelToken,
    ) -> Result<Vec<usize>> {
        let end_idx = end_idx.min(self.entries.len());
        if start_idx >= end_idx {
            return Ok(Vec::new());
        }
        if spec.is_empty() {
            return Ok((start_idx..end_idx).collect());
        }

        let query_str = spec.query.as_deref().unwrap_or("");
        let has_query = !query_str.is_empty();
        let regex = if has_query && spec.mode == EventSearchMode::Regex {
            let re = RegexBuilder::new(query_str)
                .case_insensitive(!spec.case_sensitive)
                .size_limit(REGEX_SIZE_LIMIT)
                .dfa_size_limit(REGEX_DFA_LIMIT)
                .build()
                .map_err(|e| SpecioError::InvalidRegex(e.to_string()))?;
            Some(re)
        } else {
            None
        };
        let needle_lower = query_str.to_lowercase();

        if spec.facets.len() > 16 || spec.numeric.len() > 16 {
            return Err(SpecioError::InvalidFilter("too many chart filters".into()));
        }
        if spec
            .time_range
            .as_ref()
            .is_some_and(|range| range.start >= range.end)
            || spec
                .hour
                .as_ref()
                .is_some_and(|hour| hour.hour > 23 || hour.weekday.is_some_and(|day| day > 6))
            || spec
                .numeric
                .iter()
                .any(|n| !n.min.is_finite() || !n.max.is_finite() || n.min > n.max)
        {
            return Err(SpecioError::InvalidFilter(
                "invalid chart filter range".into(),
            ));
        }
        let needs_fields = !spec.facets.is_empty() || !spec.numeric.is_empty();
        let mut reader = (has_query || needs_fields)
            .then(|| self.source.open_reader())
            .transpose()?;
        let mut line = Vec::new();
        let mut out = Vec::new();
        for (idx, &entry) in self.entries[start_idx..end_idx].iter().enumerate() {
            let real_idx = start_idx + idx;
            if real_idx.is_multiple_of(CANCEL_CHECK_INTERVAL) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            if !spec.severities.is_empty() && !spec.severities.contains(&entry.severity) {
                continue;
            }
            if let Some(range) = &spec.time_range {
                if !entry.time.is_some_and(|time| range.contains(time)) {
                    continue;
                }
            }
            if let Some(hour) = &spec.hour {
                if !entry.time.is_some_and(|time| {
                    time.basis == hour.basis && hour_of(time) == Some((hour.weekday, hour.hour))
                }) {
                    continue;
                }
            }
            if let Some(reader) = reader.as_mut() {
                if has_query {
                    let bytes = self.read_raw_event_bytes(reader, entry)?;
                    let text = String::from_utf8_lossy(&bytes);
                    let hit = match &regex {
                        Some(re) => re.is_match(&text),
                        None if spec.case_sensitive => text.contains(query_str),
                        None => text.to_lowercase().contains(&needle_lower),
                    };
                    if !hit {
                        continue;
                    }
                }
                if needs_fields {
                    let parsed = self.analytics_line(reader, entry, &mut line)?;
                    if !spec
                        .facets
                        .iter()
                        .all(|facet| matches_facet(facet, entry, &parsed))
                        || !spec
                            .numeric
                            .iter()
                            .all(|range| matches_numeric(range, &parsed))
                    {
                        continue;
                    }
                }
            }
            out.push(real_idx);
        }

        Ok(out)
    }

    pub fn search(
        &self,
        view_indices: Option<&[usize]>,
        query: &str,
        mode: EventSearchMode,
        case_sensitive: bool,
        max_matches: Option<usize>,
        cancel: &CancelToken,
    ) -> Result<EventSearchOutcome> {
        if query.is_empty() {
            return Ok(EventSearchOutcome {
                matches: Vec::new(),
                total_matches: 0,
                truncated: false,
            });
        }
        let max_m = max_matches.unwrap_or(5_000).clamp(1, 20_000);
        let regex = if mode == EventSearchMode::Regex {
            let re = RegexBuilder::new(query)
                .case_insensitive(!case_sensitive)
                .size_limit(REGEX_SIZE_LIMIT)
                .dfa_size_limit(REGEX_DFA_LIMIT)
                .build()
                .map_err(|e| SpecioError::InvalidRegex(e.to_string()))?;
            Some(re)
        } else {
            None
        };
        let needle_lower = query.to_lowercase();

        let total = view_indices.map(|v| v.len()).unwrap_or(self.entries.len());
        let mut reader = self.source.open_reader()?;
        let mut matches = Vec::new();
        let mut total_matches = 0usize;
        let mut truncated = false;

        for view_idx in 0..total {
            if view_idx.is_multiple_of(CANCEL_CHECK_INTERVAL) && cancel.is_cancelled() {
                return Err(SpecioError::Cancelled);
            }
            let event_idx = view_indices.map(|v| v[view_idx]).unwrap_or(view_idx);
            let &entry = &self.entries[event_idx];
            let raw = self.read_raw_event_bytes(&mut reader, entry)?;
            let text = String::from_utf8_lossy(&raw);
            let hit = match &regex {
                Some(re) => re.is_match(&text),
                None => {
                    if case_sensitive {
                        text.contains(query)
                    } else {
                        text.to_lowercase().contains(&needle_lower)
                    }
                }
            };
            if hit {
                total_matches += 1;
                if matches.len() < max_m {
                    matches.push(EventSearchMatch {
                        view_index: view_idx,
                        event_index: entry.event_index,
                        start_line: entry.start_line,
                    });
                } else {
                    truncated = true;
                }
            }
        }

        Ok(EventSearchOutcome {
            matches,
            total_matches,
            truncated,
        })
    }

    /// Find next or previous event matching any severity in `targets` (wrapping cleanly, zero disk I/O!).
    pub fn find_severity(
        &self,
        view_indices: Option<&[usize]>,
        from_view_index: usize,
        forward: bool,
        targets: &[LogSeverity],
    ) -> Option<usize> {
        let total = view_indices.map(|v| v.len()).unwrap_or(self.entries.len());
        if total == 0 || targets.is_empty() {
            return None;
        }
        for step in 1..=total {
            let candidate = if forward {
                (from_view_index + step) % total
            } else {
                (from_view_index + total - (step % total)) % total
            };
            let event_idx = view_indices.map(|v| v[candidate]).unwrap_or(candidate);
            if let Some(entry) = self.entries.get(event_idx) {
                if targets.contains(&entry.severity) {
                    return Some(candidate);
                }
            }
        }
        None
    }
}

fn read_file_identity(path: &Path) -> Option<FileIdentity> {
    let meta = fs::metadata(path).ok()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some(FileIdentity {
            dev: meta.dev(),
            ino: meta.ino(),
            size: meta.len(),
        })
    }
    #[cfg(not(unix))]
    {
        Some(FileIdentity {
            dev: 0,
            ino: 0,
            size: meta.len(),
        })
    }
}

fn looks_like_continuation(line: &str) -> bool {
    if line.starts_with('\t') || line.starts_with("  ") {
        // Make sure it isn't a JSON log line that happens to be indented
        let trimmed = line.trim_start();
        if trimmed.starts_with('{') && trimmed.ends_with('}') {
            return false;
        }
        return true;
    }
    let trimmed = line.trim_start();
    trimmed.starts_with("Caused by:")
        || trimmed.starts_with("Traceback (most recent call last):")
        || trimmed.starts_with("... ")
        || trimmed.starts_with("stack backtrace:")
        || trimmed.starts_with("at ")
}

/// Multi-format log line parser supporting JSON logs, standard timestamped logs, syslog, logfmt,
/// and lossless plain-text fallback.
pub fn parse_log_line(line: &str) -> ParsedLogLine {
    let trimmed = line.trim();

    // 1. Structured JSON log line
    if trimmed.starts_with('{') && trimmed.ends_with('}') {
        if let Ok(serde_json::Value::Object(map)) =
            serde_json::from_str::<serde_json::Value>(trimmed)
        {
            let mut timestamp = None;
            let mut severity = LogSeverity::Unknown;
            let mut message = None;
            let mut fields = BTreeMap::new();

            for (k, v) in map {
                let val_str = match &v {
                    serde_json::Value::String(s) => s.clone(),
                    serde_json::Value::Null => "null".to_string(),
                    other => other.to_string(),
                };
                let kl = k.to_ascii_lowercase();
                if timestamp.is_none()
                    && matches!(
                        kl.as_str(),
                        "timestamp" | "ts" | "time" | "@timestamp" | "datetime"
                    )
                {
                    timestamp = Some(val_str.clone());
                } else if severity == LogSeverity::Unknown
                    && matches!(
                        kl.as_str(),
                        "level" | "lvl" | "severity" | "log.level" | "loglevel"
                    )
                {
                    severity = parse_severity_token(&val_str);
                } else if message.is_none()
                    && matches!(kl.as_str(), "message" | "msg" | "event" | "error")
                {
                    message = Some(val_str.clone());
                } else {
                    fields.insert(k, val_str);
                }
            }

            let msg_text = message.unwrap_or_else(|| trimmed.to_string());
            return ParsedLogLine {
                time: timestamp.as_deref().and_then(EventTime::parse),
                timestamp: timestamp.as_deref().map(compact_timestamp),
                severity,
                message: msg_text,
                fields,
                detected_kind: "json",
            };
        }
    }

    // 2. Logfmt (`time=... level=error msg="..."`)
    if trimmed.contains("level=")
        && (trimmed.contains("msg=") || trimmed.contains("time=") || trimmed.contains("ts="))
    {
        if let Some(parsed) = parse_logfmt(trimmed) {
            return parsed;
        }
    }

    // 3. Standard timestamped / syslog / bracketed log lines
    static RE_ISO_LOG: OnceLock<Regex> = OnceLock::new();
    let re_iso = RE_ISO_LOG.get_or_init(|| {
        Regex::new(
            r"^\[?(?P<ts>\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?(?:Z|[+-]\d{2}:?\d{2})?|\d{2}:\d{2}:\d{2}(?:[.,]\d+)?)\]?\s*(?:\[?(?P<lvl>TRACE|DEBUG|DBG|INFO|INF|WARN|WARNING|WRN|ERROR|ERR|FATAL|CRITICAL|CRIT|PANIC)\]?:?)?\s*(?P<msg>.*)$",
        )
        .expect("valid iso log regex")
    });

    if let Some(caps) = re_iso.captures(trimmed) {
        let ts = caps.name("ts").map(|m| m.as_str());
        let mut sev = caps
            .name("lvl")
            .map(|m| parse_severity_token(m.as_str()))
            .unwrap_or(LogSeverity::Unknown);
        let mut msg = caps
            .name("msg")
            .map(|m| m.as_str().trim())
            .unwrap_or("")
            .to_string();

        // Handle formats like `2026-12-05 14:20:08 [auth] ERROR Connection timeout`
        if sev == LogSeverity::Unknown {
            if let Some((found_sev, rest)) = extract_leading_severity(&msg) {
                sev = found_sev;
                msg = rest;
            }
        }
        return ParsedLogLine {
            time: ts.and_then(EventTime::parse),
            timestamp: ts.map(compact_timestamp),
            severity: sev,
            message: if msg.is_empty() {
                trimmed.to_string()
            } else {
                msg
            },
            fields: BTreeMap::new(),
            detected_kind: "standard",
        };
    }

    // 4. Syslog (`Dec  5 14:20:08 host proc[123]: ERROR ...`)
    static RE_SYSLOG: OnceLock<Regex> = OnceLock::new();
    let re_sys = RE_SYSLOG.get_or_init(|| {
        Regex::new(r"^(?P<ts>[A-Z][a-z]{2}\s+\d{1,2}\s+\d{2}:\d{2}:\d{2})\s+(?P<host>\S+)\s+(?P<proc>[^:]+):\s*(?P<msg>.*)$")
            .expect("valid syslog regex")
    });
    if let Some(caps) = re_sys.captures(trimmed) {
        let ts = caps.name("ts").map(|m| m.as_str().to_string());
        let msg_raw = caps.name("msg").map(|m| m.as_str()).unwrap_or("");
        let (sev, msg) = extract_leading_severity(msg_raw)
            .unwrap_or_else(|| (detect_inline_severity(msg_raw), msg_raw.to_string()));
        let mut fields = BTreeMap::new();
        if let Some(h) = caps.name("host") {
            fields.insert("host".into(), h.as_str().into());
        }
        if let Some(p) = caps.name("proc") {
            fields.insert("process".into(), p.as_str().into());
        }
        return ParsedLogLine {
            timestamp: ts,
            time: None,
            severity: sev,
            message: msg,
            fields,
            detected_kind: "syslog",
        };
    }

    // 5. Plain-text fallback (still recognizes leading severity like `ERROR: failed` without hiding anything)
    let (sev, msg) = extract_leading_severity(trimmed)
        .unwrap_or_else(|| (LogSeverity::Unknown, trimmed.to_string()));
    ParsedLogLine {
        timestamp: None,
        time: None,
        severity: sev,
        message: msg,
        fields: BTreeMap::new(),
        detected_kind: "plain",
    }
}

fn parse_logfmt(line: &str) -> Option<ParsedLogLine> {
    let mut fields = BTreeMap::new();
    let mut timestamp = None;
    let mut severity = LogSeverity::Unknown;
    let mut message = None;

    let bytes = line.as_bytes();
    let mut i = 0;
    let mut pairs = 0usize;

    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let k_start = i;
        while i < bytes.len() && bytes[i] != b'=' && !bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() || bytes[i] != b'=' {
            return None;
        }
        let key = &line[k_start..i];
        i += 1; // skip '='
        let val = if i < bytes.len() && bytes[i] == b'"' {
            i += 1;
            let mut s = String::new();
            while i < bytes.len() {
                if bytes[i] == b'\\' && i + 1 < bytes.len() {
                    i += 1;
                    let ch = line[i..].chars().next()?;
                    s.push(ch);
                    i += ch.len_utf8();
                } else if bytes[i] == b'"' {
                    i += 1;
                    break;
                } else {
                    let ch = line[i..].chars().next()?;
                    s.push(ch);
                    i += ch.len_utf8();
                }
            }
            s
        } else {
            let v_start = i;
            while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            line[v_start..i].to_string()
        };

        pairs += 1;
        match key.to_ascii_lowercase().as_str() {
            "time" | "ts" | "timestamp" => timestamp = Some(val),
            "level" | "lvl" | "severity" => severity = parse_severity_token(&val),
            "msg" | "message" => message = Some(val),
            _ => {
                fields.insert(key.to_string(), val);
            }
        }
    }

    if pairs < 2 {
        return None;
    }
    Some(ParsedLogLine {
        time: timestamp.as_deref().and_then(EventTime::parse),
        timestamp: timestamp.as_deref().map(compact_timestamp),
        severity,
        message: message.unwrap_or_else(|| line.to_string()),
        fields,
        detected_kind: "logfmt",
    })
}

fn compact_timestamp(raw: &str) -> String {
    let trimmed = raw.trim();
    let bytes = trimmed.as_bytes();
    // Show clean `HH:MM:SS` for ISO-8601 timestamps without risking UTF-8 char-boundary slicing.
    if bytes.len() >= 19
        && (bytes[10] == b'T' || bytes[10] == b' ')
        && bytes[..19].iter().all(|b| b.is_ascii())
    {
        trimmed[11..19].to_string()
    } else {
        trimmed.chars().take(19).collect()
    }
}

fn parse_severity_token(tok: &str) -> LogSeverity {
    match tok.trim().to_ascii_uppercase().as_str() {
        "TRACE" | "TRC" => LogSeverity::Trace,
        "DEBUG" | "DBG" => LogSeverity::Debug,
        "INFO" | "INF" | "NOTICE" => LogSeverity::Info,
        "WARN" | "WARNING" | "WRN" => LogSeverity::Warn,
        "ERROR" | "ERR" => LogSeverity::Error,
        "FATAL" | "CRITICAL" | "CRIT" | "PANIC" | "EMERG" => LogSeverity::Fatal,
        _ => LogSeverity::Unknown,
    }
}

fn extract_leading_severity(s: &str) -> Option<(LogSeverity, String)> {
    static RE_LEAD: OnceLock<Regex> = OnceLock::new();
    let re = RE_LEAD.get_or_init(|| {
        Regex::new(
            r"^(?:\[[^\]]+\]\s+)?(?:\[?(?P<lvl>TRACE|DEBUG|DBG|INFO|INF|WARN|WARNING|WRN|ERROR|ERR|FATAL|CRITICAL|CRIT|PANIC)\]?[:\-\s]+)(?P<rest>.*)$",
        )
        .expect("valid lead sev regex")
    });
    let caps = re.captures(s)?;
    let sev = parse_severity_token(caps.name("lvl")?.as_str());
    if sev == LogSeverity::Unknown {
        return None;
    }
    let rest = caps.name("rest").map(|m| m.as_str().trim()).unwrap_or("");
    Some((sev, rest.to_string()))
}

fn detect_inline_severity(s: &str) -> LogSeverity {
    let upper = s.to_ascii_uppercase();
    if upper.contains("FATAL") || upper.contains("PANIC") || upper.contains("CRITICAL") {
        LogSeverity::Fatal
    } else if upper.contains("ERROR") {
        LogSeverity::Error
    } else if upper.contains("WARN") {
        LogSeverity::Warn
    } else if upper.contains("INFO") {
        LogSeverity::Info
    } else if upper.contains("DEBUG") {
        LogSeverity::Debug
    } else if upper.contains("TRACE") {
        LogSeverity::Trace
    } else {
        LogSeverity::Unknown
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sources::SourceSpec;

    #[test]
    fn parses_standard_json_logfmt_syslog_and_plain_lines() {
        let p1 = parse_log_line("2026-12-05T14:20:08Z ERROR Connection timeout");
        assert_eq!(p1.severity, LogSeverity::Error);
        assert_eq!(p1.timestamp.as_deref(), Some("14:20:08"));
        assert_eq!(p1.message, "Connection timeout");

        let p2 = parse_log_line(
            r#"{"ts":"2026-12-05T14:20:09Z","level":"warn","msg":"High latency","ms":820}"#,
        );
        assert_eq!(p2.severity, LogSeverity::Warn);
        assert_eq!(p2.message, "High latency");
        assert_eq!(p2.fields.get("ms").map(String::as_str), Some("820"));

        let p3 = parse_log_line(
            r#"time=2026-12-05T14:20:10Z level=info msg="Retry successful" attempt=2"#,
        );
        assert_eq!(p3.severity, LogSeverity::Info);
        assert_eq!(p3.message, "Retry successful");
        assert_eq!(p3.fields.get("attempt").map(String::as_str), Some("2"));

        let p4 = parse_log_line("arbitrary unstructured message without timestamp");
        assert_eq!(p4.severity, LogSeverity::Unknown);
        assert_eq!(
            p4.message,
            "arbitrary unstructured message without timestamp"
        );
    }

    #[test]
    fn groups_multiline_stack_traces_and_tracks_counts() {
        let log = concat!(
            "2026-12-05 14:20:01 INFO Application started\n",
            "2026-12-05 14:20:08 ERROR Unhandled exception\n",
            "  at db.connect (pool.rs:42)\n",
            "  at main (app.rs:10)\n",
            "Caused by: connection refused\n",
            "2026-12-05 14:20:10 WARN Retrying in 5s\n"
        );
        let src = DataSource::from_spec(SourceSpec::Buffer {
            name: "app.log".into(),
            content: log.into(),
            path: None,
        })
        .unwrap();

        let stream = EventStream::open(src, &CancelToken::new(), |_, _, _| {}).unwrap();
        assert_eq!(stream.event_count(), 3);
        assert_eq!(stream.counts.info, 1);
        assert_eq!(stream.counts.error, 1);
        assert_eq!(stream.counts.warn, 1);
        assert_eq!(stream.entries[1].line_count, 4);
        assert_eq!(stream.entries[1].start_line, 2);

        let insp = stream.inspect_event(1, 1).unwrap();
        assert!(insp
            .message_display
            .contains("Caused by: connection refused"));
        assert_eq!(insp.source.line, 2);
    }
}
