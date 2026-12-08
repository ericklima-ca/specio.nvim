use std::fs::{self, File};
use std::io::{BufRead, BufReader, Cursor, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::UNIX_EPOCH;

use serde::{Deserialize, Serialize};

use crate::errors::{Result, SpecioError};

/// Source descriptor sent from frontend in `session.open`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SourceSpec {
    File {
        path: String,
    },
    Buffer {
        name: String,
        content: String,
        #[serde(default)]
        path: Option<String>,
    },
}

/// Public source metadata returned in session responses.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SourceInfo {
    pub kind: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    pub size_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub modified_unix_ms: Option<u64>,
    pub stale: bool,
}

#[derive(Debug, Clone)]
pub enum DataSource {
    File {
        path: PathBuf,
        name: String,
        size_bytes: u64,
        modified_unix_ms: Option<u64>,
    },
    Buffer {
        name: String,
        path: Option<PathBuf>,
        bytes: Arc<[u8]>,
    },
}

/// Seekable read-only stream opened from a `DataSource`.
pub enum SourceReader {
    File(File),
    Memory(Cursor<Arc<[u8]>>),
}

impl Read for SourceReader {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            Self::File(f) => f.read(buf),
            Self::Memory(c) => c.read(buf),
        }
    }
}

impl Seek for SourceReader {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        match self {
            Self::File(f) => f.seek(pos),
            Self::Memory(c) => c.seek(pos),
        }
    }
}

impl DataSource {
    pub fn from_spec(spec: SourceSpec) -> Result<Self> {
        match spec {
            SourceSpec::File { path } => {
                if path.trim().is_empty() {
                    return Err(SpecioError::InvalidRequest(
                        "file path cannot be empty".into(),
                    ));
                }
                let path_buf = PathBuf::from(&path);
                let meta =
                    fs::metadata(&path_buf).map_err(|err| SpecioError::from_io(err, &path))?;
                if meta.is_dir() {
                    return Err(SpecioError::InvalidRequest(format!(
                        "path is a directory, not a file: {path}"
                    )));
                }
                // Verify readability immediately via read-only open.
                let _ = File::open(&path_buf).map_err(|err| SpecioError::from_io(err, &path))?;

                let modified_unix_ms = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as u64);

                let name = path_buf
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(&path)
                    .to_string();

                Ok(Self::File {
                    path: path_buf,
                    name,
                    size_bytes: meta.len(),
                    modified_unix_ms,
                })
            }
            SourceSpec::Buffer {
                name,
                content,
                path,
            } => {
                let bytes: Arc<[u8]> = Arc::from(content.into_bytes());
                let display_name = if name.trim().is_empty() {
                    "[Buffer]".to_string()
                } else {
                    name
                };
                Ok(Self::Buffer {
                    name: display_name,
                    path: path.filter(|p| !p.is_empty()).map(PathBuf::from),
                    bytes,
                })
            }
        }
    }

    pub fn open_reader(&self) -> Result<SourceReader> {
        match self {
            Self::File { path, .. } => {
                let file = File::open(path)
                    .map_err(|err| SpecioError::from_io(err, &path.to_string_lossy()))?;
                Ok(SourceReader::File(file))
            }
            Self::Buffer { bytes, .. } => Ok(SourceReader::Memory(Cursor::new(Arc::clone(bytes)))),
        }
    }

    pub fn path(&self) -> Option<&Path> {
        match self {
            Self::File { path, .. } => Some(path.as_path()),
            Self::Buffer { path, .. } => path.as_deref(),
        }
    }

    pub fn name(&self) -> &str {
        match self {
            Self::File { name, .. } | Self::Buffer { name, .. } => name,
        }
    }

    pub fn extension_lower(&self) -> Option<String> {
        self.path()
            .and_then(|p| p.extension())
            .and_then(|e| e.to_str())
            .map(|s| s.to_ascii_lowercase())
    }

    pub fn size_bytes(&self) -> u64 {
        match self {
            Self::File { size_bytes, .. } => *size_bytes,
            Self::Buffer { bytes, .. } => bytes.len() as u64,
        }
    }

    /// Check whether a file-backed source has been modified, truncated, or deleted on disk.
    pub fn check_stale(&self) -> (bool, Option<&'static str>) {
        match self {
            Self::File {
                path,
                size_bytes,
                modified_unix_ms,
                ..
            } => match fs::metadata(path) {
                Ok(meta) => {
                    let cur_mtime = meta
                        .modified()
                        .ok()
                        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                        .map(|d| d.as_millis() as u64);
                    if meta.len() != *size_bytes || cur_mtime != *modified_unix_ms {
                        (true, Some("modified"))
                    } else {
                        (false, None)
                    }
                }
                Err(_) => (true, Some("deleted")),
            },
            Self::Buffer { .. } => (false, None),
        }
    }

    pub fn info(&self) -> SourceInfo {
        let (stale, _) = self.check_stale();
        match self {
            Self::File {
                path,
                name,
                size_bytes,
                modified_unix_ms,
            } => SourceInfo {
                kind: "file".to_string(),
                name: name.clone(),
                path: Some(path.to_string_lossy().to_string()),
                size_bytes: *size_bytes,
                modified_unix_ms: *modified_unix_ms,
                stale,
            },
            Self::Buffer { name, path, bytes } => SourceInfo {
                kind: "buffer".to_string(),
                name: name.clone(),
                path: path.as_ref().map(|p| p.to_string_lossy().to_string()),
                size_bytes: bytes.len() as u64,
                modified_unix_ms: None,
                stale: false,
            },
        }
    }

    /// Re-read current disk metadata for `session.refresh`.
    pub fn refreshed(&self) -> Result<Self> {
        match self {
            Self::File { path, .. } => Self::from_spec(SourceSpec::File {
                path: path.to_string_lossy().to_string(),
            }),
            Self::Buffer { .. } => Ok(self.clone()),
        }
    }

    /// Read a line-paginated slice of raw text for `:Specio raw` without loading the whole file into Lua.
    pub fn read_raw_lines(
        &self,
        line_offset: usize,
        line_limit: usize,
        max_line_chars: usize,
    ) -> Result<(usize, Vec<RawLine>)> {
        let reader = self.open_reader()?;
        let mut buf_reader = BufReader::with_capacity(64 * 1024, reader);
        let mut raw_buf = Vec::new();
        let mut total_lines: usize = 0;
        let mut lines = Vec::with_capacity(line_limit.min(512));
        let end = line_offset.saturating_add(line_limit);

        loop {
            raw_buf.clear();
            let n = buf_reader
                .read_until(b'\n', &mut raw_buf)
                .map_err(|err| SpecioError::from_io(err, self.name()))?;
            if n == 0 {
                break;
            }
            if total_lines >= line_offset && total_lines < end {
                // Strip trailing LF / CRLF
                if raw_buf.ends_with(b"\n") {
                    raw_buf.pop();
                    if raw_buf.ends_with(b"\r") {
                        raw_buf.pop();
                    }
                }
                let lossy = String::from_utf8_lossy(&raw_buf);
                let (sanitized, truncated) =
                    crate::models::sanitize_single_line(&lossy, max_line_chars);
                lines.push(RawLine {
                    line_number: (total_lines + 1) as u64,
                    text: sanitized,
                    truncated,
                });
            }
            total_lines += 1;
        }

        Ok((total_lines, lines))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RawLine {
    pub line_number: u64,
    pub text: String,
    pub truncated: bool,
}
