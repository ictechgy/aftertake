//! Engine commands as jobs: their numbers, their threads, and which of them the song screen is waiting
//! for. A job of the screen's is taken out of its list by its `engine_done`; a retake commit is kept on
//! the handle, so it outlives `RetakeClose` and a switch to another project, and its staged WAV is removed
//! wherever it ends.

use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::app::EngineRequest;
use crate::engine::{CancelHandle, Engine, EngineCommand, EngineJob};
use crate::error::{CoreError, Result};
use crate::files::Host;

use super::inner::{DetachedRenderQueue, Inner, Session};
use super::{error_value, invalid, Core};

/// An engine command the song screen asked for, waiting for its `engine_done`.
#[derive(Debug, Clone)]
pub(super) enum AppJob {
    Render { mark_id: String, archive_token: Option<String> },
    Checkup,
    Beats,
    Similar { mark_id: String },
    Donors { mark_id: String },
    /// 로컬 스템 분리 (engine `stems-local`)
    Stems,
    /// 이전 스템 되돌리기 (engine `stems-restore`)
    StemsRestore,
    /// 외부 스템 가져오기 (engine `import --attach-to --stems-only`)
    StemsImport,
    /// 직접 다시 부르기 (engine `add-candidate`)
    Retake { mark_id: String, staged_wav: PathBuf },
    /// 완성본 (engine `master`), from the desktop or Link
    Master,
}

/// The most rounds of reading audio one command makes (a slot read can ask for another).
const LOAD_ROUNDS: usize = 16;

impl Core {
    // Undo the reservation on launch failure. A completed child can be polled immediately.
    pub(super) fn spawn_registered(&self, _generation: u64, id: u64, args: Vec<String>) -> Result<Value> {
        self.spawn_engine(id, args, None, None).inspect_err(|err| {
            let mut inner = self.lock();
            let removed = inner.session.as_mut().and_then(|s| {
                s.app_jobs.remove(&id).map(|job| {
                    Self::app_job_done(s, &job, false, false, &err.to_string());
                    s.absorb_own_writes();
                })
            });
            if removed.is_none() {
                for q in &mut inner.detached_renders {
                    if q.active_job == Some(id) {
                        q.active_job = None;
                        q.active_mark_id = None;
                        q.active_archive_token = None;
                        break;
                    }
                }
                inner.detached_renders.retain(|q| q.active_job.is_some() || !q.pending_marks.is_empty());
            }
        })
    }

    pub(super) fn drain_loads(&self) {
        for _ in 0..LOAD_ROUNDS {
            let Ok((generation, loads)) = self.begin_load(|s| Ok(s.app.take_loads())) else { return };
            if loads.is_empty() {
                break;
            }
            for load in loads {
                let wanted = self.with_current(generation, |s| Ok(s.app.wants_load(load.slot, &load.file))).unwrap_or(false);
                if !wanted {
                    continue;
                }
                let read = self.read_audio(generation, &load.file, load.raw.map(|r| r.0), load.raw.map(|r| r.1));
                let mut inner = self.lock();
                if inner.session_gen != generation { return; }
                let Some(s) = inner.session.as_mut() else { return };
                match read {
                    // a newer ask for the slot meanwhile: this audio is not what it wants now
                    Ok(pcm) if s.app.wants_load(load.slot, &load.file) => {
                        s.player().set_source(load.slot, Some(pcm));
                        s.peaks.remove(&load.slot);
                        s.spectrograms.remove(&load.slot);
                        s.transport.selection_changed();
                        s.app.slot_loaded(load.slot, &load.file, &mut s.transport);
                    }
                    Ok(_) => {}
                    Err(_) => s.app.slot_failed(load.slot, &load.file, &mut s.transport),
                }
                s.absorb_own_writes();
            }
        }
    }

    pub(super) fn reserve_engine_requests(s: &mut Session, mut next_job: impl FnMut() -> u64) -> Vec<(u64, Vec<String>)> {
        let requests = s.app.take_engine_requests();
        if requests.is_empty() {
            return Vec::new();
        }
        let mut reserved = Vec::with_capacity(requests.len());
        for request in requests {
            let (args, job) = match request {
                EngineRequest::Render { mark_id, args } => {
                    let archive_token = s.app.rendering_archive_token.take().flatten();
                    (args, AppJob::Render { mark_id, archive_token })
                }
                EngineRequest::Checkup { args } => (args, AppJob::Checkup),
                EngineRequest::Beats { args } => (args, AppJob::Beats),
                EngineRequest::Similar { mark_id, args } => (args, AppJob::Similar { mark_id }),
                EngineRequest::Donors { mark_id, args } => (args, AppJob::Donors { mark_id }),
                EngineRequest::Stems { args } => (args, AppJob::Stems),
                EngineRequest::StemsRestore { args } => (args, AppJob::StemsRestore),
                EngineRequest::StemsImport { args } => (args, AppJob::StemsImport),
            };
            let id = next_job();
            s.app_jobs.insert(id, job);
            reserved.push((id, args));
        }
        s.absorb_own_writes();
        reserved
    }

    pub(super) fn spawn_reserved_detailed(&self, generation: u64, reserved: Vec<(u64, Vec<String>)>) -> (Vec<u64>, Vec<CoreError>) {
        let mut started = Vec::new();
        let mut errors = Vec::new();
        for (id, args) in reserved {
            match self.spawn_registered(generation, id, args) {
                Ok(_) => started.push(id),
                Err(err) => errors.push(err),
            }
        }
        (started, errors)
    }

    pub(super) fn spawn_reserved(&self, generation: u64, reserved: Vec<(u64, Vec<String>)>) -> Vec<u64> {
        self.spawn_reserved_detailed(generation, reserved).0
    }

    /// What the song screen asked for meanwhile: reserve pending engine commands before reading
    /// audio into slots so close/switch/concurrent commands never observe an unreserved follow-up.
    pub(super) fn drain_app(&self) -> Vec<u64> {
        if self.shutting_down.load(Ordering::SeqCst) {
            return Vec::new();
        }
        let mut started = Vec::new();
        if let Ok((generation, reserved)) = self.begin_load(|s| Ok(Self::reserve_engine_requests(s, || self.next_job()))) {
            started.extend(self.spawn_reserved(generation, reserved));
        }
        self.drain_loads();
        if let Ok((generation, reserved)) = self.begin_load(|s| Ok(Self::reserve_engine_requests(s, || self.next_job()))) {
            started.extend(self.spawn_reserved(generation, reserved));
        }
        started
    }

    pub(super) fn detach_render_state(
        inner: &mut Inner,
        root: &Path,
        active_render: Option<(u64, String, Option<String>)>,
        queued: Vec<(String, Option<crate::model::Mark>, Option<String>)>,
    ) {
        if active_render.is_none() && queued.is_empty() {
            return;
        }
        if let Some(q) = inner.detached_renders.iter_mut().find(|q| q.root == root) {
            if let Some((job_id, mark_id, archive_token)) = active_render {
                q.active_job = Some(job_id);
                q.active_mark_id = Some(mark_id);
                q.active_archive_token = archive_token;
            }
            for (mark_id, snap, tok) in queued {
                if let Some(existing) = q.pending_marks.iter_mut().find(|(x, _, _)| x == &mark_id) {
                    if snap.is_some() {
                        existing.1 = snap;
                        existing.2 = tok;
                    }
                } else {
                    q.pending_marks.push_back((mark_id, snap, tok));
                }
            }
        } else {
            let (active_job, active_mark_id, active_archive_token) = match active_render {
                Some((job_id, mark_id, archive_token)) => (Some(job_id), Some(mark_id), archive_token),
                None => (None, None, None),
            };
            inner.detached_renders.push(DetachedRenderQueue {
                root: root.to_path_buf(),
                active_job,
                active_mark_id,
                active_archive_token,
                pending_marks: queued.into_iter().collect(),
                blocked_marks: false,
                last_retry: Instant::now() - Duration::from_secs(1),
            });
        }
    }

    pub(super) fn drain_detached_renders(&self) {
        if self.shutting_down.load(Ordering::SeqCst) {
            return;
        }
        let mut checked_roots: Vec<PathBuf> = Vec::new();
        loop {
            if self.shutting_down.load(Ordering::SeqCst) {
                break;
            }
            let candidate = {
                let mut inner = self.lock();
                inner.detached_renders.retain(|q| q.active_job.is_some() || !q.pending_marks.is_empty());
                let Some(q) = inner.detached_renders.iter().find(|q| {
                    q.active_job.is_none()
                        && !q.pending_marks.is_empty()
                        && !checked_roots.iter().any(|r| r == &q.root)
                        && (!q.blocked_marks || q.last_retry.elapsed() >= Duration::from_millis(50))
                }) else {
                    break;
                };
                let Some((mark_id, expected_snap, expected_tok)) = q.pending_marks.front().cloned() else {
                    continue;
                };
                (q.root.clone(), mark_id, expected_snap, expected_tok)
            };
            let (root, mark_id, expected_snap, expected_tok) = candidate;
            if !root.exists() {
                let mut inner = self.lock();
                inner.detached_renders.retain(|q| q.root != root || q.active_job.is_some());
                continue;
            }
            let check = crate::files::ProjectFiles::new(&root).read_checked::<crate::model::MarksFile>("marks.json");
            let next = {
                let mut inner = self.lock();
                let Some(q) = inner.detached_renders.iter_mut().find(|q| q.root == root && q.active_job.is_none()) else {
                    continue;
                };
                match check {
                    Err(_) => {
                        q.blocked_marks = true;
                        q.last_retry = Instant::now();
                        checked_roots.push(root);
                        None
                    }
                    Ok(None) => {
                        if q.blocked_marks {
                            q.last_retry = Instant::now();
                            checked_roots.push(root);
                        } else {
                            q.pending_marks.clear();
                        }
                        None
                    }
                    Ok(Some(file)) => {
                        q.blocked_marks = false;
                        let matches: Vec<&crate::model::Mark> =
                            file.marks.iter().filter(|m| m.id == mark_id).collect();
                        let still_valid = matches.len() == 1
                            && expected_snap
                                .as_ref()
                                .is_none_or(|exp| crate::app::marks::same_render_input(matches[0], exp));
                        if !still_valid {
                            q.pending_marks.retain(|(x, _, _)| x != &mark_id);
                            None
                        } else if q.pending_marks.front().map(|(x, _, _)| x.as_str()) == Some(mark_id.as_str()) {
                            let (popped, popped_snap, popped_tok) = q.pending_marks.pop_front().expect("checked front");
                            let expect_json = crate::app::marks::render_expectation_json(
                                popped_snap.as_ref().unwrap_or(matches[0]),
                            );
                            let id = self.next_job();
                            q.active_job = Some(id);
                            q.active_mark_id = Some(popped.clone());
                            q.active_archive_token = popped_tok.or(expected_tok);
                            Some((id, root, popped, expect_json))
                        } else {
                            None
                        }
                    }
                }
            };
            let Some((id, root, mark_id, expect_json)) = next else {
                continue;
            };
            let args = vec![
                "render".into(),
                root.to_string_lossy().into_owned(),
                mark_id,
                "--expect-mark".into(),
                expect_json,
            ];
            if self.spawn_engine(id, args, None, None).is_err() {
                let mut inner = self.lock();
                for q in &mut inner.detached_renders {
                    if q.active_job == Some(id) {
                        q.active_job = None;
                        q.active_mark_id = None;
                        q.active_archive_token = None;
                        break;
                    }
                }
                inner.detached_renders.retain(|q| q.active_job.is_some() || !q.pending_marks.is_empty());
            }
        }
    }

    pub(super) fn retry_detached_unarchives(&self) {
        let pending = {
            let inner = self.lock();
            if inner.pending_unarchive.is_empty() {
                return;
            }
            inner.pending_unarchive.clone()
        };
        let mut cleared = Vec::new();
        for (root, cid, expected_token) in pending {
            if crate::app::file_tx::unarchive_candidate_on_disk_if_token(&root, &cid, expected_token.as_deref()).is_ok() {
                cleared.push((root, cid));
            }
        }
        if !cleared.is_empty() {
            let mut inner = self.lock();
            inner
                .pending_unarchive
                .retain(|(r, c, _)| !cleared.iter().any(|(sr, sc)| sr == r && sc == c));
        }
    }

    fn app_job_done(s: &mut Session, job: &AppJob, ok: bool, cancelled: bool, output: &str) {
        match job {
            AppJob::Render { mark_id, .. } => s.app.render_finished(mark_id, ok, output, &mut s.transport),
            AppJob::Checkup => s.app.checkup_finished(ok, cancelled, output, &mut s.transport),
            AppJob::Beats => s.app.beats_finished(ok, cancelled, output, &mut s.transport),
            AppJob::Similar { mark_id } => s.app.similar_finished(mark_id, ok, cancelled, output),
            AppJob::Donors { mark_id } => s.app.donors_finished(mark_id, ok, cancelled, output),
            AppJob::Stems => s.app.stems_finished(ok, cancelled, output, &mut s.transport),
            AppJob::StemsRestore => s.app.stems_restore_finished(ok, output, &mut s.transport),
            AppJob::StemsImport => s.app.stems_import_finished(ok, cancelled, output, &mut s.transport),
            AppJob::Retake { mark_id, staged_wav } => {
                let _ = std::fs::remove_file(staged_wav);
                s.app.retake_finished(mark_id, ok, output, &mut s.transport);
            }
            AppJob::Master => {
                s.app.say_key(if cancelled {
                    "완성본 만들기를 취소했어요"
                } else if ok {
                    "완성본을 만들었어요"
                } else {
                    "완성본을 만들지 못했어요"
                });
                if !cancelled {
                    s.app.poll_files(&mut s.transport);
                }
            }
        }
    }

    /// An `engine_done` of a command the song screen asked for: the screen takes its result, and the event
    /// says which it was.
    fn take_app_job(s: &mut Session, event: &mut Value) {
        if event["type"] != "engine_done" {
            return;
        }
        let Some(job) = event["job"].as_u64().and_then(|id| s.app_jobs.remove(&id)) else { return };
        let ok = event["ok"].as_bool().unwrap_or(false);
        let cancelled = event["error"]["code"] == "engine_cancelled";
        let output = if ok { event["stdout"].as_str().unwrap_or("").to_string() } else { event["error"]["message"].as_str().unwrap_or("").to_string() };
        Self::app_job_done(s, &job, ok, cancelled, &output);
        if let Some(map) = event.as_object_mut() {
            match &job {
                AppJob::Render { mark_id, .. } => {
                    map.insert("app".into(), json!("render"));
                    map.insert("mark_id".into(), json!(mark_id));
                }
                AppJob::Checkup => {
                    map.insert("app".into(), json!("checkup"));
                }
                AppJob::Beats => {
                    map.insert("app".into(), json!("beats"));
                }
                AppJob::Similar { mark_id } => {
                    map.insert("app".into(), json!("similar"));
                    map.insert("mark_id".into(), json!(mark_id));
                }
                AppJob::Donors { mark_id } => {
                    map.insert("app".into(), json!("donors"));
                    map.insert("mark_id".into(), json!(mark_id));
                }
                AppJob::Stems => {
                    map.insert("app".into(), json!("stems"));
                }
                AppJob::StemsRestore => {
                    map.insert("app".into(), json!("stems_restore"));
                }
                AppJob::StemsImport => {
                    map.insert("app".into(), json!("stems_import"));
                }
                AppJob::Retake { mark_id, .. } => {
                    map.insert("app".into(), json!("retake"));
                    map.insert("mark_id".into(), json!(mark_id));
                }
                AppJob::Master => {
                    map.insert("app".into(), json!("master"));
                }
            }
        }
    }

    /// The `engine_done` events just drained, matched with their jobs: a retake commit goes back to the
    /// song screen it came from when that song is still open (otherwise only its staged WAV is removed and
    /// the event says what it was), then the screen takes each result. Any follow-up engine requests
    /// queued by completion handlers are reserved inside the same lock section before returning.
    pub(super) fn finish_engine_jobs(&self, events: &mut [Value]) -> Option<super::ReservedBatch> {
        if !events.iter().any(|e| e["type"] == "engine_done") {
            return None;
        }
        // Phase 1: identify successful render completions and unarchive on disk with their
        // captured archive tokens BEFORE `render_finished` reloads candidates and fills slots.
        let post_render_unarchives: Vec<(usize, PathBuf, String, Option<String>)> = {
            let inner = self.lock();
            let mut out = Vec::new();
            for (idx, event) in events
                .iter()
                .enumerate()
                .filter(|(_, e)| e["type"] == "engine_done" && e["ok"].as_bool() == Some(true))
            {
                let Some(id) = event["job"].as_u64() else { continue };
                if let Some(s) = inner.session.as_ref() {
                    if let Some(AppJob::Render { mark_id, archive_token }) = s.app_jobs.get(&id) {
                        out.push((idx, s.root.clone(), format!("cards-{mark_id}"), archive_token.clone()));
                        continue;
                    }
                }
                if let Some(q) = inner.detached_renders.iter().find(|q| q.active_job == Some(id)) {
                    if let Some(mark_id) = q.active_mark_id.as_deref() {
                        out.push((idx, q.root.clone(), format!("cards-{mark_id}"), q.active_archive_token.clone()));
                    }
                }
            }
            out
        };
        let mut unarchive_outcomes = Vec::with_capacity(post_render_unarchives.len());
        for (idx, root, cid, expected_token) in post_render_unarchives {
            let res = crate::app::file_tx::unarchive_candidate_on_disk_if_token(
                &root,
                &cid,
                expected_token.as_deref(),
            );
            unarchive_outcomes.push((idx, root, cid, expected_token, res));
        }
        let mut inner = self.lock();
        for (idx, root, cid, expected_token, res) in unarchive_outcomes {
            match res {
                Ok(updated) => {
                    inner.pending_unarchive.retain(|(r, c, _)| !(r == &root && c == &cid));
                    if let Some(s) = inner.session.as_mut().filter(|s| s.root == root) {
                        s.app.pending_unarchive.remove(&cid);
                        if updated.is_some() {
                            s.app.reload("app.json", &mut s.transport);
                            s.absorb_own_writes();
                        }
                    }
                }
                Err(e) => {
                    events[idx]["unarchive_error"] = error_value(&e);
                    if let Some(s) = inner.session.as_mut().filter(|s| s.root == root) {
                        s.app.pending_unarchive.insert(cid, expected_token);
                    } else if let Some(existing) =
                        inner.pending_unarchive.iter_mut().find(|(r, c, _)| r == &root && c == &cid)
                    {
                        existing.2 = expected_token;
                    } else {
                        inner.pending_unarchive.push((root, cid, expected_token));
                    }
                }
            }
        }
        let mut stale_wavs: Vec<PathBuf> = Vec::new();
        // Strict lock order: inner -> retake_jobs; unlink staged WAVs after both guards drop.
        {
            let mut jobs = self.retake_jobs.lock().unwrap_or_else(|e| e.into_inner());
            for event in events.iter_mut().filter(|e| e["type"] == "engine_done") {
                if let Some(id) = event["job"].as_u64() {
                    if let Some((root, job)) = jobs.remove(&id) {
                        if let Some(s) = inner.session.as_mut().filter(|s| s.root == root) {
                            s.app_jobs.insert(id, job);
                        } else if let AppJob::Retake { mark_id, staged_wav } = job {
                            stale_wavs.push(staged_wav);
                            event["app"] = json!("retake");
                            event["mark_id"] = json!(mark_id);
                        }
                    }
                }
            }
        }
        for event in events.iter_mut().filter(|e| e["type"] == "engine_done") {
            let mut matched_session = false;
            if let Some(s) = inner.session.as_mut() {
                matched_session = event["job"].as_u64().is_some_and(|id| s.app_jobs.contains_key(&id));
                Self::take_app_job(s, event);
            }
            if !matched_session {
                if let Some(id) = event["job"].as_u64() {
                    for q in &mut inner.detached_renders {
                        if q.active_job == Some(id) {
                            q.active_job = None;
                            q.active_archive_token = None;
                            if let Some(mark_id) = q.active_mark_id.take() {
                                event["app"] = json!("render");
                                event["mark_id"] = json!(mark_id);
                            }
                            break;
                        }
                    }
                }
            }
        }
        inner.detached_renders.retain(|q| q.active_job.is_some() || !q.pending_marks.is_empty());
        let session_gen = inner.session_gen;
        let reserved = inner.session.as_mut().and_then(|s| {
            let r = Self::reserve_engine_requests(s, || self.next_job());
            s.absorb_own_writes();
            (!r.is_empty()).then_some((session_gen, r))
        });
        drop(inner);
        for wav in stale_wavs {
            let _ = std::fs::remove_file(wav);
        }
        reserved
    }

    fn engine(&self) -> Result<Engine> {
        #[cfg(test)]
        if self.force_engine_not_found.load(Ordering::SeqCst) {
            return Err(CoreError::EngineNotFound { looked_in: Vec::new() });
        }
        let mut inner = self.lock();
        if inner.engine.is_none() {
            let exe = std::env::current_exe().map_err(|e| CoreError::io("the app's own path", e))?;
            let app_dir = exe.parent().unwrap_or(Path::new(".")).to_path_buf();
            let mut engine = Engine::new(EngineCommand::locate(&app_dir, &Host::current())?, self.config.lang.as_deref().unwrap_or("ko"));
            engine.projects = self.config.projects_dir.as_ref().map(PathBuf::from);
            inner.engine = Some(engine);
        }
        Ok(inner.engine.clone().expect("set just above"))
    }

    pub(super) fn next_job(&self) -> u64 {
        self.shared.next_job.fetch_add(1, Ordering::Relaxed)
    }

    pub(super) fn spawn_engine(&self, id: u64, args: Vec<String>, stdin: Option<String>, timeout_seconds: Option<f64>) -> Result<Value> {
        if self.shutting_down.load(Ordering::SeqCst) {
            return Err(CoreError::EngineCancelled);
        }
        if args.is_empty() {
            return Err(invalid("an engine command needs arguments"));
        }
        let engine = self.engine()?;
        let mut job = EngineJob::new(args);
        if let Some(text) = &stdin {
            job = job.stdin(text);
        }
        if let Some(seconds) = timeout_seconds.filter(|s| s.is_finite() && *s > 0.0) {
            job = job.timeout(Duration::from_secs_f64(seconds));
        }
        if let Some(path) = self.config.stem_runners_path.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            job = job.env("AFTERTAKE_STEM_RUNNERS", path);
        }
        let cancel = CancelHandle::new();
        self.shared.jobs.lock().unwrap_or_else(|e| e.into_inner()).insert(id, cancel.clone());
        self.shared.push(json!({"type": "engine_started", "job": id}));
        let shared = self.shared.clone();
        let spawned = std::thread::Builder::new().name(format!("aftertake-engine-{id}")).spawn(move || {
            let lines = shared.clone();
            let result = engine.run(&job, &cancel, &mut |line| lines.push(json!({"type": "engine_progress", "job": id, "line": line})));
            shared.jobs.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
            shared.push(match result {
                Ok(out) => json!({"type": "engine_done", "job": id, "ok": true, "stdout": out.stdout, "stderr": out.stderr}),
                Err(e) => json!({"type": "engine_done", "job": id, "ok": false, "error": error_value(&e)}),
            });
        });
        match spawned {
            Ok(thread) => {
                let mut threads = self.threads.lock().unwrap_or_else(|e| e.into_inner());
                threads.retain(|t| !t.is_finished());
                threads.push(thread);
                Ok(json!({"job": id}))
            }
            Err(e) => {
                self.shared.jobs.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
                let mut q = self.shared.events.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(pos) = q.iter().rposition(|ev| ev["type"] == "engine_started" && ev["job"] == id) {
                    q.remove(pos);
                }
                Err(CoreError::io("a thread for the engine", e))
            }
        }
    }

    /// A retake commit as a job: put on the handle before the engine starts, so its `engine_done` finds
    /// it whatever is open by then. An engine that does not start takes the job and its staged WAV with it.
    pub(super) fn spawn_retake(&self, root: PathBuf, mark_id: String, staged_wav: PathBuf, args: Vec<String>) -> Result<u64> {
        let id = self.next_job();
        self.retake_jobs.lock().unwrap_or_else(|e| e.into_inner())
            .insert(id, (root, AppJob::Retake { mark_id, staged_wav: staged_wav.clone() }));
        self.spawn_engine(id, args, None, None).inspect_err(|_| {
            self.retake_jobs.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
            let _ = std::fs::remove_file(&staged_wav);
        })?;
        Ok(id)
    }

    /// The handle is going away: the staged WAV of every retake commit not read yet goes with it.
    pub(super) fn discard_retake_jobs(&mut self) {
        for (_, (_, job)) in self.retake_jobs.get_mut().unwrap_or_else(|e| e.into_inner()).drain() {
            if let AppJob::Retake { staged_wav, .. } = job {
                let _ = std::fs::remove_file(staged_wav);
            }
        }
    }
}
