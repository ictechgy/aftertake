//! What a handle holds behind its lock: the open song (`Session`) or beat, the engine, and who may write
//! a project's files while Link is serving it.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock, Weak};
use std::time::Instant;

use serde_json::{json, Value};

use crate::analysis::{Peaks, Spectrogram};
use crate::app::SongApp;
use crate::audio::transport::Transport;
use crate::audio::{Pcm, Player, SLOT_COUNT};
use crate::beat::app::BeatApp;
use crate::engine::Engine;
use crate::error::{CoreError, Result};
use crate::files::names::refuse_relative;
use crate::files::ProjectFiles;
use crate::model::{Mark, ProjectMeta};

use super::invalid;
use super::jobs::AppJob;

/// The files the song screen writes itself: its own writes are not `files_changed` events.
const APP_WRITES: [&str; 3] = ["marks.json", "app.json", "session.json"];

pub(super) struct Session {
    pub(super) root: PathBuf,
    pub(super) files: ProjectFiles,
    pub(super) meta: ProjectMeta,
    pub(super) transport: Transport,
    /// when the project's files were last looked at
    pub(super) looked: Instant,
    pub(super) last_deferred_retry: Instant,
    pub(super) peaks: HashMap<usize, (Pcm, Arc<Peaks>)>,
    pub(super) spectrograms: HashMap<usize, (Pcm, Arc<Spectrogram>)>,
    /// the song screen: markers, fixes, folds, undo (`AppModel` on the Mac)
    pub(super) app: SongApp,
    pub(super) app_jobs: HashMap<u64, AppJob>,
    pub(super) retake: Option<crate::app::retake::RetakeSession>,
    /// what the phone was last told of this project ([`super::link_host::link_print`]): a change is a `changed` event
    pub(super) link_print: u64,
    pub(super) link_revision: Option<u64>,
}

impl Session {
    /// The song screen's own writes, taken as seen: a file it holds as it is on disk was written (or read)
    /// by it, so it is not news to the caller.
    pub(super) fn absorb_own_writes(&mut self) {
        let Some(app_files) = self.app.files() else { return };
        for name in APP_WRITES {
            if app_files.seen(name).is_some() && app_files.seen(name) == self.files.stamp(name) {
                self.files.changed(name);
            }
        }
    }

    pub(super) fn player(&self) -> &Arc<Player> {
        self.transport.player()
    }

    pub(super) fn slot(&self, slot: usize) -> Result<Pcm> {
        if slot >= SLOT_COUNT {
            return Err(invalid(format!("slot {slot} (there are {SLOT_COUNT})")));
        }
        self.player().source(slot).ok_or_else(|| invalid(format!("slot {slot} has no audio")))
    }

    /// A project file by its name, kept inside the project.
    pub(super) fn path(&self, name: &str) -> Result<PathBuf> {
        match refuse_relative(name) {
            Some(why) => Err(CoreError::InvalidName { name: name.to_string(), why }),
            None => Ok(self.files.path(name)),
        }
    }

    pub(super) fn state(&self) -> Value {
        let t = &self.transport;
        let p = self.player();
        json!({
            "project": {"dir": self.root.to_string_lossy(), "title": self.meta.title, "slug": self.meta.slug, "sample_rate": self.meta.sample_rate, "channels": self.meta.channels, "duration": self.meta.duration},
            "playing": t.is_playing(),
            "time": t.cursor(),
            "duration": t.duration(),
            "active_slot": t.active_slot(),
            "hearing_removed": t.hearing_removed(),
            "looping": t.looping(),
            "loop": t.looping().then(|| t.loop_range()).flatten().map(|(a, b)| [a, b]),
            "selection": t.selection().map(|(a, b)| [a, b]),
            "loudness_match": t.loudness_match(),
            "gains": t.applied_gains().to_vec(),
            "speed": p.rate(),
            "band": p.soloed_band().map(|(a, b)| [a, b]),
            "loaded_slots": (0..SLOT_COUNT).filter(|s| t.loaded_slots_mask() & (1 << s) != 0).collect::<Vec<_>>(),
            "output": p.output_format().map(|f| json!({"sample_rate": f.sample_rate, "channels": f.channels})),
            "output_latency": p.output_latency(),
            "output_error": p.output_error(),
            "playhead_offset_ms": p.playhead_offset_ms(),
        })
    }
}

/// Render work detached when a song closes or switches while a render is active or queued.
pub(super) struct DetachedRenderQueue {
    pub(super) root: PathBuf,
    pub(super) active_job: Option<u64>,
    pub(super) active_mark_id: Option<String>,
    pub(super) active_archive_token: Option<String>,
    pub(super) pending_marks: VecDeque<(String, Option<Mark>, Option<String>)>,
    pub(super) blocked_marks: bool,
    pub(super) last_retry: Instant,
}

pub(super) struct Inner {
    // Advanced under the same lock as the session replacement, even for a reopen of the same path.
    pub(super) session_gen: u64,
    pub(super) session: Option<Session>,
    pub(super) beat: Option<BeatApp>,
    pub(super) engine: Option<Engine>,
    pub(super) seq: u64,
    pub(super) detached_renders: Vec<DetachedRenderQueue>,
    pub(super) pending_unarchive: Vec<(PathBuf, String, Option<String>)>,
}

/// Lock order: transition, project writer, then Inner. Never wait for a writer while
/// holding Inner. Different closed projects can still process batches concurrently.
#[derive(Default)]
pub(super) struct ProjectAccess {
    pub(super) transition: RwLock<()>,
    writers: Mutex<HashMap<PathBuf, Weak<Mutex<()>>>>,
}

impl ProjectAccess {
    pub(super) fn writer(&self, dir: &Path) -> Arc<Mutex<()>> {
        let mut writers = self.writers.lock().unwrap_or_else(|e| e.into_inner());
        writers.retain(|_, lock| lock.strong_count() != 0);
        if let Some(lock) = writers.get(dir).and_then(Weak::upgrade) { return lock; }
        let lock = Arc::new(Mutex::new(()));
        writers.insert(dir.to_path_buf(), Arc::downgrade(&lock));
        lock
    }
}
