//! The events waiting to be read. A queue with a soft limit: an engine's progress lines can be dropped
//! (the last one of a job stands for the earlier ones), anything else never is, so an `engine_done` or a
//! `files_changed` always reaches the caller.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::AtomicU64;
use std::sync::Mutex;

use serde_json::Value;

use crate::engine::CancelHandle;

/// Soft limit for unread events. Only progress is expendable.
pub(super) const EVENT_LIMIT: usize = 4096;

/// What the engine's threads and the file watcher share with the handle.
pub(super) struct Shared {
    pub(super) events: Mutex<VecDeque<Value>>,
    pub(super) jobs: Mutex<HashMap<u64, CancelHandle>>,
    pub(super) next_job: AtomicU64,
}

impl Shared {
    pub(super) fn push(&self, event: Value) {
        let mut q = self.events.lock().unwrap_or_else(|e| e.into_inner());
        let progress = event["type"] == "engine_progress";
        if progress {
            if let Some(i) = q.iter().rposition(|e| e["type"] == "engine_progress" && e["job"] == event["job"]) {
                q.remove(i);
            }
        }
        if q.len() >= EVENT_LIMIT {
            if let Some(i) = q.iter().position(|e| e["type"] == "engine_progress") {
                q.remove(i);
            } else if progress {
                return;
            }
        }
        q.push_back(event);
    }
}
