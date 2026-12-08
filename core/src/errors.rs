use serde::{Deserialize, Serialize};
use serde_json::Value as JsonValue;
use thiserror::Error;

/// Structured error payload serialized over MessagePack-RPC.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ProtocolError {
    pub code: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<JsonValue>,
    pub retryable: bool,
}

#[derive(Debug, Error)]
pub enum SpecioError {
    #[error("invalid request: {0}")]
    InvalidRequest(String),

    #[error("method not found: {0}")]
    MethodNotFound(String),

    #[error("protocol version mismatch: client={client}, supported={min}..={max}")]
    ProtocolMismatch { client: u32, min: u32, max: u32 },

    #[error("not found: {0}")]
    NotFound(String),

    #[error("permission denied: {0}")]
    PermissionDenied(String),

    #[error("unsupported format: {0}")]
    UnsupportedFormat(String),

    #[error("parse error: {0}")]
    ParseError(String),

    #[error("invalid filter: {0}")]
    InvalidFilter(String),

    #[error("invalid regular expression: {0}")]
    InvalidRegex(String),

    #[error("out of range: {0}")]
    OutOfRange(String),

    #[error("resource limit exceeded: {0}")]
    ResourceLimit(String),

    #[error("operation cancelled")]
    Cancelled,

    #[error("session not found: {0}")]
    SessionNotFound(String),

    #[error("capability unsupported: {0}")]
    CapabilityUnsupported(String),

    #[error("internal error: {0}")]
    Internal(String),
}

impl SpecioError {
    pub fn from_io(err: std::io::Error, context: &str) -> Self {
        match err.kind() {
            std::io::ErrorKind::NotFound => Self::NotFound(format!("{context}: file not found")),
            std::io::ErrorKind::PermissionDenied => {
                Self::PermissionDenied(format!("{context}: permission denied"))
            }
            _ => Self::Internal(format!("{context}: {err}")),
        }
    }

    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidRequest(_) => "INVALID_REQUEST",
            Self::MethodNotFound(_) => "METHOD_NOT_FOUND",
            Self::ProtocolMismatch { .. } => "PROTOCOL_MISMATCH",
            Self::NotFound(_) => "NOT_FOUND",
            Self::PermissionDenied(_) => "PERMISSION_DENIED",
            Self::UnsupportedFormat(_) => "UNSUPPORTED_FORMAT",
            Self::ParseError(_) => "PARSE_ERROR",
            Self::InvalidFilter(_) => "INVALID_FILTER",
            Self::InvalidRegex(_) => "INVALID_REGEX",
            Self::OutOfRange(_) => "OUT_OF_RANGE",
            Self::ResourceLimit(_) => "RESOURCE_LIMIT",
            Self::Cancelled => "CANCELLED",
            Self::SessionNotFound(_) => "SESSION_NOT_FOUND",
            Self::CapabilityUnsupported(_) => "CAPABILITY_UNSUPPORTED",
            Self::Internal(_) => "INTERNAL_ERROR",
        }
    }

    pub fn to_protocol_error(&self) -> ProtocolError {
        let (details, retryable) = match self {
            Self::ProtocolMismatch { client, min, max } => (
                Some(serde_json::json!({
                    "client_version": client,
                    "min_supported_version": min,
                    "max_supported_version": max,
                })),
                false,
            ),
            Self::Cancelled => (None, true),
            Self::Internal(_) => (None, true),
            _ => (None, false),
        };

        ProtocolError {
            code: self.code().to_string(),
            message: self.to_string(),
            details,
            retryable,
        }
    }
}

pub type Result<T> = std::result::Result<T, SpecioError>;
