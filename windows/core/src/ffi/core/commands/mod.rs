//! The commands of the JSON entry point: [`Command`] for a song and everything that is not a beat's,
//! [`BeatCommand`] for the beat editor. `run` only says which command goes where; what each does is in the
//! file of its subject.

use std::path::Path;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::analysis::Peaks;
use crate::error::Result;
use crate::ffi::song::{self, SongCommand};

use super::Core;

mod analysis;
mod beat;
mod engine;
mod link;
mod project;
mod retake;
mod transport;

pub use self::beat::BeatCommand;

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub struct AllowedStaleMark {
    pub mark_id: String,
    pub candidate_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate_file: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub struct ExpectedMasterChoice {
    pub mark_id: String,
    pub candidate_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate_file: Option<String>,
}

/// What the caller asks for. `{"type":"Seek","time":12.5}`.
#[derive(Debug, Deserialize)]
#[serde(tag = "type", deny_unknown_fields)]
pub enum Command {
    // the project
    OpenProject { dir: String, #[serde(default)] force: bool },
    CreateBeat { title: String, #[serde(default)] template: Option<String>, #[serde(default)] dir: Option<String> },
    CloseProject { #[serde(default)] force: bool },
    /// Flushes any pending edits to disk (`marks.json` for Song; Beat persists synchronously).
    FlushProject,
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
    StartMaster {
        #[serde(default)]
        allow_stale: bool,
        #[serde(default)]
        export_folder: Option<String>,
        #[serde(default)]
        expected_settings: Option<crate::model::MasterSettings>,
        #[serde(default)]
        allowed_stale_marks: Option<Vec<AllowedStaleMark>>,
        #[serde(default)]
        expected_choices: Option<Vec<ExpectedMasterChoice>>,
    },
    /// Starts an engine command and answers at once with its job number; its lines and its end come as events.
    RunEngine {
        args: Vec<String>,
        #[serde(default)]
        stdin: Option<String>,
        #[serde(default)]
        timeout_seconds: Option<f64>,
    },
    CancelEngine { job: u64 },
    /// Custom external stem separation runner registry (`stem_runners.json` in user settings).
    ListStemRunners,
    SaveStemRunner { runner: Value },
    DeleteStemRunner { id: String },
    ResetStemRunners {
        #[serde(default)]
        expected_sha256: Option<String>,
    },
    // a headless output only
    /// Pulls `frames` device frames through the player now, as a device would.
    Pump { frames: usize },
    /// The output device went away and one with this format took its place.
    SimulateDeviceChange { sample_rate: f64, channels: usize },
    // AfterTake Link (the iPhone app)
    /// Starts the Link server (answers with [`crate::link::LinkStatus`]); already running, answers its status.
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
    /// The song screen's commands ([`SongCommand`]: `AddMark`, `Choose`, `GetAppState`, …).
    #[serde(untagged)]
    Song(SongCommand),
}

impl Core {
    pub(in crate::ffi::core) fn run(&self, command: Command) -> Result<Value> {
        use Command as C;
        match command {
            // the project (project.rs; opening and closing in ../open.rs)
            C::OpenProject { dir, force } => self.open_project_with_force(Path::new(&dir), force),
            C::CreateBeat { title, template, dir } => self.create_beat(title, template, dir),
            C::CloseProject { force } => {
                self.close_project(force)?;
                Ok(json!({}))
            }
            C::FlushProject => self.flush_project(),
            C::ReadJson { name } => self.read_json(name),
            C::WriteJson { name, value } => self.write_json(name, value),
            C::LoadAudioSlot { slot, path, channels, sample_rate } => self.load_slot(slot, &path, channels, sample_rate),
            C::ClearAudioSlot { slot } => self.clear_audio_slot(slot),
            C::LoadStem { index, path } => self.load_stem(index, path.as_deref()),
            // the transport (transport.rs)
            C::Play => self.play(),
            C::Pause => self.pause(),
            C::TogglePlay => self.toggle_play(),
            C::Seek { time } => self.seek(time),
            C::ClickTo { time } => self.click_to(time),
            C::GoToStart => self.go_to_start(),
            C::SetActive { slot, difference } => self.set_active(slot, difference),
            C::SetLoop { range, looping } => self.set_loop(range, looping),
            C::SetSelection { range } => self.set_selection(range),
            C::SetMark { range } => self.set_mark(range),
            C::SetLoudnessMatch { on } => self.set_loudness_match(on),
            C::SetSpeed { rate } => self.set_speed(rate),
            C::SetBandSolo { band } => self.set_band_solo(band),
            C::SetStemMix { solo, mute } => self.set_stem_mix(solo, mute),
            C::SetPlayheadOffset { ms } => self.set_playhead_offset(ms),
            C::SetEasy { on } => self.set_easy(on),
            C::LevelsAt { time } => self.levels_at(time),
            C::GetState => self.get_state(),
            // analysis (analysis.rs)
            C::ComputePeaks { slot, block_size } => self.compute_peaks(slot, block_size.unwrap_or(Peaks::BLOCK_SIZE)),
            C::ComputeSpectrogram { slot, fft_size, hop, rows, f_min, f_max, floor_db } => {
                self.compute_spectrogram(slot, &analysis::spectrogram_options(fft_size, hop, rows, f_min, f_max, floor_db))
            }
            // the engine (engine.rs)
            C::StartMaster { allow_stale, export_folder, expected_settings, allowed_stale_marks, expected_choices } => {
                self.start_master(None, allow_stale, export_folder, expected_settings, allowed_stale_marks, expected_choices)
            }
            C::RunEngine { args, stdin, timeout_seconds } => self.run_engine(args, stdin, timeout_seconds),
            C::CancelEngine { job } => self.cancel_engine(job),
            C::ListStemRunners => self.list_stem_runners(),
            C::SaveStemRunner { runner } => self.save_stem_runner(runner),
            C::DeleteStemRunner { id } => self.delete_stem_runner(&id),
            C::ResetStemRunners { expected_sha256 } => self.reset_stem_runners(expected_sha256.as_deref()),
            // a headless output only (transport.rs)
            C::Pump { frames } => self.pump(frames),
            C::SimulateDeviceChange { sample_rate, channels } => self.simulate_device_change(sample_rate, channels),
            // AfterTake Link (link.rs)
            C::StartLink { bind_host, allow_lan, port, token_store_path, cache_dir, server_name, pairing_seconds, keepalive_seconds, transcoder } => {
                self.start_link(link::StartLink { bind_host, allow_lan, port, token_store_path, cache_dir, server_name, pairing_seconds, keepalive_seconds, transcoder })
            }
            C::StopLink => self.stop_link(),
            C::GetLinkStatus => self.get_link_status(),
            C::RotateLinkPin { pairing_seconds } => self.rotate_link_pin(pairing_seconds),
            C::OpenLinkPairing { seconds } => self.open_link_pairing(seconds),
            C::CloseLinkPairing => self.close_link_pairing(),
            C::RevokeLinkDevices { device_id } => self.revoke_link_devices(device_id),
            // Vocal Retake (retake.rs)
            C::StartRetakeSession { mark } => self.start_retake_session(mark),
            C::RetakeGetState => self.retake_get_state(),
            C::RetakeRecordStart { latency_ms } => self.retake_record_start(latency_ms),
            C::RetakeRecordStop => self.retake_record_stop(),
            C::RetakeImportTake { path } => self.retake_import_take(path),
            C::RetakeUpdate { active_take_id, gain_db, latency_comp_ms, tail_fade_ms, room_blend } => {
                self.retake_update(active_take_id, gain_db, latency_comp_ms, tail_fade_ms, room_blend)
            }
            C::RetakeDeleteTake { id } => self.retake_delete_take(id),
            C::RetakePreview { solo } => self.retake_preview(solo),
            C::RetakeCommit => self.retake_commit(),
            C::RetakeClose => self.retake_close(),
            // the song screen (../../song.rs)
            C::Song(command) => self.song(command),
        }
    }

    // MARK: the song screen

    fn song(&self, command: SongCommand) -> Result<Value> {
        let (generation, pre_reserved, run_result, own_reserved) = {
            let mut inner = self.lock();
            let generation = inner.session_gen;
            let s = inner.session.as_mut().ok_or(crate::error::CoreError::NoProject)?;
            let pre_reserved = Self::reserve_engine_requests(s, || self.next_job());
            let is_state = matches!(command, SongCommand::GetAppState);
            let mut run_result = song::run(&mut s.app, &mut s.transport, command);
            if is_state {
                if let Ok(ref mut value) = run_result {
                    if let Some(stems) = value.get_mut("stems").and_then(Value::as_object_mut) {
                        stems.insert("solo".into(), json!(s.transport.soloed_indices()));
                        stems.insert("mute".into(), json!(s.transport.muted_indices()));
                        stems.insert("loaded".into(), json!(s.transport.loaded_stem_indices()));
                    }
                }
            }
            s.app.sync_deck_if_needed(&mut s.transport);
            s.app.write_session_if_needed(&s.transport);
            let own_reserved = Self::reserve_engine_requests(s, || self.next_job());
            s.absorb_own_writes();
            (generation, pre_reserved, run_result, own_reserved)
        };
        let pre_jobs = self.spawn_reserved(generation, pre_reserved);
        let (own_jobs, own_errors) = self.spawn_reserved_detailed(generation, own_reserved);
        self.drain_loads();
        self.sync_link();
        let mut reply = run_result?;
        let mut all_jobs = pre_jobs;
        all_jobs.extend(own_jobs.iter().copied());
        if let Some(map) = reply.as_object_mut() {
            if own_jobs.len() == 1 {
                map.entry("job").or_insert_with(|| json!(own_jobs[0]));
            }
            if all_jobs.len() > 1 || (own_jobs.is_empty() && !all_jobs.is_empty()) {
                map.entry("jobs").or_insert_with(|| json!(all_jobs));
            }
            if own_jobs.is_empty() && !own_errors.is_empty() {
                if map.contains_key("started") {
                    map.insert("started".into(), json!(false));
                }
                map.entry("launch_error").or_insert_with(|| super::error_value(&own_errors[0]));
            }
        }
        Ok(reply)
    }
}
