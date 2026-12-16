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
//! ([`CoreLinkHost`]); what the phone changed in it is made through the song screen, and what it changed
//! elsewhere in the project's files. Its news comes as `link_changed` and `mobile_ops_applied` events.

use std::collections::{HashMap, VecDeque};
use std::hash::{Hash, Hasher};
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, RwLock, Weak};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::{json, Value};

use crate::analysis::{Peaks, Spectrogram, SpectrogramOptions};
use crate::audio::transport::Transport;
use crate::audio::{OutputFormat, OutputKind, Pcm, Player, SLOT_COUNT, STEM_COUNT};
use crate::engine::{CancelHandle, Engine, EngineCommand, EngineJob};
use crate::error::{CoreError, Result};
use crate::files::names::refuse_relative;
use crate::app::{EngineRequest, SongApp};
use crate::beat::app::BeatApp;
use crate::files::{cache, Host, ProjectFiles};
use crate::link::project::{find_project, is_beat, known_projects, slug_of, state_of_folder, state_of_open, summary_of_folder, summary_of_open};
use crate::link::{self, DeviceStore, LinkHost, LinkNotice, LinkOptions, LinkServer, Tool};
use crate::model::link::{LinkOpBatchRequest, LinkOpBatchResponse, LinkProjectState, LinkProjectSummary};
use crate::model::{ProjectKind, ProjectMeta, StemsFile};

use super::song::{self, SongCommand};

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

/// Soft limit for unread events. Only progress is expendable.
const EVENT_LIMIT: usize = 4096;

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

/// What the caller asks for. `{"type":"Seek","time":12.5}`.
#[derive(Debug, Deserialize)]
#[serde(tag = "type", deny_unknown_fields)]
pub enum Command {
    // the project
    OpenProject { dir: String },
    CreateBeat { title: String, #[serde(default)] template: Option<String>, #[serde(default)] dir: Option<String> },
    CloseProject,
    /// A project file as JSON (`marks.json`), or null when it is not there.
    ReadJson { name: String },
    /// Writes one of marks.json, app.json, session.json or beat.json atomically.
    WriteJson { name: String, value: Value },
    /// Audio into a slot: a project file (`candidates/c1.wav`, `work/master.f32`). A raw float32 file needs
    /// `channels` (and takes the project's sample rate unless `sample_rate` is given).
    LoadAudioSlot {
        slot: usize,
        path: String,
        #[serde(default)]
        channels: Option<usize>,
        #[serde(default)]
        sample_rate: Option<f64>,
    },
    ClearAudioSlot { slot: usize },
    /// A stem's audio (or none) by its index in the engine's stems.py PARTS.
    LoadStem {
        index: usize,
        #[serde(default)]
        path: Option<String>,
    },
    // the transport
    Play,
    Pause,
    TogglePlay,
    Seek { time: f64 },
    /// A plain click on the timeline: the selection goes, the cursor moves.
    ClickTo { time: f64 },
    GoToStart,
    /// What is heard: a slot, or with `difference` what its version took out.
    SetActive {
        slot: usize,
        #[serde(default)]
        difference: bool,
    },
    /// 이 구간 반복: `range` (seconds) becomes the selection and repeats; without one, repeating stops (or,
    /// with `looping` true, the selection or the marker already set repeats).
    SetLoop {
        #[serde(default)]
        range: Option<[f64; 2]>,
        #[serde(default)]
        looping: Option<bool>,
    },
    SetSelection {
        #[serde(default)]
        range: Option<[f64; 2]>,
    },
    /// The selected marker's span (the same start and end for a point), or none.
    SetMark {
        #[serde(default)]
        range: Option<[f64; 2]>,
    },
    SetLoudnessMatch { on: bool },
    /// 재생 속도, 0.25 to 1 (the pitch stays).
    SetSpeed { rate: f64 },
    /// 이 대역만 듣기: `band` in Hz, or everything without one.
    SetBandSolo {
        #[serde(default)]
        band: Option<[f64; 2]>,
    },
    /// 악기별 듣기: the stems soloed and muted, by index.
    SetStemMix {
        #[serde(default)]
        solo: Vec<usize>,
        #[serde(default)]
        mute: Vec<usize>,
    },
    SetPlayheadOffset { ms: i64 },
    /// 쉽게 다듬기: a short marker repeats with what is sung around it.
    SetEasy { on: bool },
    /// The meter at a time (the cursor without one).
    LevelsAt {
        #[serde(default)]
        time: Option<f64>,
    },
    GetState,
    // analysis
    ComputePeaks {
        slot: usize,
        #[serde(default)]
        block_size: Option<usize>,
    },
    ComputeSpectrogram {
        slot: usize,
        #[serde(default)]
        fft_size: Option<usize>,
        #[serde(default)]
        hop: Option<usize>,
        #[serde(default)]
        rows: Option<usize>,
        #[serde(default)]
        f_min: Option<f64>,
        #[serde(default)]
        f_max: Option<f64>,
        #[serde(default)]
        floor_db: Option<f32>,
    },
    // the engine
    /// Save marks and master the current song, with the same guards as Link.
    StartMaster,
    /// Starts an engine command and answers at once with its job number; its lines and its end come as events.
    RunEngine {
        args: Vec<String>,
        #[serde(default)]
        stdin: Option<String>,
        #[serde(default)]
        timeout_seconds: Option<f64>,
    },
    CancelEngine { job: u64 },
    // a headless output only
    /// Pulls `frames` device frames through the player now, as a device would.
    Pump { frames: usize },
    /// The output device went away and one with this format took its place.
    SimulateDeviceChange { sample_rate: f64, channels: usize },
    // AfterTake Link (the iPhone app)
    /// Starts the Link server (answers with [`link::LinkStatus`]); already running, answers its status.
    /// Defaults to Tailscale or loopback, port 48120 (any free one when it is taken),
    /// the paired phones in `%APPDATA%\AfterTake\link.json`, the `.m4a` copies in the user cache folder, the
    /// pairing window open for 300 s. Tests give `bind_host` "127.0.0.1", `port` 0 and a `token_store_path`.
    StartLink {
        #[serde(default)]
        bind_host: Option<String>,
        #[serde(default)]
        allow_lan: Option<bool>,
        #[serde(default)]
        port: Option<u16>,
        #[serde(default)]
        token_store_path: Option<String>,
        #[serde(default)]
        cache_dir: Option<String>,
        #[serde(default)]
        server_name: Option<String>,
        /// 0: the pairing window starts closed
        #[serde(default)]
        pairing_seconds: Option<f64>,
        #[serde(default)]
        keepalive_seconds: Option<f64>,
        /// the FFmpeg (or afconvert) that makes the `.m4a` copies; left out, it is looked for
        #[serde(default)]
        transcoder: Option<String>,
    },
    StopLink,
    /// The PIN, the addresses (Tailscale's first), the pairing link, the phones connected and paired.
    GetLinkStatus,
    /// A new PIN, and the pairing window open again (`regenerateLinkPIN`).
    RotateLinkPin {
        #[serde(default)]
        pairing_seconds: Option<f64>,
    },
    OpenLinkPairing {
        #[serde(default)]
        seconds: Option<f64>,
    },
    CloseLinkPairing,
    /// One phone's pairing ends (`device_id`), or every phone's; every open session ends with it.
    RevokeLinkDevices {
        #[serde(default)]
        device_id: Option<String>,
    },
    // Vocal Retake (WASAPI mic / WAV take splice)
    StartRetakeSession { mark: String },
    RetakeGetState,
    RetakeRecordStart {
        #[serde(default)]
        latency_ms: Option<f64>,
    },
    RetakeRecordStop,
    RetakeImportTake { path: String },
    RetakeUpdate {
        #[serde(default)]
        active_take_id: Option<String>,
        #[serde(default)]
        gain_db: Option<f64>,
        #[serde(default)]
        latency_comp_ms: Option<f64>,
        #[serde(default)]
        tail_fade_ms: Option<f64>,
        #[serde(default)]
        room_blend: Option<f64>,
    },
    RetakeDeleteTake { id: String },
    RetakePreview {
        #[serde(default)]
        solo: Option<bool>,
    },
    RetakeCommit,
    RetakeClose,
    /// The song screen's commands ([`super::song::SongCommand`]: `AddMark`, `Choose`, `GetAppState`, …).
    #[serde(untagged)]
    Song(SongCommand),
}

/// Beat editor commands use the same JSON entry point as Song commands and keep the C ABI version unchanged.
#[derive(Debug, Deserialize)]
#[serde(tag = "type", deny_unknown_fields)]
pub enum BeatCommand {
    GetBeatState,
    BeatPlay,
    BeatPause,
    BeatTogglePlay,
    BeatSeek { time: f64 },
    BeatSetLoop { #[serde(default)] range: Option<[f64; 2]>, #[serde(default)] looping: Option<bool> },
    BeatSetMetronome { on: bool },
    BeatSetTempo { tempo: f64 },
    BeatSetSwing { swing: f64 },
    BeatSetKey { root: i64, mode: String },
    BeatSetHumanize { on: bool },
    BeatSetRoom { amount: f64 },
    BeatToggleHit { section_id: String, track_id: String, step: usize },
    BeatSetHitVelocity { section_id: String, track_id: String, step: usize, #[serde(default)] vel: Option<f64> },
    BeatSetTrackMix { row_id: String, #[serde(default)] gain_db: Option<f64>, #[serde(default)] pan: Option<f64>,
        #[serde(default)] mute: Option<bool>, #[serde(default)] solo: Option<bool>, #[serde(default)] room_send: Option<f64> },
    BeatSetTrackSound { row_id: String, sound: String },
    BeatSetKeys { #[serde(default)] sound: Option<String>, #[serde(default)] rhythm: Option<String>, #[serde(default)] gain_db: Option<f64>,
        #[serde(default)] pan: Option<f64>, #[serde(default)] room_send: Option<f64>, #[serde(default)] muted: Option<bool> },
    BeatSetBass { #[serde(default)] sound: Option<String>, #[serde(default)] rhythm: Option<String>, #[serde(default)] gain_db: Option<f64>,
        #[serde(default)] pan: Option<f64>, #[serde(default)] room_send: Option<f64>, #[serde(default)] muted: Option<bool> },
    BeatAddSection { #[serde(default)] name: Option<String>, #[serde(default)] bars: Option<i64>, #[serde(default)] preset: Option<String> },
    BeatRemoveSection { id: String },
    BeatSetSection { id: String, #[serde(default)] name: Option<String>, #[serde(default)] bars: Option<i64>,
        #[serde(default)] pattern_bars: Option<i64>, #[serde(default)] chords: Option<Vec<Option<String>>> },
    BeatApplyDrumPreset { section_id: String, preset: String },
    BeatAddInstrument { name: String, #[serde(default)] sound: Option<String> },
    BeatSetMidiNote { #[serde(default)] clip_id: Option<String>, track_id: String, note_id: String, pitch: i64, step: f64, len: f64,
        #[serde(default)] vel: Option<f64> },
    BeatRemoveMidiNote { clip_id: String, note_id: String },
    BeatAuditionRow { row_id: String },
    BeatUndo,
    BeatRedo,
    BeatApplyProposal { id: String },
    BeatDismissProposal { id: String },
    BeatBounceWav,
    BeatExportToSong { #[serde(default)] title: Option<String>, #[serde(default)] open_dir: Option<String> },
    BeatImportMidi { paths: Vec<String> },
    BeatExportMidi,
}

/// An engine command the song screen asked for, waiting for its `engine_done`.
#[derive(Debug, Clone)]
enum AppJob {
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

/// The files the song screen writes itself: its own writes are not `files_changed` events.
const APP_WRITES: [&str; 3] = ["marks.json", "app.json", "session.json"];

/// The most rounds of reading audio one command makes (a slot read can ask for another).
const LOAD_ROUNDS: usize = 16;

struct Session {
    root: PathBuf,
    files: ProjectFiles,
    meta: ProjectMeta,
    transport: Transport,
    /// when the project's files were last looked at
    looked: Instant,
    peaks: HashMap<usize, (Pcm, Arc<Peaks>)>,
    spectrograms: HashMap<usize, (Pcm, Arc<Spectrogram>)>,
    /// the song screen: markers, fixes, folds, undo (`AppModel` on the Mac)
    app: SongApp,
    app_jobs: HashMap<u64, AppJob>,
    retake: Option<crate::app::retake::RetakeSession>,
    /// what the phone was last told of this project ([`link_print`]): a change is a `changed` event
    link_print: u64,
    link_revision: Option<u64>,
}

/// A print of what the phone is shown of the open project: its markers, fixes, 완성본, codec previews and
/// lyrics. Another print is news for the phone.
fn link_print(app: &SongApp) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    serde_json::to_string(app.marks()).unwrap_or_default().hash(&mut h);
    for c in &app.candidates {
        (&c.id, &c.file, &c.mark_id).hash(&mut h);
    }
    app.archived.hash(&mut h);
    app.master().map(|m| (&m.file, &m.created)).hash(&mut h);
    app.codec().map(|c| &c.created).hash(&mut h);
    app.lyrics_offset().to_bits().hash(&mut h);
    app.lines.len().hash(&mut h);
    h.finish()
}

impl Session {
    /// The song screen's own writes, taken as seen: a file it holds as it is on disk was written (or read)
    /// by it, so it is not news to the caller.
    fn absorb_own_writes(&mut self) {
        let Some(app_files) = self.app.files() else { return };
        for name in APP_WRITES {
            if app_files.seen(name).is_some() && app_files.seen(name) == self.files.stamp(name) {
                self.files.changed(name);
            }
        }
    }

    fn player(&self) -> &Arc<Player> {
        self.transport.player()
    }

    fn slot(&self, slot: usize) -> Result<Pcm> {
        if slot >= SLOT_COUNT {
            return Err(invalid(format!("slot {slot} (there are {SLOT_COUNT})")));
        }
        self.player().source(slot).ok_or_else(|| invalid(format!("slot {slot} has no audio")))
    }

    /// A project file by its name, kept inside the project.
    fn path(&self, name: &str) -> Result<PathBuf> {
        match refuse_relative(name) {
            Some(why) => Err(CoreError::InvalidName { name: name.to_string(), why }),
            None => Ok(self.files.path(name)),
        }
    }

    fn state(&self) -> Value {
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

/// What the engine's threads and the file watcher share with the handle.
struct Shared {
    events: Mutex<VecDeque<Value>>,
    jobs: Mutex<HashMap<u64, CancelHandle>>,
    next_job: AtomicU64,
}

impl Shared {
    fn push(&self, event: Value) {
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

struct Inner {
    // Advanced under the same lock as the session replacement, even for a reopen of the same path.
    session_gen: u64,
    session: Option<Session>,
    beat: Option<BeatApp>,
    engine: Option<Engine>,
    seq: u64,
}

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

/// Lock order: transition, project writer, then Inner. Never wait for a writer while
/// holding Inner. Different closed projects can still process batches concurrently.
#[derive(Default)]
struct ProjectAccess {
    transition: RwLock<()>,
    writers: Mutex<HashMap<PathBuf, Weak<Mutex<()>>>>,
}

impl ProjectAccess {
    fn writer(&self, dir: &Path) -> Arc<Mutex<()>> {
        let mut writers = self.writers.lock().unwrap_or_else(|e| e.into_inner());
        writers.retain(|_, lock| lock.strong_count() != 0);
        if let Some(lock) = writers.get(dir).and_then(Weak::upgrade) { return lock; }
        let lock = Arc::new(Mutex::new(()));
        writers.insert(dir.to_path_buf(), Arc::downgrade(&lock));
        lock
    }
}

pub struct Core {
    config: Config,
    project_access: Arc<ProjectAccess>,
    kind: OutputKind,
    shared: Arc<Shared>,
    /// shared with the Link server's threads ([`CoreLinkHost`])
    inner: Arc<Mutex<Inner>>,
    threads: Mutex<Vec<JoinHandle<()>>>,
    // A commit survives both RetakeClose and switching away from its project.
    retake_jobs: Mutex<HashMap<u64, (PathBuf, AppJob)>>,
    link: Mutex<Option<Arc<LinkServer>>>,
    /// where the paired phones were kept by the last `StartLink` (None: the app's own `link.json`)
    link_store: Mutex<Option<PathBuf>>,
    /// a 완성본 the phone asked for, of this project, started at the next `poll_events`
    link_master: Arc<Mutex<Option<PathBuf>>>,
}

/// What the Link server reads and changes through the handle: the open project from its song screen, the
/// others from their files (`linkProjectSummaries`, `linkProjectState`, `applyMobileOps`).
struct CoreLinkHost {
    project_access: Arc<ProjectAccess>,
    inner: Arc<Mutex<Inner>>,
    shared: Arc<Shared>,
    projects_dir: Option<PathBuf>,
    master: Arc<Mutex<Option<PathBuf>>>,
}

impl CoreLinkHost {
    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn open_root(&self) -> Option<PathBuf> {
        self.lock().session.as_ref().map(|s| s.root.clone())
    }

    fn find(&self, slug: &str) -> Option<(PathBuf, bool)> {
        let open = self.open_root();
        let dir = find_project(slug, open.as_deref(), self.projects_dir.as_deref())?;
        if is_beat(&ProjectFiles::new(&dir)) {
            return None;
        }
        let is_open = open.as_deref() == Some(dir.as_path());
        Some((dir, is_open))
    }

    fn applied_event(&self, slug: &str, dir: &Path, open: bool, response: &LinkOpBatchResponse) {
        let applied = response.receipts.iter().filter(|r| r.status == "applied").count();
        if applied > 0 {
            self.shared.push(json!({"type": "mobile_ops_applied", "slug": slug, "dir": dir.to_string_lossy(), "open": open, "applied": applied, "receipts": response.receipts, "revision": response.revision}));
        }
    }
}

impl LinkHost for CoreLinkHost {
    fn projects(&self) -> Vec<LinkProjectSummary> {
        let open = self.open_root();
        known_projects(open.as_deref(), self.projects_dir.as_deref())
            .iter()
            .filter(|d| !is_beat(&ProjectFiles::new(d)))
            .filter_map(|d| {
                if open.as_deref() == Some(d.as_path()) {
                    let inner = self.lock();
                    if let Some(s) = inner.session.as_ref().filter(|s| s.root == *d) {
                        return summary_of_open(d, &s.app);
                    }
                }
                summary_of_folder(d)
            })
            .collect()
    }

    fn state(&self, slug: &str) -> Option<LinkProjectState> {
        let (dir, is_open) = self.find(slug)?;
        if is_open {
            let inner = self.lock();
            if let Some(s) = inner.session.as_ref().filter(|s| s.root == dir) {
                let peaks = s.peaks.get(&0).map(|(_, p)| p.clone());
                return state_of_open(&dir, &s.app, peaks.as_deref());
            }
        }
        state_of_folder(&dir)
    }

    fn project_dir(&self, slug: &str) -> Option<PathBuf> {
        self.find(slug).map(|(dir, _)| dir)
    }

    fn apply_ops(&self, slug: &str, request: &LinkOpBatchRequest) -> Result<Option<LinkOpBatchResponse>> {
        let _stable = self.project_access.transition.read().unwrap_or_else(|e| e.into_inner());
        let Some((dir, is_open)) = self.find(slug) else { return Ok(None) };
        let writer = self.project_access.writer(&dir);
        let _writing = writer.lock().unwrap_or_else(|e| e.into_inner());
        if is_open {
            let mut inner = self.lock();
            if let Some(s) = inner.session.as_mut().filter(|s| s.root == dir) {
                let mut master = self.master.lock().unwrap_or_else(|e| e.into_inner());
                let busy = master.is_some() || s.app_jobs.values().any(|j| matches!(j, AppJob::Master));
                let outcome = link::ops::apply_open(&mut s.app, &mut s.transport, &dir, request, busy);
                s.app.write_session_if_needed(&s.transport);
                s.absorb_own_writes();
                let outcome = outcome?;
                if outcome.master_requested {
                    *master = Some(dir.clone());
                }
                drop(master);
                drop(inner);
                self.applied_event(slug, &dir, true, &outcome.response);
                return Ok(Some(outcome.response));
            }
        }
        let response = link::ops::apply_closed(&dir, request)?;
        if let Some(r) = &response {
            self.applied_event(slug, &dir, false, r);
        }
        Ok(response)
    }

    fn notice(&self, notice: LinkNotice) {
        self.shared.push(match notice {
            LinkNotice::Clients(n) => json!({"type": "link_changed", "what": "clients", "connected": n}),
            LinkNotice::Pin => json!({"type": "link_changed", "what": "pin"}),
            LinkNotice::Devices => json!({"type": "link_changed", "what": "devices"}),
            LinkNotice::Pairing(open) => json!({"type": "link_changed", "what": "pairing", "open": open}),
            LinkNotice::Stopped => json!({"type": "link_changed", "what": "stopped"}),
        });
    }
}

fn status_value(status: &link::LinkStatus) -> Value {
    serde_json::to_value(status).unwrap_or_else(|_| json!({}))
}

fn seconds(name: &str, v: Option<f64>, default: f64) -> Result<Duration> {
    let s = v.unwrap_or(default);
    if !s.is_finite() || !(0.0..=86_400.0).contains(&s) {
        return Err(invalid(format!("{name} {s} (0 to 86400 seconds)")));
    }
    Ok(Duration::from_secs_f64(s))
}

fn error_value(e: &CoreError) -> Value {
    json!({"code": e.code(), "message": e.to_string()})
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
            inner: Arc::new(Mutex::new(Inner { session_gen: 0, session: None, beat: None, engine, seq: 0 })),
            threads: Mutex::new(Vec::new()),
            retake_jobs: Mutex::new(HashMap::new()),
            link: Mutex::new(None),
            link_store: Mutex::new(None),
            link_master: Arc::new(Mutex::new(None)),
        })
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

    fn run(&self, command: Command) -> Result<Value> {
        use Command as C;
        match command {
            C::OpenProject { dir } => self.open_project(Path::new(&dir)),
            C::CreateBeat { title, template, dir } => {
                let host = Host::current();
                let projects = self.config.projects_dir.as_ref().map(PathBuf::from).unwrap_or_else(|| host.projects_dir());
                let root = BeatApp::create(&title, template.as_deref(), dir.as_deref().map(Path::new), &projects)?;
                Ok(json!({"dir": root.to_string_lossy(), "kind": "beat"}))
            }
            C::CloseProject => {
                self.close_project();
                Ok(json!({}))
            }
            C::ReadJson { name } => self.with_session(|s| {
                s.path(&name)?;
                Ok(json!({"value": s.files.read_checked::<Value>(&name)?}))
            }),
            C::WriteJson { name, .. } if !matches!(name.as_str(), "marks.json" | "app.json" | "session.json" | "beat.json") => {
                Err(invalid(format!("WriteJson cannot write {name:?}")))
            }
            C::WriteJson { name, value } => self.with_session(|s| {
                s.files.write(&name, &value)?;
                Ok(json!({}))
            }),
            C::LoadAudioSlot { slot, path, channels, sample_rate } => self.load_slot(slot, &path, channels, sample_rate),
            C::ClearAudioSlot { slot } => self.with_session(|s| {
                if slot >= SLOT_COUNT {
                    return Err(invalid(format!("slot {slot} (there are {SLOT_COUNT})")));
                }
                s.player().set_source(slot, None);
                s.peaks.remove(&slot);
                s.spectrograms.remove(&slot);
                Ok(json!({}))
            }),
            C::LoadStem { index, path } => self.load_stem(index, path.as_deref()),
            C::Play => self.with_session(|s| {
                s.transport.play();
                Ok(json!({"playing": true, "output_error": s.player().output_error()}))
            }),
            C::Pause => self.with_session(|s| {
                s.transport.stop();
                Ok(json!({"playing": false, "time": s.transport.cursor()}))
            }),
            C::TogglePlay => self.with_session(|s| {
                s.transport.toggle_play();
                Ok(json!({"playing": s.transport.is_playing(), "time": s.transport.cursor(), "output_error": s.player().output_error()}))
            }),
            C::Seek { time } => self.with_session(|s| {
                s.transport.seek(finite("time", time)?);
                Ok(json!({"time": s.transport.cursor(), "looping": s.transport.looping()}))
            }),
            C::ClickTo { time } => self.with_session(|s| {
                s.transport.click_to(finite("time", time)?);
                Ok(json!({"time": s.transport.cursor(), "looping": s.transport.looping()}))
            }),
            C::GoToStart => self.with_session(|s| {
                let _ = s.transport.go_to_start();
                // the view scrolls there at the same zoom: `Viewport::show_start` on the caller's side
                Ok(json!({"time": s.transport.cursor(), "looping": s.transport.looping(), "zoom": "start"}))
            }),
            C::SetActive { slot, difference } => self.with_session(|s| {
                if slot >= SLOT_COUNT {
                    return Err(invalid(format!("slot {slot} (there are {SLOT_COUNT})")));
                }
                let switched = s.transport.set_active(slot, difference);
                Ok(json!({"switched": switched, "active_slot": s.transport.active_slot(), "hearing_removed": s.transport.hearing_removed()}))
            }),
            C::SetLoop { range, looping } => self.with_session(|s| {
                match (pair(range)?, looping) {
                    (Some(r), on) => {
                        s.transport.set_selection(Some(r));
                        s.transport.set_looping(on.unwrap_or(true));
                    }
                    (None, on) => s.transport.set_looping(on.unwrap_or(false)),
                }
                Ok(json!({"looping": s.transport.looping(), "loop": s.transport.looping().then(|| s.transport.loop_range()).flatten().map(|(a, b)| [a, b]), "time": s.transport.cursor()}))
            }),
            C::SetSelection { range } => self.with_session(|s| {
                s.transport.set_selection(pair(range)?);
                Ok(json!({"looping": s.transport.looping()}))
            }),
            C::SetMark { range } => self.with_session(|s| {
                s.transport.set_mark(pair(range)?);
                Ok(json!({"looping": s.transport.looping()}))
            }),
            C::SetLoudnessMatch { on } => self.with_session(|s| {
                s.transport.set_loudness_match(on);
                Ok(json!({"gains": s.transport.applied_gains().to_vec()}))
            }),
            C::SetSpeed { rate } => self.with_session(|s| {
                s.player().set_rate(finite("rate", rate)? as f32);
                Ok(json!({"speed": s.player().rate()}))
            }),
            C::SetBandSolo { band } => self.with_session(|s| {
                let band = pair(band)?;
                if band.is_some_and(|(lo, hi)| !(lo > 0.0) || !(hi > lo)) {
                    return Err(invalid("a band needs 0 < low < high (Hz)"));
                }
                s.player().set_band(band);
                Ok(json!({"band": s.player().soloed_band().map(|(a, b)| [a, b])}))
            }),
            C::SetStemMix { solo, mute } => self.with_session(|s| {
                if let Some(bad) = solo.iter().chain(&mute).find(|i| **i >= STEM_COUNT) {
                    return Err(invalid(format!("stem {bad} (there are {STEM_COUNT})")));
                }
                s.transport.set_stems(&solo, &mute);
                Ok(json!({"active_slot": s.transport.active_slot()}))
            }),
            C::SetPlayheadOffset { ms } => self.with_session(|s| {
                s.player().set_playhead_offset_ms(ms);
                Ok(json!({"playhead_offset_ms": s.player().playhead_offset_ms()}))
            }),
            C::SetEasy { on } => self.with_session(|s| {
                s.transport.set_easy(on);
                s.transport.selection_changed();
                Ok(json!({}))
            }),
            C::LevelsAt { time } => self.with_session(|s| {
                let t = match time {
                    Some(t) => finite("time", t)?,
                    None => s.transport.cursor(),
                };
                Ok(json!({"levels": s.transport.levels_at(t)}))
            }),
            C::GetState => {
                let inner = self.lock();
                Ok(if let Some(beat) = &inner.beat { beat.state_json() } else {
                    match &inner.session { Some(s) => s.state(), None => json!({"project": null}) }
                })
            }
            C::ComputePeaks { slot, block_size } => self.compute_peaks(slot, block_size.unwrap_or(Peaks::BLOCK_SIZE)),
            C::ComputeSpectrogram { slot, fft_size, hop, rows, f_min, f_max, floor_db } => {
                let d = SpectrogramOptions::default();
                let options = SpectrogramOptions {
                    fft_size: fft_size.unwrap_or(d.fft_size),
                    hop: hop.unwrap_or(d.hop),
                    rows: rows.unwrap_or(d.rows),
                    f_min: f_min.unwrap_or(d.f_min),
                    f_max: f_max.unwrap_or(d.f_max),
                    floor_db: floor_db.unwrap_or(d.floor_db),
                };
                self.compute_spectrogram(slot, &options)
            }
            C::StartMaster => self.start_master(None),
            C::RunEngine { args, stdin, timeout_seconds } => self.run_engine(args, stdin, timeout_seconds),
            C::CancelEngine { job } => {
                let found = self.shared.jobs.lock().unwrap_or_else(|e| e.into_inner()).get(&job).map(|c| c.cancel()).is_some();
                Ok(json!({"cancelled": found}))
            }
            C::Pump { frames } => {
                if frames > 1 << 22 {
                    return Err(invalid(format!("{frames} frames at once")));
                }
                let mut inner = self.lock();
                if let Some(beat) = inner.beat.as_mut() {
                    let out = beat.pump(frames).ok_or_else(|| invalid("Pump is for a headless output, after BeatPlay"))?;
                    let peak = out.iter().fold(0.0f32, |m, v| m.max(v.abs()));
                    let time = beat.mixer.lock().unwrap_or_else(|e| e.into_inner()).snapshot().time;
                    Ok(json!({"frames": frames, "peak": peak, "time": time}))
                } else {
                    let s = inner.session.as_ref().ok_or(CoreError::NoProject)?;
                    let out = s.player().pump(frames).ok_or_else(|| invalid("Pump is for a headless output, after Play"))?;
                    let peak = out.iter().fold(0.0f32, |m, v| m.max(v.abs()));
                    Ok(json!({"frames": frames, "peak": peak, "time": s.player().current_time()}))
                }
            }
            C::SimulateDeviceChange { sample_rate, channels } => {
                if !(sample_rate > 0.0) || !(1..=8).contains(&channels) {
                    return Err(invalid(format!("a device of {sample_rate} Hz and {channels} channels")));
                }
                let mut inner = self.lock();
                let format = OutputFormat { sample_rate, channels };
                if let Some(beat) = inner.beat.as_mut() {
                    if !beat.simulate_device_change(format) { return Err(invalid("SimulateDeviceChange is for a headless output, after BeatPlay")); }
                    Ok(json!({"device_changes": 1}))
                } else if let Some(s) = inner.session.as_ref() {
                    if !s.player().simulate_device_change(format) { return Err(invalid("SimulateDeviceChange is for a headless output, after Play")); }
                    Ok(json!({"device_changes": s.player().device_changes()}))
                } else { Err(CoreError::NoProject) }
            }
            C::StartLink { bind_host, allow_lan, port, token_store_path, cache_dir, server_name, pairing_seconds, keepalive_seconds, transcoder } => {
                if let Some(server) = self.link_server() {
                    return Ok(status_value(&server.status()));
                }
                let host = Host::current();
                let mut options = LinkOptions::new(&cache_dir.map(PathBuf::from).unwrap_or_else(|| host.user_cache_dir().join("mobile-alac")));
                options.allow_lan = allow_lan.unwrap_or(false);
                if let Some(h) = bind_host {
                    options.bind_host = h.trim().parse::<IpAddr>().map_err(|_| invalid(format!("bind_host {h:?} is not an IP address")))?;
                } else if options.allow_lan {
                    options.bind_host = IpAddr::from([0, 0, 0, 0]);
                }
                options.port = port.unwrap_or(link::DEFAULT_PORT);
                let store = token_store_path.map(PathBuf::from).unwrap_or_else(|| host.settings_dir().join("link.json"));
                options.token_store_path = Some(store.clone());
                if let Some(name) = server_name.map(|n| n.trim().chars().take(64).collect::<String>()).filter(|n| !n.is_empty()) {
                    options.server_name = name;
                }
                let window = seconds("pairing_seconds", pairing_seconds, 300.0)?;
                options.pairing_window = (!window.is_zero()).then_some(window);
                let keepalive = seconds("keepalive_seconds", keepalive_seconds, 20.0)?;
                options.keepalive = keepalive.max(Duration::from_millis(50));
                options.transcoder = match transcoder {
                    Some(p) => Some(Tool::at(Path::new(&p))),
                    None => Tool::find(),
                };
                let link_host = CoreLinkHost {
                    project_access: self.project_access.clone(),
                    inner: self.inner.clone(),
                    shared: self.shared.clone(),
                    projects_dir: Some(self.config.projects_dir.as_ref().map(PathBuf::from).unwrap_or_else(|| host.projects_dir())),
                    master: self.link_master.clone(),
                };
                let server = Arc::new(LinkServer::start(options, Arc::new(link_host))?);
                *self.link_store.lock().unwrap_or_else(|e| e.into_inner()) = Some(store);
                *self.link.lock().unwrap_or_else(|e| e.into_inner()) = Some(server.clone());
                // what the phone is shown of the open project is news from here on
                if let Some(s) = self.lock().session.as_mut() {
                    s.link_print = link_print(&s.app);
                    s.link_revision = Some(s.app.link_revision);
                }
                self.shared.push(json!({"type": "link_changed", "what": "started", "port": server.port()}));
                Ok(status_value(&server.status()))
            }
            C::StopLink => {
                let server = self.link.lock().unwrap_or_else(|e| e.into_inner()).take();
                let was_running = server.is_some();
                if let Some(server) = server {
                    server.stop();
                }
                Ok(json!({"stopped": was_running}))
            }
            C::GetLinkStatus => Ok(match self.link_server() {
                Some(server) => status_value(&server.status()),
                None => self.stopped_link_status(),
            }),
            C::RotateLinkPin { pairing_seconds } => {
                let server = self.link_server().ok_or_else(|| invalid("the Link server is not running: StartLink first"))?;
                let pin = server.regenerate_pin()?;
                let window = seconds("pairing_seconds", pairing_seconds, 300.0)?;
                if window.is_zero() {
                    server.close_pairing();
                } else {
                    server.open_pairing(window);
                }
                let mut v = status_value(&server.status());
                v["pin"] = json!(pin);
                Ok(v)
            }
            C::OpenLinkPairing { seconds: s } => {
                let server = self.link_server().ok_or_else(|| invalid("the Link server is not running: StartLink first"))?;
                let window = seconds("seconds", s, 300.0)?;
                server.open_pairing(window.max(Duration::from_secs(1)));
                Ok(status_value(&server.status()))
            }
            C::CloseLinkPairing => {
                let server = self.link_server().ok_or_else(|| invalid("the Link server is not running: StartLink first"))?;
                server.close_pairing();
                Ok(status_value(&server.status()))
            }
            C::RevokeLinkDevices { device_id } => {
                let id = device_id.map(|d| d.trim().to_string()).filter(|d| !d.is_empty());
                match self.link_server() {
                    Some(server) => {
                        match &id {
                            Some(id) => server.revoke_device(id)?,
                            None => server.revoke_all()?,
                        }
                        Ok(status_value(&server.status()))
                    }
                    None => {
                        let store = DeviceStore::open(&self.link_store_path());
                        match &id {
                            Some(id) => store.revoke_device(id)?,
                            None => store.revoke_all()?,
                        }
                        self.shared.push(json!({"type": "link_changed", "what": "devices"}));
                        Ok(self.stopped_link_status())
                    }
                }
            }
            C::StartRetakeSession { mark } => {
                let (generation, (root, meta, mark_obj, split)) = self.begin_load(|s| {
                    let meta = s.app.meta().cloned().ok_or(CoreError::NoProject)?;
                    let mark_obj = s.app.mark(&mark).cloned().ok_or_else(|| invalid(format!("unknown marker {mark:?}")))?;
                    let split = s.app.retake_split().ok_or_else(|| invalid("Vocal Retake requires sample-locked stems without author restrictions"))?;
                    Ok((s.root.clone(), meta, mark_obj, split))
                })?;
                let session_retake = crate::app::retake::RetakeSession::open(&root, &meta, &mark_obj, split)?;
                let state = session_retake.state_json();
                self.with_current(generation, |s| {
                    s.retake = Some(session_retake);
                    Ok(state)
                })
            }
            C::RetakeGetState => self.with_session(|s| Ok(s.retake.as_ref().map_or_else(|| json!({"active": false}), |r| r.state_json()))),
            C::RetakeRecordStart { latency_ms } => {
                let kind = self.kind.clone();
                self.with_session(|s| {
                    let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
                    r.record_start(kind, latency_ms.unwrap_or(0.0))?;
                    Ok(r.state_json())
                })
            }
            C::RetakeRecordStop => self.with_session(|s| {
                let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
                r.record_stop()?;
                Ok(r.state_json())
            }),
            C::RetakeImportTake { path } => self.with_session(|s| {
                let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
                r.import_take_wav(Path::new(&path))?;
                Ok(r.state_json())
            }),
            C::RetakeUpdate { active_take_id, gain_db, latency_comp_ms, tail_fade_ms, room_blend } => self.with_session(|s| {
                let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
                r.update(active_take_id.as_deref(), gain_db, latency_comp_ms, tail_fade_ms, room_blend);
                Ok(r.state_json())
            }),
            C::RetakeDeleteTake { id } => self.with_session(|s| {
                let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
                if !r.delete_take(&id) {
                    return Err(invalid(format!("unknown take {id:?}")));
                }
                Ok(r.state_json())
            }),
            C::RetakePreview { solo } => {
                let kind = self.kind.clone();
                self.with_session(|s| {
                    let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
                    r.preview(kind, solo.unwrap_or(false))?;
                    Ok(r.state_json())
                })
            }
            C::RetakeCommit => {
                let (root, mark_id, wav_path, args) = self.with_session(|s| {
                    let meta_disk: Option<ProjectMeta> = s.files.read("project.json");
                    let stems_disk: Option<StemsFile> = s.files.read("stems.json");
                    let (mark_id, wav, args) = {
                        let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
                        // Saving can merge an external timing edit. Validate against the merged marks.
                        if !s.app.marks_written() {
                            return Err(invalid("marks.json could not be saved"));
                        }
                        let mark_matches = s.app.marks().iter().any(|m| {
                            m.id == r.mark.id && (m.start - r.mark.start).abs() <= 1e-6 && (m.end - r.mark.end).abs() <= 1e-6
                        });
                        let meta_matches = meta_disk.as_ref().is_some_and(|m| m == &r.meta);
                        let stems_matches = crate::app::retake::RetakeSplit::from_stems(
                            stems_disk.as_ref(),
                            r.meta.audio_sha256.as_deref(),
                        )
                        .as_ref()
                            == Some(&r.split);
                        if !mark_matches || !meta_matches || !stems_matches {
                            return Err(invalid("녹음한 마커가 바뀌었어요. 구간을 다시 확인해 주세요."));
                        }
                        r.stop_player();
                        let wav = r.export_commit_wav()?;
                        let args = r.commit_args(&wav);
                        (r.mark.id.clone(), wav, args)
                    };
                    s.app.say_key("수정본 만드는 중…");
                    s.absorb_own_writes();
                    Ok((s.root.clone(), mark_id, wav, args))
                })?;
                let id = self.next_job();
                self.retake_jobs.lock().unwrap_or_else(|e| e.into_inner())
                    .insert(id, (root, AppJob::Retake { mark_id, staged_wav: wav_path.clone() }));
                self.spawn_engine(id, args, None, None).inspect_err(|_| {
                    self.retake_jobs.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
                    let _ = std::fs::remove_file(&wav_path);
                })?;
                Ok(json!({"started": true, "job": id}))
            }
            C::RetakeClose => self.with_session(|s| {
                s.retake = None;
                Ok(json!({"active": false}))
            }),
            C::Song(command) => self.song(command),
        }
    }

    fn run_beat(&self, command: BeatCommand) -> Result<Value> {
        use BeatCommand as B;
        match command {
            B::GetBeatState => self.with_beat(|b| Ok(b.state_json())),
            B::BeatPlay => self.with_beat(|b| {
                b.play(self.kind.clone())?;
                Ok(json!({"playing": true, "state": b.state_json()}))
            }),
            B::BeatPause => self.with_beat(|b| {
                b.mixer.lock().unwrap_or_else(|e| e.into_inner()).pause();
                Ok(json!({"playing": false, "time": b.mixer.lock().unwrap_or_else(|e| e.into_inner()).snapshot().time}))
            }),
            B::BeatTogglePlay => self.with_beat(|b| {
                if b.mixer.lock().unwrap_or_else(|e| e.into_inner()).is_playing() {
                    b.mixer.lock().unwrap_or_else(|e| e.into_inner()).pause();
                } else { b.play(self.kind.clone())?; }
                Ok(json!({"playing": b.mixer.lock().unwrap_or_else(|e| e.into_inner()).is_playing()}))
            }),
            B::BeatSeek { time } => self.with_beat(|b| {
                if !time.is_finite() { return Err(invalid("beat seek time is not finite")); }
                let mut mixer = b.mixer.lock().unwrap_or_else(|e| e.into_inner());
                mixer.seek(time);
                Ok(json!({"time": mixer.snapshot().time}))
            }),
            B::BeatSetLoop { range, looping } => self.with_beat(|b| {
                let mut mixer = b.mixer.lock().unwrap_or_else(|e| e.into_inner());
                mixer.set_loop(range, looping);
                Ok(json!({"looping": mixer.is_looping(), "range": range}))
            }),
            B::BeatSetMetronome { on } => self.with_beat(|b| {
                b.mixer.lock().unwrap_or_else(|e| e.into_inner()).set_metronome(on);
                Ok(json!({"metronome": on}))
            }),
            B::BeatSetTempo { tempo } => self.with_beat(|b| { b.set_tempo(tempo)?; Ok(json!({"tempo": b.doc.tempo})) }),
            B::BeatSetSwing { swing } => self.with_beat(|b| { b.set_swing(swing)?; Ok(json!({"swing": b.doc.swing})) }),
            B::BeatSetKey { root, mode } => self.with_beat(|b| { b.set_key(root, &mode)?; Ok(json!({"key": b.doc.key})) }),
            B::BeatSetHumanize { on } => self.with_beat(|b| { b.set_humanize(on)?; Ok(json!({"humanize": b.doc.humanize})) }),
            B::BeatSetRoom { amount } => self.with_beat(|b| { b.set_room(amount)?; Ok(json!({"room": b.doc.room})) }),
            B::BeatToggleHit { section_id, track_id, step } => self.with_beat(|b| {
                b.toggle_hit(&section_id, &track_id, step)?;
                Ok(json!({"beat": b.doc}))
            }),
            B::BeatSetHitVelocity { section_id, track_id, step, vel } => self.with_beat(|b| {
                b.set_hit_velocity(&section_id, &track_id, step, vel)?;
                Ok(json!({"beat": b.doc}))
            }),
            B::BeatSetTrackMix { row_id, gain_db, pan, mute, solo, room_send } => self.with_beat(|b| {
                b.set_track_mix(&row_id, gain_db, pan, mute, solo, room_send)?;
                Ok(json!({"row_id": row_id, "beat": b.doc}))
            }),
            B::BeatSetTrackSound { row_id, sound } => self.with_beat(|b| {
                b.set_track_sound(&row_id, &sound)?; Ok(json!({"row_id": row_id, "sound": sound}))
            }),
            B::BeatSetKeys { sound, rhythm, gain_db, pan, room_send, muted } => self.with_beat(|b| {
                b.set_keys(sound, rhythm, gain_db, pan, room_send, muted)?; Ok(json!({"keys": b.doc.keys}))
            }),
            B::BeatSetBass { sound, rhythm, gain_db, pan, room_send, muted } => self.with_beat(|b| {
                b.set_bass(sound, rhythm, gain_db, pan, room_send, muted)?; Ok(json!({"bass": b.doc.bass}))
            }),
            B::BeatAddSection { name, bars, preset } => self.with_beat(|b| {
                let id = b.add_section(name, bars, preset.as_deref())?; Ok(json!({"id": id, "beat": b.doc}))
            }),
            B::BeatRemoveSection { id } => self.with_beat(|b| { b.remove_section(&id)?; Ok(json!({"beat": b.doc})) }),
            B::BeatSetSection { id, name, bars, pattern_bars, chords } => self.with_beat(|b| {
                b.set_section(&id, name, bars, pattern_bars, chords)?; Ok(json!({"beat": b.doc}))
            }),
            B::BeatApplyDrumPreset { section_id, preset } => self.with_beat(|b| {
                b.apply_drum_preset(&section_id, &preset)?; Ok(json!({"beat": b.doc}))
            }),
            B::BeatAddInstrument { name, sound } => self.with_beat(|b| {
                let id = b.add_instrument(name, sound)?; Ok(json!({"id": id, "beat": b.doc}))
            }),
            B::BeatSetMidiNote { clip_id, track_id, note_id, pitch, step, len, vel } => self.with_beat(|b| {
                if !step.is_finite() || !len.is_finite() || vel.is_some_and(|v| !v.is_finite()) { return Err(invalid("MIDI note contains a non-finite number")); }
                let note = crate::model::beat::MidiNote { id: note_id, pitch: pitch.clamp(0, 127), step: step.max(0.0), len: len.clamp(0.25, 64.0),
                    vel: vel.unwrap_or(0.85).clamp(0.05, 1.0), extra: Default::default() };
                let id = b.set_midi_note(clip_id, track_id, note)?; Ok(json!({"clip_id": id, "beat": b.doc}))
            }),
            B::BeatRemoveMidiNote { clip_id, note_id } => self.with_beat(|b| { b.remove_midi_note(&clip_id, &note_id)?; Ok(json!({"beat": b.doc})) }),
            B::BeatAuditionRow { row_id } => self.with_beat(|b| {
                let ok = b.mixer.lock().unwrap_or_else(|e| e.into_inner()).audition(&row_id);
                if !ok { return Err(invalid(format!("unknown BeatMixer row {row_id}"))); }
                b.play(self.kind.clone())?;
                Ok(json!({"row_id": row_id, "playing": true}))
            }),
            B::BeatUndo => self.with_beat(|b| Ok(json!({"changed": b.undo_once()?}))),
            B::BeatRedo => self.with_beat(|b| Ok(json!({"changed": b.redo_once()?}))),
            B::BeatApplyProposal { id } => self.with_beat(|b| { b.handle_proposal(&id, true)?; Ok(json!({"handled": id, "applied": true})) }),
            B::BeatDismissProposal { id } => self.with_beat(|b| { b.handle_proposal(&id, false)?; Ok(json!({"handled": id, "applied": false})) }),
            B::BeatBounceWav => self.with_beat(crate::beat::bounce::bounce_wav),
            B::BeatExportToSong { title, open_dir } => self.with_beat(|b| crate::beat::bounce::export_to_song(b, title.as_deref(), open_dir.as_deref().map(Path::new))),
            B::BeatImportMidi { paths } => {
                let root = self.with_beat(|b| Ok(b.root.clone()))?;
                let mut args = vec!["beat-import-midi".to_string()];
                args.extend(paths);
                args.push("--project".into()); args.push(root.to_string_lossy().into_owned());
                self.run_engine(args, None, None)
            }
            B::BeatExportMidi => {
                let root = self.with_beat(|b| Ok(b.root.clone()))?;
                self.run_engine(vec!["beat-midi".into(), root.to_string_lossy().into_owned()], None, None)
            }
        }
    }

    // MARK: AfterTake Link

    fn link_server(&self) -> Option<Arc<LinkServer>> {
        self.link.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn link_store_path(&self) -> PathBuf {
        self.link_store.lock().unwrap_or_else(|e| e.into_inner()).clone().unwrap_or_else(|| Host::current().settings_dir().join("link.json"))
    }

    fn stopped_link_status(&self) -> Value {
        let path = self.link_store_path();
        let devices = if path.is_file() { DeviceStore::open(&path).devices() } else { Vec::new() };
        let tailscale = link::net::tailscale_addresses();
        json!({
            "running": false,
            "port": null,
            "pin": null,
            "pairing_open": false,
            "pairing_seconds_left": 0,
            "connected": 0,
            "devices": devices,
            "tailscale_connected": !tailscale.is_empty(),
            "tailscale_addresses": tailscale,
            "local_addresses": link::net::local_ipv4_addresses(),
            "pairing_host": null,
            "pairing_host_is_tailscale": false,
            "pairing_uri": null,
            "token_store_path": path.to_string_lossy(),
        })
    }

    /// The phone is told when what it is shown of the open project changed (`broadcastChange` after the
    /// Mac app's `saveMarks`, `writeSettings`, `reloadCandidates`, …).
    fn sync_link(&self) {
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

    /// The 완성본 the phone asked for (`buildMaster`), when its project is still the open one.
    fn start_link_master(&self) {
        let Some(asked) = self.link_master.lock().unwrap_or_else(|e| e.into_inner()).take() else { return };
        let _ = self.start_master(Some(&asked));
    }

    fn start_master(&self, asked: Option<&Path>) -> Result<Value> {
        let id = self.next_job();
        let (generation, root) = self.begin_load(|s| {
            if asked.is_some_and(|dir| dir != s.root) { return Err(CoreError::NoProject); }
            if s.app_jobs.values().any(|j| matches!(j, AppJob::Master)) {
                return Err(invalid("master already running"));
            }
            if s.app.rendering_mark_id().is_some() {
                s.app.say_key("이펙트 수정본을 만드는 중이에요. 끝나면 다시 눌러 주세요");
                return Err(invalid("effect render in progress"));
            }
            if !s.app.marks_written() { return Err(invalid("marks.json could not be saved")); }
            s.app.say_key("완성본 만드는 중…");
            s.absorb_own_writes();
            s.app_jobs.insert(id, AppJob::Master);
            Ok(s.root.clone())
        })?;
        self.spawn_registered(generation, id, vec!["master".into(), root.to_string_lossy().into_owned()])
    }

    // Undo the reservation on launch failure. A completed child can be polled immediately.
    fn spawn_registered(&self, generation: u64, id: u64, args: Vec<String>) -> Result<Value> {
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

    // MARK: the song screen

    fn song(&self, command: SongCommand) -> Result<Value> {
        let reply = self.with_session(|s| {
            let reply = song::run(&mut s.app, &mut s.transport, command);
            s.app.write_session_if_needed(&s.transport);
            s.absorb_own_writes();
            reply
        })?;
        self.drain_app();
        self.sync_link();
        Ok(reply)
    }

    /// What the song screen asked for meanwhile: audio read into slots (with the lock let go while it is
    /// read), then the engine commands started.
    fn drain_app(&self) {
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
        let Ok((generation, requests)) = self.begin_load(|s| Ok(s.app.take_engine_requests())) else { return };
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
            }).is_err() { return; }
            let _ = self.spawn_registered(generation, id, args);
        }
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

    // MARK: the project

    fn open_project(&self, dir: &Path) -> Result<Value> {
        let files = ProjectFiles::new(dir);
        let kind = files.read_checked::<ProjectKind>("project.json")?;
        if kind.as_ref().is_some_and(ProjectKind::is_beat) {
            return self.open_beat_project(dir);
        }
        let meta: ProjectMeta = files.read_checked("project.json")?.ok_or_else(|| CoreError::io(files.path("project.json"), std::io::Error::new(std::io::ErrorKind::NotFound, "no project.json: not a project folder")))?;
        if !(1..=384_000).contains(&meta.sample_rate) || !(1..=8).contains(&meta.channels) {
            return Err(CoreError::InvalidAudio { message: format!("project.json says {} Hz and {} channels", meta.sample_rate, meta.channels) });
        }
        if let Some(why) = refuse_relative(&meta.audio) {
            return Err(CoreError::InvalidName { name: meta.audio.clone(), why });
        }
        // the song is decoded with the lock let go: a snapshot asked for meanwhile still sees the old state
        let audio = Pcm::load(&files.path(&meta.audio), &cache::cache_dir(dir))?;
        if (audio.sample_rate() - meta.sample_rate as f64).abs() > 0.5 {
            return Err(CoreError::InvalidAudio { message: format!("{} is at {} Hz, project.json says {}", meta.audio, audio.sample_rate(), meta.sample_rate) });
        }
        let player = Arc::new(Player::with_output(audio.sample_rate(), audio.channels(), self.kind.clone()));
        if let Some(ms) = self.config.playhead_offset_ms {
            player.set_playhead_offset_ms(ms);
        }
        let duration = if meta.duration > 0.0 { meta.duration } else { audio.duration() };
        let frames = audio.frames();
        player.set_source(0, Some(audio));
        let mut transport = Transport::new(player, duration);
        // From the first read until the previous screen finishes saving, Link cannot
        // decide this directory is closed and start a competing read-modify-write.
        let _transition = self.project_access.transition.write().unwrap_or_else(|e| e.into_inner());
        // the song screen reads its files (markers, fixes, the 완성본); the audio it asks for is read below.
        // It is the same screen as before: the same song opened again keeps its undo, as on the Mac.
        let mut app = match self.lock().session.as_mut() {
            Some(old) => {
                old.app.release(&old.transport);
                std::mem::take(&mut old.app)
            }
            None => SongApp::new(),
        };
        if let Err(e) = app.open(dir, &mut transport) {
            // the song on screen stays: its screen goes back to it
            if let Some(old) = self.lock().session.as_mut() {
                let root = old.root.clone();
                let _ = app.open(&root, &mut old.transport);
                old.app = app;
            }
            self.drain_app();
            return Err(e);
        }

        // the files as they are now: only what changes after this is an event
        let mut files = files;
        for name in WATCHED_FILES {
            files.changed(name);
        }
        let session = Session {
            root: dir.to_path_buf(),
            files,
            meta,
            transport,
            looked: Instant::now(),
            peaks: HashMap::new(),
            spectrograms: HashMap::new(),
            app,
            app_jobs: HashMap::new(),
            retake: None,
            link_print: 0,
            link_revision: None,
        };
        let reply = json!({"project": session.state()["project"], "frames": frames});
        let (old, old_beat) = {
            let mut inner = self.lock();
            inner.session_gen += 1;
            (inner.session.replace(session), inner.beat.take())
        };
        drop(old_beat);
        if let Some(mut old) = old {
            // the song left is saved (its markers, its session) before its player ends, outside the lock
            old.app.close_project(&mut old.transport);
            if let Some(server) = self.link_server() {
                server.broadcast_change(Some(&slug_of(&old.root)));
            }
        }
        self.drain_app();
        self.sync_link();
        Ok(reply)
    }

    fn open_beat_project(&self, dir: &Path) -> Result<Value> {
        let mut beat = BeatApp::open(dir)?;
        if !(1..=384_000).contains(&beat.meta.sample_rate) || !(1..=8).contains(&beat.meta.channels) {
            return Err(CoreError::InvalidAudio { message: format!("beat project.json says {} Hz and {} channels", beat.meta.sample_rate, beat.meta.channels) });
        }
        for name in WATCHED_FILES { beat.files.changed(name); }
        let state = beat.state_json();
        let project = state["project"].clone();
        let _transition = self.project_access.transition.write().unwrap_or_else(|e| e.into_inner());
        self.close_project_locked();
        self.lock().beat = Some(beat);
        self.drain_app();
        self.sync_link();
        Ok(json!({"project": project, "kind": "beat", "beat": state}))
    }

    fn close_project(&self) {
        let _transition = self.project_access.transition.write().unwrap_or_else(|e| e.into_inner());
        self.close_project_locked();
    }

    fn close_project_locked(&self) {
        let (old, old_beat) = {
            let mut inner = self.lock();
            inner.session_gen += 1;
            (inner.session.take(), inner.beat.take())
        };
        if let Some(beat) = old_beat {
            beat.mixer.lock().unwrap_or_else(|e| e.into_inner()).pause();
            drop(beat);
        }
        if let Some(mut s) = old {
            s.app.close_project(&mut s.transport);
            s.transport.stop();
            if let Some(server) = self.link_server() {
                server.broadcast_change(Some(&slug_of(&s.root)));
            }
        }
    }

    /// Decodes or maps a project audio file with the lock let go.
    fn read_audio(&self, generation: u64, name: &str, channels: Option<usize>, sample_rate: Option<f64>) -> Result<Pcm> {
        let (path, cache_dir, rate) = self.with_current(generation, |s| Ok((s.path(name)?, cache::cache_dir(&s.root), s.player().sample_rate())))?;
        let raw = path.extension().is_some_and(|e| e.eq_ignore_ascii_case("f32"));
        let pcm = if raw {
            // an engine-owned raw file: never mapped where it is (the engine must be able to replace it)
            let channels = channels.ok_or_else(|| invalid("a raw float32 file needs its channel count"))?;
            Pcm::map_engine_file(&path, &cache_dir, channels, sample_rate.unwrap_or(rate))?
        } else {
            Pcm::load(&path, &cache_dir)?
        };
        if (pcm.sample_rate() - rate).abs() > 0.5 {
            // every slot is read at the same frame: another rate would play at another speed, off the song
            return Err(CoreError::InvalidAudio { message: format!("{name} is at {} Hz, the song at {rate}", pcm.sample_rate()) });
        }
        Ok(pcm)
    }

    fn load_slot(&self, slot: usize, name: &str, channels: Option<usize>, sample_rate: Option<f64>) -> Result<Value> {
        if slot >= SLOT_COUNT {
            return Err(invalid(format!("slot {slot} (there are {SLOT_COUNT})")));
        }
        let generation = self.lock().session_gen;
        let pcm = self.read_audio(generation, name, channels, sample_rate)?;
        let (frames, duration, ch) = (pcm.frames(), pcm.duration(), pcm.channels());
        self.with_current(generation, |s| {
            s.player().set_source(slot, Some(pcm));
            s.peaks.remove(&slot);
            s.spectrograms.remove(&slot);
            s.transport.selection_changed(); // the loudness-match level of the new audio
            Ok(json!({"slot": slot, "frames": frames, "duration": duration, "channels": ch}))
        })
    }

    fn load_stem(&self, index: usize, name: Option<&str>) -> Result<Value> {
        if index >= STEM_COUNT {
            return Err(invalid(format!("stem {index} (there are {STEM_COUNT})")));
        }
        let generation = self.lock().session_gen;
        let pcm = match name {
            Some(name) => Some(self.read_audio(generation, name, None, None)?),
            None => None,
        };
        let frames = pcm.as_ref().map(|p| p.frames());
        self.with_current(generation, |s| {
            s.transport.set_stem(index, pcm);
            Ok(json!({"index": index, "frames": frames}))
        })
    }

    // MARK: analysis

    fn compute_peaks(&self, slot: usize, block_size: usize) -> Result<Value> {
        let (generation, pcm) = self.begin_load(|s| s.slot(slot))?;
        let peaks = Arc::new(Peaks::compute(pcm.samples(), pcm.channels(), block_size)?);
        let reply = json!({"slot": slot, "blocks": peaks.mins.len(), "block_size": peaks.block_size, "frames": peaks.frames, "top": peaks.top});
        self.with_current(generation, |s| {
            if !s.slot(slot)?.same(&pcm) { return Err(invalid("slot changed during analysis")); }
            s.peaks.insert(slot, (pcm, peaks));
            Ok(reply)
        })
    }

    fn compute_spectrogram(&self, slot: usize, options: &SpectrogramOptions) -> Result<Value> {
        let (generation, pcm) = self.begin_load(|s| s.slot(slot))?;
        let sp = Arc::new(Spectrogram::compute(pcm.samples(), pcm.channels(), pcm.sample_rate(), options)?);
        let reply = json!({
            "slot": slot, "columns": sp.width, "rows": sp.rows, "tiles": sp.tile_count(), "tile_columns": Spectrogram::TILE_COLUMNS,
            "hop": sp.hop, "sample_rate": sp.sample_rate, "f_min": sp.f_min, "f_max": sp.f_max, "time_offset": sp.time_offset,
        });
        self.with_current(generation, |s| {
            if !s.slot(slot)?.same(&pcm) { return Err(invalid("slot changed during analysis")); }
            s.spectrograms.insert(slot, (pcm, sp));
            Ok(reply)
        })
    }

    /// The peaks computed for a slot, while the slot still holds the audio they were made from.
    pub fn peaks(&self, slot: usize) -> Result<Arc<Peaks>> {
        self.with_session(|s| {
            let now = s.player().source(slot);
            match s.peaks.get(&slot) {
                Some((of, peaks)) if now.is_some_and(|n| n.same(of)) => Ok(peaks.clone()),
                _ => Err(invalid(format!("no peaks for slot {slot}: ComputePeaks first (again after its audio changed)"))),
            }
        })
    }

    /// A tile of the spectrogram computed for a slot: its width, its rows and its pixels.
    pub fn spectrogram_tile(&self, slot: usize, tile: usize) -> Result<crate::analysis::spectrogram::TileView> {
        let sp = self.with_session(|s| {
            let now = s.player().source(slot);
            match s.spectrograms.get(&slot) {
                Some((of, sp)) if now.is_some_and(|n| n.same(of)) => Ok(sp.clone()),
                _ => Err(invalid(format!("no spectrogram for slot {slot}: ComputeSpectrogram first (again after its audio changed)"))),
            }
        })?;
        sp.view(tile).ok_or_else(|| invalid(format!("no tile {tile} for slot {slot}")))
    }

    // MARK: the engine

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

    fn run_engine(&self, args: Vec<String>, stdin: Option<String>, timeout_seconds: Option<f64>) -> Result<Value> {
        self.spawn_engine(self.next_job(), args, stdin, timeout_seconds)
    }

    fn next_job(&self) -> u64 {
        self.shared.next_job.fetch_add(1, Ordering::Relaxed)
    }

    fn spawn_engine(&self, id: u64, args: Vec<String>, stdin: Option<String>, timeout_seconds: Option<f64>) -> Result<Value> {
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
        let cancel = CancelHandle::new();
        self.shared.jobs.lock().unwrap_or_else(|e| e.into_inner()).insert(id, cancel.clone());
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
                Err(CoreError::io("a thread for the engine", e))
            }
        }
    }

    // MARK: what the caller polls

    /// The events since the last call, oldest first.
    ///
    /// The project's files are looked at here (no more often than `poll_ms`), not on a thread of the core's:
    /// which of them another process wrote since the last look. A file this handle wrote itself (`WriteJson`,
    /// or the song screen's own marks.json, app.json and session.json) is not reported: the one who wrote it
    /// knows. The song screen takes in what changed before the event is read (new fixes, AI markers, the
    /// engine's 완성본) and the `engine_done` of a command it asked for; the caller then reads `GetAppState`.
    pub fn poll_events(&self) -> Vec<Value> {
        let interval = self.config.poll_ms.unwrap_or(500);
        if interval > 0 {
            let mut inner = self.lock();
            if let Some(s) = inner.session.as_mut().filter(|s| s.looked.elapsed() >= Duration::from_millis(interval)) {
                s.looked = Instant::now();
                s.app.poll_files(&mut s.transport);
                s.app.write_session_if_needed(&s.transport);
                s.absorb_own_writes();
                let files = &mut s.files;
                let changed: Vec<&str> = WATCHED_FILES.into_iter().filter(|name| files.changed(name)).collect();
                if !changed.is_empty() {
                    self.shared.push(json!({"type": "files_changed", "dir": s.root.to_string_lossy(), "files": changed}));
                }
            } else if let Some(beat) = inner.beat.as_mut().filter(|b| b.looked.elapsed() >= Duration::from_millis(interval)) {
                beat.looked = Instant::now();
                let changed: Vec<&str> = WATCHED_FILES.into_iter().filter(|name| beat.files.changed(name)).collect();
                if changed.contains(&"beat.json") {
                    if let Some(value) = beat.files.read::<Value>("beat.json") {
                        if crate::model::guard_schema_version("beat.json", &value).is_ok() {
                            if let Ok(doc) = serde_json::from_value::<crate::model::beat::BeatDocument>(value) {
                                beat.doc = doc.sanitized();
                                beat.sync_mixer();
                            }
                        }
                    }
                }
                if changed.contains(&"beat_proposals.json") {
                    if let Some(file) = beat.files.read::<crate::model::beat::BeatProposalsFile>("beat_proposals.json") {
                        beat.proposals = file;
                    }
                }
                if !changed.is_empty() {
                    self.shared.push(json!({"type": "files_changed", "dir": beat.root.to_string_lossy(), "files": changed}));
                }
            }
        }
        let mut events: Vec<Value> = self.shared.events.lock().unwrap_or_else(|e| e.into_inner()).drain(..).collect();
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
        self.start_link_master();
        self.drain_app();
        self.sync_link();
        events
    }

    /// The transport as it is now. Follows the player first (the cursor while it plays; the moment it stops
    /// at the song's end, which is also an event).
    pub fn snapshot(&self) -> Snapshot {
        let mut inner = self.lock();
        inner.seq += 1;
        let seq = inner.seq;
        if let Some(beat) = inner.beat.as_ref() {
            let state = beat.mixer.lock().unwrap_or_else(|e| e.into_inner()).snapshot();
            return Snapshot { seq, time: state.time, duration: state.duration, level_l: state.level_l, level_r: state.level_r,
                playing: state.is_playing, project_open: true, sample_rate: crate::beat::schedule::SAMPLE_RATE, ..Snapshot::default() };
        }
        let Some(s) = inner.session.as_mut() else { return Snapshot { seq, ..Snapshot::default() } };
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

/// A handle is used from the UI thread and from workers at once: everything in it must be safe to share.
/// (The output device's stream, which is not, lives on the player's own device thread.)
const _: fn() = || {
    fn shared<T: Send + Sync>() {}
    shared::<Core>();
};

impl Drop for Core {
    fn drop(&mut self) {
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
        for (_, (_, job)) in self.retake_jobs.get_mut().unwrap_or_else(|e| e.into_inner()).drain() {
            if let AppJob::Retake { staged_wav, .. } = job {
                let _ = std::fs::remove_file(staged_wav);
            }
        }
        self.close_project();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::test_support::make_project;

    #[test]
    fn progress_coalesces_per_job_and_never_evicts_completions_or_state() {
        let core = Core::new(r#"{"output":"headless"}"#).unwrap();
        let queue = &core.shared;
        queue.push(json!({"type":"engine_done","job":1,"ok":true}));
        queue.push(json!({"type":"files_changed","files":["marks.json"]}));
        for n in 0..EVENT_LIMIT * 2 {
            queue.push(json!({"type":"engine_progress","job":2 + n % 2,"line":n}));
        }
        let events = core.poll_events();
        assert_eq!(events.len(), 4);
        assert_eq!(events[0]["job"], 1);
        assert_eq!(events[1]["type"], "files_changed");
        assert_eq!(events[2]["line"], EVENT_LIMIT * 2 - 2);
        assert_eq!(events[3]["line"], EVENT_LIMIT * 2 - 1);
        for n in 0..=EVENT_LIMIT { queue.push(json!({"type":"engine_done","job":n})); }
        queue.push(json!({"type":"engine_progress","job":99}));
        let events = core.poll_events();
        assert_eq!(events.len(), EVENT_LIMIT + 1);
        assert!(events.iter().enumerate().all(|(n, e)| e["job"] == n && e["type"] == "engine_done"));
    }

    #[test]
    fn stale_load_cannot_publish_audio_or_analysis_after_close_and_reopen() {
        let project = make_project("stale-load");
        let core = Core::new(r#"{"output":"headless"}"#).unwrap();
        core.open_project(project.path()).unwrap();
        let (generation, pcm) = core.begin_load(|s| s.slot(0)).unwrap();
        let peaks = Arc::new(Peaks::compute(pcm.samples(), pcm.channels(), 128).unwrap());
        core.close_project();
        assert!(core.with_current(generation, |_| Ok(())).is_err());
        core.open_project(project.path()).unwrap();
        assert!(core.with_current(generation, |s| {
            s.player().set_source(1, Some(pcm.clone()));
            s.peaks.insert(0, (pcm, peaks));
            Ok(())
        }).is_err());
        assert!(core.peaks(0).is_err());
        assert!(core.with_session(|s| s.slot(1)).is_err());
        let reopened = core.lock().session_gen;
        core.open_project(project.path()).unwrap();
        assert!(core.with_current(reopened, |_| Ok(())).is_err());
    }

    #[test]
    fn idle_link_polls_skip_fingerprints_but_marker_changes_are_detected() {
        let project = make_project("revision");
        let core = Core::new(r#"{"output":"headless","poll_ms":0}"#).unwrap();
        core.open_project(project.path()).unwrap();
        core.run(Command::StartLink {
            bind_host: Some("127.0.0.1".into()), allow_lan: None, port: Some(0),
            token_store_path: Some(project.join("link.json").to_string_lossy().into_owned()),
            cache_dir: Some(project.join("cache").to_string_lossy().into_owned()),
            server_name: None, pairing_seconds: Some(0.0), keepalive_seconds: None, transcoder: None,
        }).unwrap();
        let revision = core.with_session(|s| {
            s.link_print = 0;
            Ok(s.link_revision)
        }).unwrap();
        core.poll_events();
        core.with_session(|s| {
            assert_eq!(s.link_revision, revision);
            assert_eq!(s.link_print, 0, "idle polling recomputed the fingerprint");
            Ok(())
        }).unwrap();
        core.run(Command::Song(SongCommand::AddMark)).unwrap();
        core.with_session(|s| {
            assert_ne!(s.link_revision, revision);
            assert_eq!(s.link_print, link_print(&s.app));
            Ok(())
        }).unwrap();
    }
}
