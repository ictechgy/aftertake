//! What a handle of the C ABI is: one open project at most, its player and transport, the engine, and the
//! events waiting to be read.
//!
//! Commands come in as JSON and go out as JSON (`{"ok":true,…}` or `{"ok":false,"error":{"code","message"}}`).
//! Nothing here calls back into the caller: what happens on its own (a project file changed, an engine line,
//! the song ran to its end) waits in a queue that the caller drains. The only threads a handle starts are
//! one per running engine command (and the player's own, for the output device).
//!
//! The lock on a handle is held for short updates only. What takes time (decoding audio, the peaks, the
//! spectrogram, an engine command) runs with the lock let go, so the 60 Hz snapshot never waits for it.
//!
//! AfterTake Link (`StartLink`): the server's threads read the open project through the same lock
//! ([`link_host::CoreLinkHost`]); what the phone changed in it is made through the song screen, and what it changed
//! elsewhere in the project's files. Its news comes as `link_changed` and `mobile_ops_applied` events.
//!
//! The handle is one type, [`Core`], whose methods are spread over this folder by what they are about:
//!
//! - `inner`: what is behind the lock (`Inner`, the open song's `Session`) and who may write a project
//! - `events`: the queue the caller drains, and the engine commands that can still be cancelled
//! - `jobs`: engine commands as jobs, what the song screen asked for meanwhile, the retake commits
//! - `open`: opening and closing a project, reading its audio
//! - `poll`: `poll_events` (the files, the events, Link) and the per-frame [`Snapshot`]
//! - `link_host`: the open project as the Link server's threads see it
//! - `commands`: [`Command`], [`BeatCommand`] and what each of them does

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::{json, Value};

use crate::audio::{OutputFormat, OutputKind};
use crate::beat::app::BeatApp;
use crate::engine::{Engine, EngineCommand};
use crate::error::{CoreError, Result};
use crate::link::LinkServer;

mod commands;
mod events;
mod inner;
mod jobs;
mod link_host;
mod open;
mod poll;
#[cfg(test)]
mod tests;

pub use self::commands::{BeatCommand, Command};
pub use self::poll::{Snapshot, WATCHED_FILES};

use self::events::Shared;
use self::inner::{Inner, ProjectAccess, Session};
use self::jobs::AppJob;

/// How a handle is set up (`aftertake_core_create`'s JSON; every field may be left out).
#[derive(Debug, Clone, Deserialize, Default)]
#[serde(default)]
pub struct Config {
    /// "device" (the default): the system's output device. "headless": none, the caller pulls the audio with
    /// the `Pump` command (tests, CI). "headless_clocked": none, played at the pace of the clock.
    pub output: Option<String>,
    /// the sample rate and channel count of a headless output (48000, 2)
    pub headless_sample_rate: Option<f64>,
    pub headless_channels: Option<usize>,
    /// 재생 위치 보정 (ms), added to the device's own latency
    pub playhead_offset_ms: Option<i64>,
    /// `AFTERTAKE_LANG` for the engine ("ko")
    pub lang: Option<String>,
    /// the engine as a program and its leading arguments; left out, it is looked for beside the app
    pub engine_program: Option<String>,
    pub engine_args: Vec<String>,
    /// `AFTERTAKE_PROJECTS` for the engine
    pub projects_dir: Option<String>,
    /// `AFTERTAKE_STEM_RUNNERS` override for isolated runner tests (none: [`crate::files::Host::stem_runners_path`]).
    pub stem_runners_path: Option<String>,
    /// the least time between two looks at the project's files, made as the events are polled (ms; 500).
    /// 0: never.
    pub poll_ms: Option<u64>,
}

impl Config {
    fn output_kind(&self) -> Result<OutputKind> {
        let format = OutputFormat { sample_rate: self.headless_sample_rate.unwrap_or(48000.0), channels: self.headless_channels.unwrap_or(2) };
        match self.output.as_deref().unwrap_or("device") {
            "device" => Ok(OutputKind::Device),
            "headless" | "headless_clocked" if !(format.sample_rate > 0.0) || !(1..=8).contains(&format.channels) => Err(invalid(format!("a headless output of {format:?}"))),
            "headless" => Ok(OutputKind::Headless(format)),
            "headless_clocked" => Ok(OutputKind::HeadlessClocked(format)),
            other => Err(invalid(format!("output {other:?} (device, headless or headless_clocked)"))),
        }
    }
}

fn invalid(message: impl Into<String>) -> CoreError {
    CoreError::InvalidArgument { message: message.into() }
}

pub(super) type ReservedBatch = (u64, Vec<(u64, Vec<String>)>);
pub(super) type LinkMasterRequest = (PathBuf, Option<(String, String)>);

pub struct Core {
    config: Config,
    project_access: Arc<ProjectAccess>,
    kind: OutputKind,
    shared: Arc<Shared>,
    /// Lock order: `transition` -> `writer` -> `inner` -> (`link_master` | `retake_jobs` | `shared.jobs` | `shared.events`).
    /// `retake_jobs`, `shared.jobs`, `shared.events`, `link_master`, and `threads` are leaf locks and must never
    /// acquire `inner` or each other.
    /// Shared with the Link server's threads ([`link_host::CoreLinkHost`]).
    inner: Arc<Mutex<Inner>>,
    threads: Mutex<Vec<JoinHandle<()>>>,
    // A commit survives both RetakeClose and switching away from its project.
    retake_jobs: Mutex<HashMap<u64, (PathBuf, AppJob)>>,
    link: Mutex<Option<Arc<LinkServer>>>,
    /// where the paired phones were kept by the last `StartLink` (None: the app's own `link.json`)
    link_store: Mutex<Option<PathBuf>>,
    /// a 완성본 the phone asked for, of this project, started at the next `poll_events`
    link_master: Arc<Mutex<Option<LinkMasterRequest>>>,
    started: Instant,
    last_file_poll_us: AtomicU64,
    shutting_down: AtomicBool,
    #[cfg(test)]
    pub(super) force_engine_not_found: AtomicBool,
}

fn seconds(name: &str, v: Option<f64>, default: f64) -> Result<Duration> {
    let s = v.unwrap_or(default);
    if !s.is_finite() || !(0.0..=86_400.0).contains(&s) {
        return Err(invalid(format!("{name} {s} (0 to 86400 seconds)")));
    }
    Ok(Duration::from_secs_f64(s))
}

fn error_value(e: &CoreError) -> Value {
    let mut error = json!({"code": e.code(), "message": e.to_string()});
    if let CoreError::MissingFixes(numbers) | CoreError::StaleFixes(numbers) = e {
        error["marks"] = json!(numbers);
    }
    error
}

/// `{"ok":false,"error":{…}}`.
pub fn failure(e: &CoreError) -> Value {
    json!({"ok": false, "error": error_value(e)})
}

fn ok(mut fields: Value) -> Value {
    if let Some(map) = fields.as_object_mut() {
        map.insert("ok".into(), Value::Bool(true));
    }
    fields
}

fn pair(range: Option<[f64; 2]>) -> Result<Option<(f64, f64)>> {
    match range {
        None => Ok(None),
        Some([a, b]) if a.is_finite() && b.is_finite() && a <= b => Ok(Some((a, b))),
        Some([a, b]) => Err(invalid(format!("the range {a} to {b}"))),
    }
}

fn finite(name: &str, v: f64) -> Result<f64> {
    if v.is_finite() {
        Ok(v)
    } else {
        Err(invalid(format!("{name} is not a number")))
    }
}

impl Core {
    pub fn new(config_json: &str) -> Result<Core> {
        let config: Config = if config_json.trim().is_empty() { Config::default() } else { serde_json::from_str(config_json).map_err(|e| invalid(format!("the configuration is not what create takes: {e}")))? };
        let kind = config.output_kind()?;
        let engine = config.engine_program.as_ref().map(|program| {
            let mut engine = Engine::new(EngineCommand::Other { program: PathBuf::from(program), args: config.engine_args.clone() }, config.lang.as_deref().unwrap_or("ko"));
            engine.projects = config.projects_dir.as_ref().map(PathBuf::from);
            engine
        });
        Ok(Core {
            config,
            project_access: Arc::default(),
            kind,
            shared: Arc::new(Shared { events: Mutex::new(VecDeque::new()), jobs: Mutex::new(HashMap::new()), next_job: AtomicU64::new(1) }),
            inner: Arc::new(Mutex::new(Inner { session_gen: 0, session: None, beat: None, engine, seq: 0, detached_renders: Vec::new(), pending_unarchive: Vec::new() })),
            threads: Mutex::new(Vec::new()),
            retake_jobs: Mutex::new(HashMap::new()),
            link: Mutex::new(None),
            link_store: Mutex::new(None),
            link_master: Arc::new(Mutex::new(None)),
            started: Instant::now(),
            last_file_poll_us: AtomicU64::new(0),
            shutting_down: AtomicBool::new(false),
            #[cfg(test)]
            force_engine_not_found: AtomicBool::new(false),
        })
    }

    pub(super) fn stem_runners_path(&self) -> PathBuf {
        self.config
            .stem_runners_path
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| crate::files::Host::current().stem_runners_path())
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        // a panic caught at the C boundary leaves the state as the last finished update made it
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn with_session<T>(&self, body: impl FnOnce(&mut Session) -> Result<T>) -> Result<T> {
        body(self.lock().session.as_mut().ok_or(CoreError::NoProject)?)
    }

    fn begin_load<T>(&self, body: impl FnOnce(&mut Session) -> Result<T>) -> Result<(u64, T)> {
        let mut inner = self.lock();
        Ok((inner.session_gen, body(inner.session.as_mut().ok_or(CoreError::NoProject)?)?))
    }

    fn with_current<T>(&self, generation: u64, body: impl FnOnce(&mut Session) -> Result<T>) -> Result<T> {
        let mut inner = self.lock();
        if inner.session_gen != generation { return Err(invalid("project changed during command")); }
        body(inner.session.as_mut().ok_or(CoreError::NoProject)?)
    }

    fn with_beat<T>(&self, body: impl FnOnce(&mut BeatApp) -> Result<T>) -> Result<T> {
        body(self.lock().beat.as_mut().ok_or(CoreError::NoProject)?)
    }

    /// One command, as JSON in and JSON out. Never panics on what the caller sent: a command that cannot be
    /// read is an `invalid_argument`.
    pub fn command(&self, json_text: &str) -> Value {
        let raw: Value = match serde_json::from_str(json_text) {
            Ok(c) => c,
            Err(e) => return failure(&invalid(format!("not a command: {e}"))),
        };
        let tag = raw.get("type").and_then(Value::as_str).unwrap_or("");
        if tag == "GetBeatState" || tag.starts_with("Beat") {
            let command: BeatCommand = match serde_json::from_value(raw) {
                Ok(c) => c,
                Err(e) => return failure(&invalid(format!("not a beat command: {e}"))),
            };
            return match self.run_beat(command) { Ok(v) => ok(v), Err(e) => failure(&e) };
        }
        let command: Command = match serde_json::from_value(raw) {
            Ok(c) => c,
            Err(e) => return failure(&invalid(format!("not a command: {e}"))),
        };
        match self.run(command) {
            Ok(v) => ok(v),
            Err(e) => failure(&e),
        }
    }
}

/// A handle is used from the UI thread and from workers at once: everything in it must be safe to share.
/// (The output device's stream, which is not, lives on the player's own device thread.)
const _: fn() = || {
    fn shared<T: Send + Sync>() {}
    shared::<Core>();
};

impl Drop for Core {
    fn drop(&mut self) {
        self.shutting_down.store(true, Ordering::SeqCst);
        // the Link server first: its threads read the project through this handle
        let link = self.link.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(server) = link {
            server.stop();
        }
        // every engine command still running is stopped, and waited for: its thread pushes into this handle
        for cancel in self.shared.jobs.lock().unwrap_or_else(|e| e.into_inner()).values() {
            cancel.cancel();
        }
        for thread in self.threads.lock().unwrap_or_else(|e| e.into_inner()).drain(..) {
            let _ = thread.join();
        }
        self.discard_retake_jobs();
        let undispatched_master = self.link_master.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some((dir, Some((client_id, op_id)))) = undispatched_master {
            let _ = crate::link::ops::revoke_undispatched_link_triggers(&dir, &client_id, &[op_id.as_str()]);
        }
        {
            let mut inner = self.lock();
            inner.detached_renders.clear();
            inner.pending_unarchive.clear();
        }
        self.close_project_for_drop();
        for thread in self.threads.lock().unwrap_or_else(|e| e.into_inner()).drain(..) {
            let _ = thread.join();
        }
    }
}
