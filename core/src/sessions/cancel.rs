use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

/// Lightweight, thread-safe cancellation token usable across sync and async tasks.
#[derive(Debug, Clone, Default)]
pub struct CancelToken {
    cancelled: Arc<AtomicBool>,
}

impl CancelToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
    }

    #[inline]
    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Relaxed)
    }
}

/// Tracks active request cancellation tokens keyed by RPC request ID and optional session ID.
#[derive(Debug, Default)]
pub struct CancelRegistry {
    entries: Mutex<HashMap<u64, (Option<String>, CancelToken)>>,
}

impl CancelRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register(&self, request_id: u64, session_id: Option<String>) -> CancelToken {
        let token = CancelToken::new();
        let mut guard = self.entries.lock().expect("cancel registry lock poisoned");
        guard.insert(request_id, (session_id, token.clone()));
        token
    }

    pub fn unregister(&self, request_id: u64) {
        let mut guard = self.entries.lock().expect("cancel registry lock poisoned");
        guard.remove(&request_id);
    }

    pub fn cancel_request(&self, request_id: u64) -> bool {
        let guard = self.entries.lock().expect("cancel registry lock poisoned");
        if let Some((_, token)) = guard.get(&request_id) {
            token.cancel();
            true
        } else {
            false
        }
    }

    pub fn cancel_session(&self, session_id: &str) -> usize {
        let guard = self.entries.lock().expect("cancel registry lock poisoned");
        let mut count = 0;
        for (sid, token) in guard.values() {
            if sid.as_deref() == Some(session_id) {
                token.cancel();
                count += 1;
            }
        }
        count
    }

    pub fn cancel_all(&self) {
        let guard = self.entries.lock().expect("cancel registry lock poisoned");
        for (_, token) in guard.values() {
            token.cancel();
        }
    }
}
