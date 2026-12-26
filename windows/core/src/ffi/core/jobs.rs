//! Engine commands as jobs: their numbers, their threads, and which of them the song screen is waiting
//! for. A job of the screen's is taken out of its list by its `engine_done`; a retake commit is kept on
//! the handle, so it outlives `RetakeClose` and a switch to another project, and its staged WAV is removed
//! wherever it ends.

use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::time::Duration;

use serde_json::{json, Value};

use crate::app::EngineRequest;
use crate::engine::{CancelHandle, Engine, EngineCommand, EngineJob};
use crate::error::{CoreError, Result};
use crate::files::Host;

use super::inner::Session;
use super::{error_value, invalid, Core};

/// An engine command the song screen asked for, waiting for its `engine_done`.
#[derive(Debug, Clone)]
pub(super) enum AppJob {
    Render { mark_id: String },
    Checkup,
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
    pub(super) fn spawn_registered(&self, generation: u64, id: u64, args: Vec<String>) -> Result<Value> {
        self.spawn_engine(id, args, None, None).inspect_err(|err| {
            let _ = self.with_current(generation, |s| {
                if let Some(job) = s.app_jobs.remove(&id) {
                    Self::app_job_done(s, &job, false, false, &err.to_string());
                    s.absorb_own_writes();
                }
                Ok(())
            });
        })
    }

    /// What the song screen asked for meanwhile: audio read into slots (with the lock let go while it is
    /// read), then the engine commands started.
    pub(super) fn drain_app(&self) -> Vec<u64> {
        let mut started = Vec::new();
        for _ in 0..LOAD_ROUNDS {
            let Ok((generation, loads)) = self.begin_load(|s| Ok(s.app.take_loads())) else { return started };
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
                if inner.session_gen != generation { return started; }
                let Some(s) = inner.session.as_mut() else { return started };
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
        let Ok((generation, requests)) = self.begin_load(|s| Ok(s.app.take_engine_requests())) else { return started };
        for request in requests {
            let (args, job) = match request {
                EngineRequest::Render { mark_id, args } => (args, AppJob::Render { mark_id }),
                EngineRequest::Checkup { args } => (args, AppJob::Checkup),
                EngineRequest::Similar { mark_id, args } => (args, AppJob::Similar { mark_id }),
                EngineRequest::Donors { mark_id, args } => (args, AppJob::Donors { mark_id }),
                EngineRequest::Stems { args } => (args, AppJob::Stems),
                EngineRequest::StemsRestore { args } => (args, AppJob::StemsRestore),
                EngineRequest::StemsImport { args } => (args, AppJob::StemsImport),
            };
            let id = self.next_job();
            if self.with_current(generation, |s| {
                s.app_jobs.insert(id, job);
                s.absorb_own_writes();
                Ok(())
            }).is_err() { return started; }
            if self.spawn_registered(generation, id, args).is_ok() {
                started.push(id);
            }
        }
        started
    }

    fn app_job_done(s: &mut Session, job: &AppJob, ok: bool, cancelled: bool, output: &str) {
        match job {
            AppJob::Render { mark_id } => s.app.render_finished(mark_id, ok, output, &mut s.transport),
            AppJob::Checkup => s.app.checkup_finished(ok, cancelled, output, &mut s.transport),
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
                AppJob::Render { mark_id } => {
                    map.insert("app".into(), json!("render"));
                    map.insert("mark_id".into(), json!(mark_id));
                }
                AppJob::Checkup => {
                    map.insert("app".into(), json!("checkup"));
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
    /// the event says what it was), then the screen takes each result.
    pub(super) fn finish_engine_jobs(&self, events: &mut [Value]) {
        if events.iter().any(|e| e["type"] == "engine_done") {
            let mut jobs = self.retake_jobs.lock().unwrap_or_else(|e| e.into_inner());
            let mut inner = self.lock();
            for event in events.iter_mut().filter(|e| e["type"] == "engine_done") {
                if let Some(id) = event["job"].as_u64() {
                    if let Some((root, job)) = jobs.remove(&id) {
                        if let Some(s) = inner.session.as_mut().filter(|s| s.root == root) {
                            s.app_jobs.insert(id, job);
                        } else if let AppJob::Retake { mark_id, staged_wav } = job {
                            let _ = std::fs::remove_file(staged_wav);
                            event["app"] = json!("retake");
                            event["mark_id"] = json!(mark_id);
                        }
                    }
                }
                if let Some(s) = inner.session.as_mut() {
                    Self::take_app_job(s, event);
                }
            }
            if let Some(s) = inner.session.as_mut() {
                s.absorb_own_writes();
            }
        }
    }

    fn engine(&self) -> Result<Engine> {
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
