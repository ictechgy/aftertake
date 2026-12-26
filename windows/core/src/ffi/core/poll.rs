//! What the caller polls: the events (with a look at the project's files, the finished engine jobs and
//! what Link is owed) and the transport's numbers for a frame.

use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::link::project::slug_of;

use super::link_host::link_print;
use super::Core;

/// The project files a UI shows something of: a change to one of them is an event.
pub const WATCHED_FILES: [&str; 18] = [
    "project.json",
    "lyrics.json",
    "marks.json",
    "ai_marks.json",
    "candidates.json",
    "stems.json",
    "melody.json",
    "tempo.json",
    "master.json",
    "codec.json",
    "checkup.json",
    "suggestions.json",
    "donors.json",
    "midi/manifest.json",
    "beat.json",
    "beat_proposals.json",
    "session.json",
    "app.json",
];

/// The numbers a UI reads every frame.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Snapshot {
    pub seq: u64,
    pub time: f64,
    pub duration: f64,
    pub loop_start: f64,
    pub loop_end: f64,
    pub speed: f64,
    pub level_l: f64,
    pub level_r: f64,
    pub output_latency: f64,
    pub loaded_slots_mask: u32,
    pub active_slot: i32,
    pub playing: bool,
    pub hearing_removed: bool,
    pub looping: bool,
    pub loudness_match: bool,
    pub project_open: bool,
    pub sample_rate: u32,
    pub device_changes: u32,
}

impl Core {
    fn elapsed_us(&self) -> u64 {
        self.started.elapsed().as_micros().min(u128::from(u64::MAX)) as u64
    }

    pub(super) fn reset_file_poll_clock(&self) {
        self.last_file_poll_us.store(self.elapsed_us(), std::sync::atomic::Ordering::Relaxed);
    }

    fn file_poll_due(&self, interval_ms: u64) -> bool {
        let now_us = self.elapsed_us();
        let prev_us = self.last_file_poll_us.load(std::sync::atomic::Ordering::Relaxed);
        now_us.saturating_sub(prev_us) >= interval_ms.saturating_mul(1000)
    }

    /// The events since the last call, oldest first.
    ///
    /// The project's files are looked at here (no more often than `poll_ms`), not on a thread of the core's:
    /// which of them another process wrote since the last look. A file this handle wrote itself (`WriteJson`,
    /// or the song screen's own marks.json, app.json and session.json) is not reported: the one who wrote it
    /// knows. The song screen takes in what changed before the event is read (new fixes, AI markers, the
    /// engine's 완성본) and the `engine_done` of a command it asked for; the caller then reads `GetAppState`.
    pub fn poll_events(&self) -> Vec<Value> {
        let interval = self.config.poll_ms.unwrap_or(500);
        let mut polled_reserved: Option<(u64, Vec<(u64, Vec<String>)>)> = None;
        if interval > 0 && self.file_poll_due(interval) {
            let now_us = self.elapsed_us();
            let mut inner = self.lock();
            let session_gen = inner.session_gen;
            if let Some(s) = inner.session.as_mut().filter(|s| s.looked.elapsed() >= Duration::from_millis(interval)) {
                s.looked = Instant::now();
                self.last_file_poll_us.store(now_us, std::sync::atomic::Ordering::Relaxed);
                let changed: Vec<&str> = WATCHED_FILES.into_iter().filter(|name| s.files.changed(name)).collect();
                s.app.poll_files(&mut s.transport);
                s.app.write_session_if_needed(&s.transport);
                let r = Self::reserve_engine_requests(s, || self.next_job());
                s.absorb_own_writes();
                if !r.is_empty() {
                    polled_reserved = Some((session_gen, r));
                }
                if !changed.is_empty() {
                    self.shared.push(json!({"type": "files_changed", "dir": s.root.to_string_lossy(), "files": changed}));
                }
            } else if let Some(beat) = inner.beat.as_mut().filter(|b| b.looked.elapsed() >= Duration::from_millis(interval)) {
                beat.looked = Instant::now();
                self.last_file_poll_us.store(now_us, std::sync::atomic::Ordering::Relaxed);
                let changed: Vec<&str> = WATCHED_FILES.into_iter().filter(|name| beat.files.changed(name)).collect();
                if changed.contains(&"beat.json") {
                    beat.reload_from_disk();
                }
                if changed.contains(&"beat_proposals.json") {
                    if let Some(file) = beat.files.read::<crate::model::beat::BeatProposalsFile>("beat_proposals.json") {
                        beat.proposals = file;
                    }
                }
                if !changed.is_empty() {
                    self.shared.push(json!({"type": "files_changed", "dir": beat.root.to_string_lossy(), "files": changed}));
                }
            } else if inner.session.is_none() && inner.beat.is_none() {
                self.last_file_poll_us.store(now_us, std::sync::atomic::Ordering::Relaxed);
            }
        }
        {
            let mut inner = self.lock();
            let session_gen = inner.session_gen;
            if let Some(s) = inner.session.as_mut() {
                if s.app.has_deferred_renders() && s.last_deferred_retry.elapsed() >= Duration::from_millis(50) {
                    s.last_deferred_retry = Instant::now();
                    let recovered = s.app.retry_deferred_renders(&mut s.transport);
                    let r = Self::reserve_engine_requests(s, || self.next_job());
                    if recovered {
                        s.files.changed("marks.json");
                        s.app.write_session_if_needed(&s.transport);
                        self.shared.push(json!({"type": "files_changed", "dir": s.root.to_string_lossy(), "files": ["marks.json"]}));
                    }
                    s.absorb_own_writes();
                    if !r.is_empty() {
                        match polled_reserved.as_mut() {
                            Some((_, existing)) => existing.extend(r),
                            None => polled_reserved = Some((session_gen, r)),
                        }
                    }
                }
                if !s.app.pending_unarchive.is_empty() {
                    s.app.retry_pending_unarchives();
                    s.absorb_own_writes();
                }
            }
        }
        if let Some((generation, reserved)) = polled_reserved {
            self.spawn_reserved(generation, reserved);
        }
        let mut events: Vec<Value> = self.shared.events.lock().unwrap_or_else(|e| e.into_inner()).drain(..).collect();
        if let Some((generation, reserved)) = self.finish_engine_jobs(&mut events) {
            self.spawn_reserved(generation, reserved);
        }
        self.drain_detached_renders();
        self.retry_detached_unarchives();
        self.start_link_master();
        self.drain_app();
        self.sync_link();
        events
    }

    /// The phone is told when what it is shown of the open project changed (`broadcastChange` after the
    /// Mac app's `saveMarks`, `writeSettings`, `reloadCandidates`, …).
    pub(super) fn sync_link(&self) {
        let Some(server) = self.link_server() else { return };
        let changed = {
            let mut inner = self.lock();
            let Some(s) = inner.session.as_mut() else { return };
            if s.link_revision == Some(s.app.link_revision) { return; }
            s.link_revision = Some(s.app.link_revision);
            let print = link_print(&s.app);
            if print == s.link_print {
                None
            } else {
                s.link_print = print;
                Some(slug_of(&s.root))
            }
        };
        if let Some(slug) = changed {
            server.broadcast_change(Some(&slug));
        }
    }

    /// The transport as it is now. Follows the player first (the cursor while it plays; the moment it stops
    /// at the song's end, which is also an event).
    pub fn snapshot(&self) -> Snapshot {
        let mut inner = self.lock();
        inner.seq += 1;
        let seq = inner.seq;
        if let Some(beat) = inner.beat.as_ref() {
            if beat.take_output_failure() {
                self.shared.push(json!({"type": "output_error"}));
            }
            let state = beat.mixer.lock().unwrap_or_else(|e| e.into_inner()).snapshot();
            return Snapshot { seq, time: state.time, duration: state.duration, level_l: state.level_l, level_r: state.level_r,
                playing: state.is_playing, project_open: true, sample_rate: crate::beat::schedule::SAMPLE_RATE, ..Snapshot::default() };
        }
        let Some(s) = inner.session.as_mut() else { return Snapshot { seq, ..Snapshot::default() } };
        if s.player().take_output_failure() {
            self.shared.push(json!({"type": "output_error"}));
        }
        if s.transport.tick() {
            self.shared.push(json!({"type": "playing_changed", "playing": s.transport.is_playing(), "time": s.transport.cursor()}));
        }
        let t = &s.transport;
        let p = t.player();
        let levels = if t.is_playing() { t.levels_at(t.cursor()) } else { [0.0, 0.0] };
        let (loop_start, loop_end) = t.looping().then(|| t.loop_range()).flatten().unwrap_or((0.0, 0.0));
        Snapshot {
            seq,
            time: t.cursor(),
            duration: t.duration(),
            loop_start,
            loop_end,
            speed: f64::from(p.rate()),
            level_l: levels[0],
            level_r: levels[1],
            output_latency: p.output_latency(),
            loaded_slots_mask: t.loaded_slots_mask(),
            active_slot: t.active_slot() as i32,
            playing: t.is_playing(),
            hearing_removed: t.hearing_removed(),
            looping: t.looping(),
            loudness_match: t.loudness_match(),
            project_open: true,
            sample_rate: p.sample_rate() as u32,
            device_changes: p.device_changes() as u32,
        }
    }
}
