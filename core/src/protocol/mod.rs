pub mod dispatch;
pub mod types;

use std::io::{self, BufReader, Read, Write};
use std::sync::Arc;

use rmpv::Value;
use serde::de::DeserializeOwned;
use serde::Serialize;
use tokio::sync::mpsc;
use tracing::{debug, error, info, warn};

use crate::errors::{ProtocolError, Result, SpecioError};
use crate::protocol::dispatch::Dispatcher;
use crate::protocol::types::MAX_MESSAGE_BYTES;
use crate::sessions::SessionManager;

pub const MSG_REQUEST: u64 = 0;
pub const MSG_RESPONSE: u64 = 1;
pub const MSG_NOTIFICATION: u64 = 2;

/// Parsed incoming MessagePack-RPC frame.
#[derive(Debug, Clone)]
pub enum IncomingFrame {
    Request {
        id: u64,
        method: String,
        params: Value,
    },
    Notification {
        method: String,
        params: Value,
    },
}

/// Outbound pre-encoded MessagePack frame ready to write to stdout.
#[derive(Debug)]
pub struct OutboundFrame {
    pub bytes: Vec<u8>,
    pub shutdown_after_write: bool,
}

/// Handle used by handlers/operations to push async notifications (progress, diagnostics, etc.).
#[derive(Clone)]
pub struct NotificationSender {
    tx: mpsc::Sender<OutboundFrame>,
}

impl NotificationSender {
    pub fn new(tx: mpsc::Sender<OutboundFrame>) -> Self {
        Self { tx }
    }

    pub fn notify<T: Serialize>(&self, method: &str, params: &T) {
        match encode_notification(method, params) {
            Ok(bytes) => {
                // Non-blocking try_send ensures progress notifications never deadlock or backpressure core ops.
                let _ = self.tx.try_send(OutboundFrame {
                    bytes,
                    shutdown_after_write: false,
                });
            }
            Err(err) => {
                warn!(%method, error = %err, "failed to encode notification");
            }
        }
    }
}

/// Bounded `Read` wrapper enforcing `MAX_MESSAGE_BYTES` per individual RPC frame.
struct FrameLimitedReader<'a, R: Read> {
    inner: &'a mut R,
    remaining: usize,
    exceeded: bool,
}

impl<'a, R: Read> FrameLimitedReader<'a, R> {
    fn new(inner: &'a mut R, limit: usize) -> Self {
        Self {
            inner,
            remaining: limit,
            exceeded: false,
        }
    }
}

impl<'a, R: Read> Read for FrameLimitedReader<'a, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.remaining == 0 {
            self.exceeded = true;
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "message exceeds maximum allowed frame size",
            ));
        }
        let max_len = buf.len().min(self.remaining);
        let n = self.inner.read(&mut buf[..max_len])?;
        self.remaining -= n;
        Ok(n)
    }
}

/// Read and parse a single MessagePack-RPC frame from `reader`.
/// Returns `Ok(None)` on clean EOF.
pub fn read_frame<R: Read>(reader: &mut R) -> Result<Option<IncomingFrame>> {
    let mut limited = FrameLimitedReader::new(reader, MAX_MESSAGE_BYTES);
    let value = match rmpv::decode::read_value(&mut limited) {
        Ok(v) => v,
        Err(rmpv::decode::Error::InvalidMarkerRead(err))
            if err.kind() == io::ErrorKind::UnexpectedEof =>
        {
            return Ok(None);
        }
        Err(err) => {
            if limited.exceeded {
                return Err(SpecioError::ResourceLimit(format!(
                    "RPC frame exceeded maximum size of {MAX_MESSAGE_BYTES} bytes"
                )));
            }
            return Err(SpecioError::InvalidRequest(format!(
                "failed to decode MessagePack frame: {err}"
            )));
        }
    };

    parse_incoming_value(value).map(Some)
}

fn parse_incoming_value(value: Value) -> Result<IncomingFrame> {
    let items = match value {
        Value::Array(arr) => arr,
        _ => {
            return Err(SpecioError::InvalidRequest(
                "RPC frame must be a MessagePack array".to_string(),
            ))
        }
    };

    if items.is_empty() {
        return Err(SpecioError::InvalidRequest(
            "RPC frame array cannot be empty".to_string(),
        ));
    }

    let msg_type = items[0]
        .as_u64()
        .ok_or_else(|| SpecioError::InvalidRequest("RPC message type must be an integer".into()))?;

    match msg_type {
        MSG_REQUEST => {
            if items.len() != 4 {
                return Err(SpecioError::InvalidRequest(format!(
                    "RPC request frame must have 4 elements, got {}",
                    items.len()
                )));
            }
            let id = items[1]
                .as_u64()
                .ok_or_else(|| SpecioError::InvalidRequest("request id must be u64".into()))?;
            let method = items[2]
                .as_str()
                .ok_or_else(|| SpecioError::InvalidRequest("method name must be a string".into()))?
                .to_string();
            let params = extract_params(&items[3])?;
            Ok(IncomingFrame::Request { id, method, params })
        }
        MSG_NOTIFICATION => {
            if items.len() != 3 {
                return Err(SpecioError::InvalidRequest(format!(
                    "RPC notification frame must have 3 elements, got {}",
                    items.len()
                )));
            }
            let method = items[1]
                .as_str()
                .ok_or_else(|| SpecioError::InvalidRequest("method name must be a string".into()))?
                .to_string();
            let params = extract_params(&items[2])?;
            Ok(IncomingFrame::Notification { method, params })
        }
        other => Err(SpecioError::InvalidRequest(format!(
            "unsupported incoming RPC message type: {other}"
        ))),
    }
}

fn extract_params(raw: &Value) -> Result<Value> {
    match raw {
        Value::Array(arr) => {
            if arr.is_empty() {
                Ok(Value::Map(Vec::new()))
            } else if arr.len() == 1 {
                Ok(arr[0].clone())
            } else {
                Err(SpecioError::InvalidRequest(
                    "RPC params array must have 0 or 1 map element".to_string(),
                ))
            }
        }
        Value::Nil => Ok(Value::Map(Vec::new())),
        _ => Err(SpecioError::InvalidRequest(
            "RPC params field must be an array".to_string(),
        )),
    }
}

pub fn decode_params<T: DeserializeOwned>(value: Value) -> Result<T> {
    let mut buf = Vec::new();
    rmpv::encode::write_value(&mut buf, &value)
        .map_err(|err| SpecioError::InvalidRequest(format!("invalid parameters: {err}")))?;
    rmp_serde::from_slice(&buf)
        .map_err(|err| SpecioError::InvalidRequest(format!("invalid parameters: {err}")))
}

pub fn encode_request<T: Serialize>(id: u64, method: &str, params: &T) -> Result<Vec<u8>> {
    let payload = rmp_serde::to_vec_named(params)
        .map_err(|err| SpecioError::Internal(format!("failed to encode request params: {err}")))?;
    let mut out = Vec::with_capacity(payload.len() + method.len() + 16);
    write_array_header(&mut out, 4)?;
    write_u64(&mut out, MSG_REQUEST)?;
    write_u64(&mut out, id)?;
    write_str(&mut out, method)?;
    write_array_header(&mut out, 1)?;
    out.extend_from_slice(&payload);
    check_frame_size(out.len())?;
    Ok(out)
}

pub fn encode_response_ok<T: Serialize>(id: u64, result: &T) -> Result<Vec<u8>> {
    let payload = rmp_serde::to_vec_named(result)
        .map_err(|err| SpecioError::Internal(format!("failed to encode response: {err}")))?;
    let mut out = Vec::with_capacity(payload.len() + 16);
    write_array_header(&mut out, 4)?;
    write_u64(&mut out, MSG_RESPONSE)?;
    write_u64(&mut out, id)?;
    out.push(0xc0); // nil error
    out.extend_from_slice(&payload);
    check_frame_size(out.len())?;
    Ok(out)
}

pub fn encode_response_err(id: u64, err: &ProtocolError) -> Result<Vec<u8>> {
    let payload = rmp_serde::to_vec_named(err)
        .map_err(|e| SpecioError::Internal(format!("failed to encode error: {e}")))?;
    let mut out = Vec::with_capacity(payload.len() + 16);
    write_array_header(&mut out, 4)?;
    write_u64(&mut out, MSG_RESPONSE)?;
    write_u64(&mut out, id)?;
    out.extend_from_slice(&payload);
    out.push(0xc0); // nil result
    check_frame_size(out.len())?;
    Ok(out)
}

pub fn encode_notification<T: Serialize>(method: &str, params: &T) -> Result<Vec<u8>> {
    let payload = rmp_serde::to_vec_named(params)
        .map_err(|e| SpecioError::Internal(format!("failed to encode notification: {e}")))?;
    let mut out = Vec::with_capacity(payload.len() + method.len() + 16);
    write_array_header(&mut out, 3)?;
    write_u64(&mut out, MSG_NOTIFICATION)?;
    write_str(&mut out, method)?;
    write_array_header(&mut out, 1)?;
    out.extend_from_slice(&payload);
    check_frame_size(out.len())?;
    Ok(out)
}

fn check_frame_size(len: usize) -> Result<()> {
    if len > MAX_MESSAGE_BYTES {
        return Err(SpecioError::ResourceLimit(format!(
            "encoded RPC message ({len} bytes) exceeds maximum limit ({MAX_MESSAGE_BYTES} bytes)"
        )));
    }
    Ok(())
}

fn write_array_header(out: &mut Vec<u8>, len: u32) -> Result<()> {
    if len <= 15 {
        out.push(0x90 | (len as u8));
        Ok(())
    } else {
        Err(SpecioError::Internal(
            "unsupported array header length".into(),
        ))
    }
}

fn write_u64(out: &mut Vec<u8>, v: u64) -> Result<()> {
    rmpv::encode::write_value(out, &Value::from(v))
        .map_err(|e| SpecioError::Internal(format!("encode int failed: {e}")))
}

fn write_str(out: &mut Vec<u8>, s: &str) -> Result<()> {
    rmpv::encode::write_value(out, &Value::from(s))
        .map_err(|e| SpecioError::Internal(format!("encode str failed: {e}")))
}

/// Run the persistent MessagePack-RPC server over stdin and stdout until EOF or `core.shutdown`.
pub async fn serve_stdio() -> Result<()> {
    let sessions = Arc::new(SessionManager::new());
    let (out_tx, mut out_rx) = mpsc::channel::<OutboundFrame>(256);
    let (in_tx, mut in_rx) = mpsc::channel::<Result<IncomingFrame>>(128);
    let (shutdown_tx, mut shutdown_rx) = tokio::sync::watch::channel(false);

    let notifier = NotificationSender::new(out_tx.clone());
    let dispatcher = Arc::new(Dispatcher::new(sessions.clone(), notifier));

    // Dedicated blocking reader thread for stdin so partial MessagePack reads are never cancelled mid-frame.
    let reader_handle = std::thread::Builder::new()
        .name("specio-rpc-reader".into())
        .spawn(move || {
            let stdin = io::stdin();
            let mut reader = BufReader::with_capacity(64 * 1024, stdin.lock());
            loop {
                match read_frame(&mut reader) {
                    Ok(Some(frame)) => {
                        if in_tx.blocking_send(Ok(frame)).is_err() {
                            break;
                        }
                    }
                    Ok(None) => {
                        debug!("stdin EOF received");
                        break;
                    }
                    Err(err) => {
                        let is_limit = matches!(err, SpecioError::ResourceLimit(_));
                        let _ = in_tx.blocking_send(Err(err));
                        if is_limit {
                            // Stream desynchronized after oversized frame; terminate safely.
                            break;
                        }
                    }
                }
            }
        })
        .map_err(|e| SpecioError::Internal(format!("failed to spawn stdin reader: {e}")))?;

    // Dedicated blocking writer task for stdout so frames are written atomically and flushed promptly.
    let writer_handle = tokio::task::spawn_blocking(move || {
        let stdout = io::stdout();
        let mut lock = stdout.lock();
        while let Some(frame) = out_rx.blocking_recv() {
            if let Err(err) = lock.write_all(&frame.bytes).and_then(|_| lock.flush()) {
                debug!(error = %err, "stdout write failed (client disconnected)");
                break;
            }
            if frame.shutdown_after_write {
                debug!("shutdown frame flushed to stdout");
                break;
            }
        }
    });

    info!("specio-core RPC server ready");

    loop {
        tokio::select! {
            biased;
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    debug!("shutdown signal received by server loop");
                    break;
                }
            }
            maybe_item = in_rx.recv() => {
                let Some(item) = maybe_item else {
                    debug!("input channel closed");
                    break;
                };
                match item {
                    Ok(IncomingFrame::Request { id, method, params }) => {
                        let disp = dispatcher.clone();
                        let tx = out_tx.clone();
                        let shutdown = shutdown_tx.clone();
                        tokio::spawn(async move {
                            let is_shutdown = method == "core.shutdown";
                            let frame_bytes = match disp.handle_request(id, &method, params).await {
                                Ok(bytes) => bytes,
                                Err(err) => {
                                    let proto_err = err.to_protocol_error();
                                    encode_response_err(id, &proto_err).unwrap_or_default()
                                }
                            };
                            if !frame_bytes.is_empty() {
                                let _ = tx.send(OutboundFrame {
                                    bytes: frame_bytes,
                                    shutdown_after_write: is_shutdown,
                                }).await;
                            }
                            if is_shutdown {
                                let _ = shutdown.send(true);
                            }
                        });
                    }
                    Ok(IncomingFrame::Notification { method, params }) => {
                        let disp = dispatcher.clone();
                        tokio::spawn(async move {
                            disp.handle_notification(&method, params).await;
                        });
                    }
                    Err(err) => {
                        error!(error = %err, "malformed incoming RPC frame");
                        break;
                    }
                }
            }
        }
    }

    sessions.cancel_all();
    drop(out_tx);
    let _ = writer_handle.await;
    drop(reader_handle);
    info!("specio-core RPC server stopped cleanly");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::types::{HandshakeParams, PROTOCOL_VERSION};
    use std::io::Cursor;

    #[test]
    fn roundtrip_request_and_response() {
        let req_bytes = encode_request(
            42,
            "core.handshake",
            &HandshakeParams {
                protocol_version: PROTOCOL_VERSION,
                client_name: Some("test".into()),
                client_version: Some("0.1.0".into()),
            },
        )
        .expect("encode request");

        let mut cursor = Cursor::new(req_bytes);
        let frame = read_frame(&mut cursor).expect("read frame").expect("some");
        match frame {
            IncomingFrame::Request { id, method, params } => {
                assert_eq!(id, 42);
                assert_eq!(method, "core.handshake");
                let parsed: HandshakeParams = decode_params(params).expect("decode params");
                assert_eq!(parsed.protocol_version, PROTOCOL_VERSION);
                assert_eq!(parsed.client_name.as_deref(), Some("test"));
            }
            _ => panic!("expected request frame"),
        }

        // Clean EOF returns None
        assert!(read_frame(&mut cursor).expect("eof").is_none());
    }

    #[test]
    fn rejects_oversized_incoming_frame() {
        // Craft a raw MessagePack bin32 header claiming MAX_MESSAGE_BYTES + 100 bytes
        let oversized_len = (MAX_MESSAGE_BYTES + 100) as u32;
        let mut data = Vec::with_capacity(MAX_MESSAGE_BYTES + 128);
        data.push(0xc6); // bin32 marker
        data.extend_from_slice(&oversized_len.to_be_bytes());
        data.resize(data.len() + MAX_MESSAGE_BYTES + 100, b'A');

        let mut cursor = Cursor::new(data);
        let err = read_frame(&mut cursor).expect_err("must reject oversized frame");
        assert_eq!(err.code(), "RESOURCE_LIMIT");
    }

    #[test]
    fn rejects_invalid_frame_shape() {
        let bad = rmp_serde::to_vec(&"not-an-array").unwrap();
        let mut cursor = Cursor::new(bad);
        let err = read_frame(&mut cursor).expect_err("must reject non-array");
        assert_eq!(err.code(), "INVALID_REQUEST");
    }

    #[test]
    fn decodes_enum_bearing_rpc_params_from_string_variants() {
        use crate::operations::filter::{FilterOp, LogicalCombinator};
        use crate::protocol::types::TableSetFiltersParams;

        let raw = Value::Map(vec![
            (Value::from("session_id"), Value::from("s-1")),
            (Value::from("combinator"), Value::from("or")),
            (
                Value::from("filters"),
                Value::Array(vec![Value::Map(vec![
                    (Value::from("column"), Value::from(2)),
                    (Value::from("op"), Value::from("gte")),
                    (Value::from("value"), Value::from("45")),
                ])]),
            ),
        ]);
        let decoded: TableSetFiltersParams = decode_params(raw).expect("decode enum params");
        assert_eq!(decoded.combinator, LogicalCombinator::Or);
        assert_eq!(decoded.filters.len(), 1);
        assert_eq!(decoded.filters[0].op, FilterOp::Gte);
    }
}
