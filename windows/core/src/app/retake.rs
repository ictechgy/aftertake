//! Vocal Retake: backing + old vocal splice engine, take management, and engine commit (`SongVocalRetake.swift`).

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use serde_json::{json, Value};

use crate::audio::input::{resample_mono, AudioInput, CaptureStatus};
use crate::audio::pcm::{wav, Pcm};
use crate::audio::{OutputKind, Player};
use crate::error::{CoreError, Result};
use crate::files::{atomic, cache};
use crate::model::stems::LicenseTier;
use crate::model::{Mark, ProjectMeta, StemsFile};

pub const RETAKE_SAMPLE_RATE: f64 = 48_000.0;
pub const VOICE_FADE_FRAMES: usize = 480;
pub const MAX_RETAKE_FRAMES: usize = 48_000 * 600;
pub const MAX_TAKES: usize = 16;

const SEED: u64 = 0x5EED_A17E;

fn retake_err(msg: impl Into<String>) -> CoreError {
    CoreError::InvalidArgument { message: msg.into() }
}

fn audio_err(msg: impl Into<String>) -> CoreError {
    CoreError::InvalidAudio { message: msg.into() }
}

/// Safe `stems/<file>.wav` basename without path traversal.
fn stem_wav_name(part_file: Option<&str>) -> Option<String> {
    let raw = part_file?.strip_prefix("stems/")?;
    if raw.is_empty()
        || !raw.ends_with(".wav")
        || raw.contains('/')
        || raw.contains('\\')
        || raw.contains('\0')
        || raw == "."
        || raw == ".."
    {
        return None;
    }
    Some(raw.to_string())
}

/// The sample-locked split eligible for Vocal Retake.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RetakeSplit {
    pub backing: Vec<String>,
    pub vocals: String,
    pub generation: Option<String>,
    pub license_tier: LicenseTier,
}

impl RetakeSplit {
    pub fn generation_from_filename(name: &str) -> Option<String> {
        let stem = name.strip_suffix(".wav")?;
        let (_, tag) = stem.rsplit_once('-')?;
        (tag.len() == 6 && tag.chars().all(|c| c.is_ascii_hexdigit())).then(|| tag.to_string())
    }

    pub fn from_stems(stems: Option<&StemsFile>, audio_hash: Option<&str>) -> Option<RetakeSplit> {
        let stems = stems?;
        let source = stems.source.as_ref()?;
        let tier = source.license_tier();
        if tier == LicenseTier::AuthorRestricted {
            return None;
        }
        let provider = source.provider.as_deref().unwrap_or("");
        let is_beat = provider == "aftertake-beat";
        if source.is_local_split() {
            if !matches!(tier, LicenseTier::Cleared | LicenseTier::DatasetNotice) {
                return None;
            }
        } else if is_beat {
            if tier != LicenseTier::Cleared {
                return None;
            }
        } else if source.is_external_split() && source.clip_id.is_none() {
            // external lossless stems without clip_id
        } else {
            return None;
        }
        if source.sample_locked != Some(true) {
            return None;
        }
        if source.is_local_split() || is_beat {
            if source.residual_rms_db.unwrap_or(-120.0) >= -100.0 {
                return None;
            }
            if let (Some(a), Some(b)) = (stems.audio_sha256.as_deref(), audio_hash) {
                if a != b {
                    return None;
                }
            }
        } else {
            let res = source.residual_rms_db?;
            if res >= -100.0 {
                return None;
            }
            if let Some(expected) = audio_hash {
                if stems.audio_sha256.as_deref() != Some(expected) {
                    return None;
                }
            }
        }

        let present = stems.present();
        let voice = present.iter().find(|p| p.part == "vocals")?;
        if voice.pitch_ok != Some(true) || voice.fix == Some(false) || voice.silent == Some(true) {
            return None;
        }
        let vocals = stem_wav_name(voice.file.as_deref())?;

        let mut backing = Vec::new();
        let mut seen = BTreeSet::new();
        for part in present {
            if part.part == "vocals" {
                continue;
            }
            if part.silent != Some(true) && (part.pitch_ok == Some(false) || part.fix == Some(false)) {
                return None;
            }
            let name = stem_wav_name(part.file.as_deref())?;
            if name == vocals || !seen.insert(name.clone()) {
                return None;
            }
            backing.push(name);
        }
        if backing.is_empty() {
            return None;
        }
        let generation = stems
            .generation
            .clone()
            .or_else(|| Self::generation_from_filename(&vocals));
        Some(RetakeSplit { backing, vocals, generation, license_tier: tier })
    }
}

/// Recording/splice window in 48 kHz frames (`[max(0, start - 2s), min(dur, end + 1s)]`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RetakeWindow {
    pub first_frame: usize,
    pub frame_count: usize,
    pub target_start: usize,
    pub target_end: usize,
}

impl RetakeWindow {
    fn frames_at(seconds: f64) -> usize {
        (seconds * RETAKE_SAMPLE_RATE).round().max(0.0) as usize
    }

    pub fn offset_seconds(&self) -> f64 {
        (self.first_frame as f64) / RETAKE_SAMPLE_RATE
    }

    pub fn duration_seconds(&self) -> f64 {
        (self.frame_count as f64) / RETAKE_SAMPLE_RATE
    }

    pub fn new(mark: &Mark, duration: f64) -> Result<RetakeWindow> {
        if !duration.is_finite()
            || duration <= 0.0
            || mark.start < 0.0
            || mark.end > duration
            || mark.end <= mark.start
            || mark.is_point()
        {
            return Err(retake_err("녹음한 마커가 바뀌었어요. 구간을 다시 확인해 주세요."));
        }
        let first_frame = Self::frames_at((mark.start - 2.0).max(0.0));
        let end_frame = Self::frames_at(duration.min(mark.end + 1.0));
        if end_frame <= first_frame {
            return Err(audio_err("retake window is empty"));
        }
        let frame_count = end_frame - first_frame;
        let mark_start = Self::frames_at(mark.start);
        let mark_end = Self::frames_at(mark.end);
        let target_start = mark_start.saturating_sub(first_frame);
        let target_end = mark_end.saturating_sub(first_frame).min(frame_count);
        if frame_count > MAX_RETAKE_FRAMES || target_end.saturating_sub(target_start) <= 2 {
            return Err(audio_err("retake marker range is too short or too large"));
        }
        Ok(RetakeWindow { first_frame, frame_count, target_start, target_end })
    }
}

/// Tail crossfade and subtle stereo early-reflection room blend for Vocal Retake splices.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RetakeSplice {
    pub tail_fade_ms: f64,
    pub room_blend: f64,
}

impl Default for RetakeSplice {
    fn default() -> Self {
        RetakeSplice { tail_fade_ms: 80.0, room_blend: 0.0 }
    }
}

impl RetakeSplice {
    pub fn tail_frames(&self, target_len: usize) -> usize {
        let ms = if self.tail_fade_ms.is_finite() {
            self.tail_fade_ms.clamp(10.0, 150.0)
        } else {
            80.0
        };
        let frames = ((ms * RETAKE_SAMPLE_RATE / 1000.0).round() as usize).max(1);
        frames.min(target_len.saturating_sub(1)).max(1)
    }

    pub fn blend(&self) -> f32 {
        if self.room_blend.is_finite() {
            self.room_blend.clamp(0.0, 0.4) as f32
        } else {
            0.0
        }
    }
}

/// Fixed deterministic L/R room taps matching `SongVocalRetake.room`.
pub fn room_taps() -> [Vec<(usize, f32)>; 2] {
    let mut seed: u64 = SEED;
    let mut next = || -> f64 {
        seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        ((seed >> 11) as f64) / ((1u64 << 53) as f64)
    };
    let early: [[(f64, f32); 4]; 2] = [
        [(7.1, 0.42), (11.3, -0.30), (17.9, 0.22), (23.4, -0.16)],
        [(8.3, 0.40), (13.1, -0.28), (19.7, 0.21), (26.2, -0.15)],
    ];
    let mut channels = [Vec::new(), Vec::new()];
    for (ci, early_ch) in early.iter().enumerate() {
        let mut taps: Vec<(usize, f32)> = early_ch
            .iter()
            .map(|&(ms, g)| (((ms * RETAKE_SAMPLE_RATE / 1000.0).round() as usize).max(1), g))
            .collect();
        let mut ms = 20.0;
        while ms < 60.0 {
            ms += 0.8 + 1.6 * next();
            let sign = if next() < 0.5 { -1.0f32 } else { 1.0f32 };
            let gain = (0.12 * (-(ms - 20.0) / 18.0).exp()) as f32 * sign;
            taps.push((((ms * RETAKE_SAMPLE_RATE / 1000.0).round() as usize).max(1), gain));
        }
        let energy: f32 = taps.iter().map(|(_, g)| g * g).sum();
        let norm = energy.sqrt().max(1e-8);
        channels[ci] = taps.into_iter().map(|(d, g)| (d, g / norm)).collect();
    }
    channels
}

fn rise(distance: usize, over: usize) -> f32 {
    if distance == 0 {
        return 0.0;
    }
    if distance >= over {
        return 1.0;
    }
    (0.5 - 0.5 * (std::f64::consts::PI * (distance as f64) / (over as f64)).cos()) as f32
}

/// Renders the sample-locked splice of `backing + old_vocal` with `voice_mono` inside `[target_start, target_end)`.
#[allow(clippy::too_many_arguments)]
pub fn render_splice(
    backing: &[f32],
    old_vocal: &[f32],
    channels: usize,
    voice_mono: &[f32],
    target_start: usize,
    target_end: usize,
    gain_db: f64,
    latency_comp_ms: f64,
    splice: &RetakeSplice,
) -> Vec<f32> {
    let ch = channels.max(1);
    let frames = backing.len() / ch;
    if frames == 0 || old_vocal.len() < frames * ch {
        return Vec::new();
    }
    let t_start = target_start.min(frames);
    let t_end = target_end.min(frames).max(t_start);
    let target_len = t_end - t_start;
    if target_len < 2 {
        return backing.iter().zip(old_vocal).map(|(b, v)| (b + v).clamp(-1.0, 1.0)).collect();
    }

    let fade = ((target_len - 1) / 2).clamp(1, VOICE_FADE_FRAMES);
    let tail = splice.tail_frames(target_len);
    let gain = if gain_db.is_finite() {
        10f64.powf(gain_db.clamp(-12.0, 12.0) / 20.0) as f32
    } else {
        1.0
    };
    let shift_frames = if latency_comp_ms.is_finite() {
        (latency_comp_ms.clamp(-500.0, 500.0) * RETAKE_SAMPLE_RATE / 1000.0).round() as isize
    } else {
        0
    };

    let mut dry = vec![0.0f32; frames];
    for (i, d) in dry.iter_mut().enumerate().take(t_end).skip(t_start) {
        let src = (i as isize) + shift_frames;
        let sample = if src >= 0 && (src as usize) < voice_mono.len() {
            voice_mono[src as usize] * gain
        } else {
            0.0
        };
        let dist = (i - t_start).min(t_end - 1 - i);
        *d = rise(dist, fade) * sample;
    }

    let blend = splice.blend();
    let taps = (blend > 0.0).then(room_taps);
    let mut output = vec![0.0f32; frames * ch];
    for i in 0..frames {
        let old = if i <= t_start || i >= t_end.saturating_sub(1) {
            1.0
        } else {
            let from_start = i - t_start;
            let to_end = (t_end - 1) - i;
            1.0 - rise(from_start, tail).min(rise(to_end, fade))
        };
        for c in 0..ch {
            let j = i * ch + c;
            let mut mix = backing[j] + old * old_vocal[j] + dry[i];
            if let Some(ref room) = taps {
                let mut wet = 0.0f32;
                for &(delay, g) in &room[c % 2] {
                    if i >= delay {
                        wet += g * dry[i - delay];
                    }
                }
                mix += blend * wet;
            }
            output[j] = mix.clamp(-1.0, 1.0);
        }
    }
    output
}

#[derive(Debug, Clone)]
pub struct RetakeTake {
    pub id: String,
    pub file: PathBuf,
    pub duration_s: f64,
    pub peak: f32,
    pub latency_comp_ms: f64,
}

/// Active Vocal Retake workspace for one marker (`backing + old_vocal` pinned in memory, private temp dir, dedicated player).
pub struct RetakeSession {
    pub project: PathBuf,
    pub meta: ProjectMeta,
    pub mark: Mark,
    pub split: RetakeSplit,
    pub window: RetakeWindow,
    pub channels: usize,
    pub backing: Vec<f32>,
    pub old_vocal: Vec<f32>,
    pub temp_dir: PathBuf,
    pub takes: Vec<RetakeTake>,
    pub active_take_id: Option<String>,
    pub gain_db: f64,
    pub splice: RetakeSplice,
    input: Option<AudioInput>,
    capture_status: CaptureStatus,
    record_latency_ms: f64,
    record_preroll_samples: usize,
    player: Option<Player>,
    next_take: usize,
}

impl RetakeSession {
    fn load_window(stem_path: &Path, cache_dir: &Path, window: &RetakeWindow) -> Result<(Vec<f32>, usize)> {
        let pcm = Pcm::load(stem_path, cache_dir)?;
        let ch = pcm.channels().max(1);
        let rate = pcm.sample_rate();
        let src_start = ((window.first_frame as f64) * rate / RETAKE_SAMPLE_RATE).round() as usize;
        let src_len = ((window.frame_count as f64) * rate / RETAKE_SAMPLE_RATE).round() as usize;
        let total = pcm.frames();
        let mut out = vec![0.0f32; window.frame_count * ch];
        if (rate - RETAKE_SAMPLE_RATE).abs() < 0.5 {
            let avail = total.saturating_sub(src_start).min(window.frame_count);
            for i in 0..avail {
                for c in 0..ch {
                    out[i * ch + c] = pcm.sample(src_start + i, c);
                }
            }
            return Ok((out, ch));
        }
        let end = total.min(src_start + src_len + 2);
        for c in 0..ch {
            let slice: Vec<f32> = (src_start..end).map(|f| pcm.sample(f, c)).collect();
            let rs = resample_mono(&slice, rate, RETAKE_SAMPLE_RATE);
            for i in 0..window.frame_count.min(rs.len()) {
                out[i * ch + c] = rs[i];
            }
        }
        Ok((out, ch))
    }

    pub fn open(project: &Path, meta: &ProjectMeta, mark: &Mark, split: RetakeSplit) -> Result<RetakeSession> {
        let window = RetakeWindow::new(mark, meta.duration)?;
        let stems_dir = project.join("stems");
        let cache_dir = cache::cache_dir(project);
        let mut sum: Option<(Vec<f32>, usize)> = None;
        for name in &split.backing {
            let (part, ch) = Self::load_window(&stems_dir.join(name), &cache_dir, &window)?;
            match &mut sum {
                None => sum = Some((part, ch)),
                Some((into, cur_ch)) => {
                    if ch != *cur_ch || part.len() != into.len() {
                        return Err(audio_err("backing stem format mismatch"));
                    }
                    for (a, b) in into.iter_mut().zip(part.iter()) {
                        *a += *b;
                    }
                }
            }
        }
        let (backing, ch) = sum.ok_or_else(|| audio_err("no backing stems"))?;
        let (old_vocal, vocal_ch) = Self::load_window(&stems_dir.join(&split.vocals), &cache_dir, &window)?;
        if vocal_ch != ch || backing.len() != old_vocal.len() {
            return Err(audio_err("vocal stem format mismatch"));
        }
        let temp_dir = std::env::temp_dir().join(format!("aftertake-retake-{}", atomic::token()));
        std::fs::create_dir(&temp_dir).map_err(|source| CoreError::Io { path: temp_dir.clone(), source })?;
        Ok(RetakeSession {
            project: project.to_path_buf(),
            meta: meta.clone(),
            mark: mark.clone(),
            split,
            window,
            channels: ch,
            backing,
            old_vocal,
            temp_dir,
            takes: Vec::new(),
            active_take_id: None,
            gain_db: 0.0,
            splice: RetakeSplice::default(),
            input: None,
            capture_status: CaptureStatus::default(),
            record_latency_ms: 0.0,
            record_preroll_samples: 0,
            player: None,
            next_take: 0,
        })
    }

    pub fn is_recording(&self) -> bool {
        self.input.is_some()
    }

    pub fn input_peak(&self) -> f32 {
        self.input.as_ref().map_or(0.0, AudioInput::peak)
    }

    fn push_mono_take(&mut self, mono: Vec<f32>) -> Result<&RetakeTake> {
        if mono.len() < self.window.target_end {
            return Err(retake_err("마커 끝까지 불러야 테이크가 남아요."));
        }
        self.next_take += 1;
        let id = format!("t{}", self.next_take);
        let path = self.temp_dir.join(format!("take-{}.wav", self.next_take));
        wav::write_f32(&path, 1, RETAKE_SAMPLE_RATE as u32, &mono)?;
        let peak = mono.iter().fold(0.0f32, |m, v| m.max(v.abs()));
        let duration_s = (mono.len() as f64) / RETAKE_SAMPLE_RATE;
        self.takes.push(RetakeTake {
            id: id.clone(),
            file: path,
            duration_s,
            peak,
            latency_comp_ms: 0.0,
        });
        self.active_take_id = Some(id);
        Ok(self.takes.last().expect("pushed take"))
    }

    /// Starts live microphone capture while playing the backing window on a dedicated `Player`.
    pub fn record_start(&mut self, kind: OutputKind, latency_ms: f64) -> Result<()> {
        if self.input.is_some() {
            return Err(retake_err("already recording"));
        }
        if self.takes.len() >= MAX_TAKES {
            return Err(retake_err("take limit reached"));
        }
        self.stop_player();
        self.capture_status = CaptureStatus::default();
        // Prepare backing playback before opening the microphone so buffer construction never adds pre-roll skew.
        let pcm = Pcm::from_samples(self.channels, RETAKE_SAMPLE_RATE, self.backing.clone())?;
        let input = AudioInput::start().map_err(|_| retake_err("녹음을 시작하지 못했어요"))?;
        self.record_from_pcm(input, kind, latency_ms, pcm)
    }

    /// `record_start` once the microphone is open.
    #[cfg(test)]
    pub(super) fn record_from(&mut self, input: AudioInput, kind: OutputKind, latency_ms: f64) -> Result<()> {
        let pcm = Pcm::from_samples(self.channels, RETAKE_SAMPLE_RATE, self.backing.clone())?;
        self.record_from_pcm(input, kind, latency_ms, pcm)
    }

    fn record_from_pcm(&mut self, input: AudioInput, kind: OutputKind, latency_ms: f64, pcm: Pcm) -> Result<()> {
        let player = Player::with_output(RETAKE_SAMPLE_RATE, self.channels, kind);
        player.set_source(0, Some(pcm));
        player.seek(0.0);
        player.play();
        if let Some(err) = player.output_error() {
            player.pause();
            input.stop();
            self.record_preroll_samples = 0;
            return Err(audio_err(err));
        }
        self.record_preroll_samples = input.recorded_samples();
        self.record_latency_ms = if latency_ms.is_finite() { latency_ms.max(0.0) } else { 0.0 };
        self.player = Some(player);
        // The microphone can be over before the output is open. Kept, it would only stand in the way of the next recording.
        let status = input.status();
        if let Some(reason) = status.error() {
            self.stop_player();
            input.stop();
            self.capture_status = status;
            self.record_preroll_samples = 0;
            return Err(audio_err(reason));
        }
        self.input = Some(input);
        Ok(())
    }

    /// Stops live microphone capture and saves the recorded take when it reaches the end of the mark.
    pub fn record_stop(&mut self) -> Result<&RetakeTake> {
        self.stop_player();
        let Some(input) = self.input.take() else {
            return Err(retake_err("not recording"));
        };
        let (raw, rate, status) = input.stop();
        let preroll = self.record_preroll_samples;
        self.record_preroll_samples = 0;
        self.capture_status = status;
        if let Some(reason) = status.error() { return Err(audio_err(reason)); }
        let start = preroll.min(raw.len());
        self.record_stop_samples(&raw[start..], rate, self.record_latency_ms)
    }

    /// Saves already-captured mono samples (`rate` Hz, `latency_ms` trimmed), validating target coverage.
    pub fn record_stop_samples(&mut self, samples: &[f32], sample_rate: f64, latency_ms: f64) -> Result<&RetakeTake> {
        let mut mono = resample_mono(samples, sample_rate, RETAKE_SAMPLE_RATE);
        let trim = ((latency_ms.max(0.0) * RETAKE_SAMPLE_RATE / 1000.0).round() as usize).min(mono.len());
        if trim > 0 {
            mono.drain(..trim);
        }
        self.push_mono_take(mono)
    }

    /// Imports an external WAV take file (downmixed to mono and resampled to 48 kHz).
    pub fn import_take_wav(&mut self, wav_path: &Path) -> Result<&RetakeTake> {
        if self.takes.len() >= MAX_TAKES {
            return Err(retake_err("take limit reached"));
        }
        let pcm = Pcm::load(wav_path, &self.temp_dir).map_err(|_| retake_err("녹음을 저장하지 못했어요"))?;
        let ch = pcm.channels().max(1);
        let frames = pcm.frames();
        if frames == 0 {
            return Err(retake_err("마커 끝까지 불러야 테이크가 남아요."));
        }
        let mut mono = Vec::with_capacity(frames);
        let inv = 1.0 / (ch as f32);
        for f in 0..frames {
            let mut sum = 0.0f32;
            for c in 0..ch {
                sum += pcm.sample(f, c);
            }
            mono.push(sum * inv);
        }
        let rs = resample_mono(&mono, pcm.sample_rate(), RETAKE_SAMPLE_RATE);
        self.push_mono_take(rs)
    }

    pub fn update(
        &mut self,
        active_take_id: Option<&str>,
        gain_db: Option<f64>,
        latency_comp_ms: Option<f64>,
        tail_fade_ms: Option<f64>,
        room_blend: Option<f64>,
    ) {
        if let Some(id) = active_take_id {
            if self.takes.iter().any(|t| t.id == id) {
                self.active_take_id = Some(id.to_string());
            }
        }
        if let Some(g) = gain_db.filter(|v| v.is_finite()) {
            self.gain_db = g.clamp(-12.0, 12.0);
        }
        if let Some(lc) = latency_comp_ms.filter(|v| v.is_finite()) {
            let clamped = lc.clamp(-500.0, 500.0);
            if let Some(active_id) = &self.active_take_id {
                if let Some(t) = self.takes.iter_mut().find(|t| &t.id == active_id) {
                    t.latency_comp_ms = clamped;
                }
            }
        }
        if let Some(tf) = tail_fade_ms.filter(|v| v.is_finite()) {
            self.splice.tail_fade_ms = tf.clamp(10.0, 150.0);
        }
        if let Some(rb) = room_blend.filter(|v| v.is_finite()) {
            self.splice.room_blend = rb.clamp(0.0, 0.4);
        }
    }

    pub fn delete_take(&mut self, id: &str) -> bool {
        let Some(idx) = self.takes.iter().position(|t| t.id == id) else {
            return false;
        };
        let removed = self.takes.remove(idx);
        let _ = std::fs::remove_file(&removed.file);
        if self.active_take_id.as_deref() == Some(id) {
            self.active_take_id = self.takes.last().map(|t| t.id.clone());
        }
        true
    }

    fn active_take(&self) -> Result<&RetakeTake> {
        let id = self
            .active_take_id
            .as_deref()
            .ok_or_else(|| retake_err("컴프를 병합하지 못했어요"))?;
        self.takes
            .iter()
            .find(|t| t.id == id)
            .ok_or_else(|| retake_err("컴프를 병합하지 못했어요"))
    }

    /// Renders either the solo vocal take or the full spliced window mix.
    pub fn render_active(&self, solo: bool) -> Result<Vec<f32>> {
        let take = self.active_take()?;
        let pcm = Pcm::load(&take.file, &self.temp_dir).map_err(|_| retake_err("컴프를 병합하지 못했어요"))?;
        let shift = (take.latency_comp_ms * RETAKE_SAMPLE_RATE / 1000.0).round() as isize;
        if pcm.frames() < self.window.target_end.saturating_add_signed(shift.max(0))
            || self.window.target_start.checked_add_signed(shift).is_none()
            || (pcm.sample_rate() - RETAKE_SAMPLE_RATE).abs() > 0.5 {
            return Err(retake_err("마커 끝까지 불러야 테이크가 남아요."));
        }
        let mono: Vec<f32> = (0..pcm.frames()).map(|f| pcm.sample(f, 0)).collect();
        if solo {
            let gain = 10f64.powf(self.gain_db.clamp(-12.0, 12.0) / 20.0) as f32;
            let mut out = vec![0.0f32; self.window.frame_count * self.channels];
            for i in 0..self.window.frame_count.min(mono.len()) {
                let s = (mono[i] * gain).clamp(-1.0, 1.0);
                for c in 0..self.channels {
                    out[i * self.channels + c] = s;
                }
            }
            return Ok(out);
        }
        Ok(render_splice(
            &self.backing,
            &self.old_vocal,
            self.channels,
            &mono,
            self.window.target_start,
            self.window.target_end,
            self.gain_db,
            take.latency_comp_ms,
            &self.splice,
        ))
    }

    pub fn preview(&mut self, kind: OutputKind, solo: bool) -> Result<()> {
        if self.input.is_some() {
            return Err(retake_err("stop recording before previewing"));
        }
        let samples = self.render_active(solo)?;
        let pcm = Pcm::from_samples(self.channels, RETAKE_SAMPLE_RATE, samples)?;
        self.stop_player();
        let player = Player::with_output(RETAKE_SAMPLE_RATE, self.channels, kind);
        player.set_source(0, Some(pcm));
        player.seek(0.0);
        player.play();
        self.player = Some(player);
        Ok(())
    }

    pub fn stop_player(&mut self) {
        if let Some(p) = self.player.take() {
            p.pause();
            p.seek(0.0);
        }
    }

    pub fn export_commit_wav(&self) -> Result<PathBuf> {
        let samples = self.render_active(false)?;
        // The engine job outlives the dialog. Write through the exclusively created handle.
        let out = std::env::temp_dir().join(format!("aftertake-retake-commit-{}.wav", atomic::token()));
        let file = std::fs::OpenOptions::new().write(true).create_new(true).open(&out)
            .map_err(|e| CoreError::io(&out, e))?;
        if let Err(e) = wav::write_f32_to(file, self.channels, RETAKE_SAMPLE_RATE as u32, &samples) {
            let _ = std::fs::remove_file(&out);
            return Err(CoreError::io(&out, e));
        }
        Ok(out)
    }

    pub fn commit_args(&self, wav_path: &Path) -> Vec<String> {
        let mut args = vec![
            "add-candidate".into(),
            self.project.to_string_lossy().into_owned(),
            wav_path.to_string_lossy().into_owned(),
            "--label".into(),
            "직접 부른 목소리".into(),
            "--mark".into(),
            self.mark.id.clone(),
            "--offset".into(),
            format!("{}", self.window.offset_seconds()),
            "--no-align".into(),
            "--xfade-ms".into(),
            "0".into(),
            "--retake-range".into(),
            format!("{}", self.mark.start),
            format!("{}", self.mark.end),
        ];
        if let Some(gen) = &self.split.generation {
            args.push("--stem-generation".into());
            args.push(gen.clone());
        }
        args.push("--json".into());
        args
    }

    pub fn state_json(&self) -> Value {
        let capture = self.input.as_ref().map_or(self.capture_status, AudioInput::status);
        let takes: Vec<Value> = self
            .takes
            .iter()
            .map(|t| {
                json!({
                    "id": t.id,
                    "duration_s": t.duration_s,
                    "peak": t.peak,
                    "latency_comp_ms": t.latency_comp_ms,
                })
            })
            .collect();
        json!({
            "active": true,
            "mark_id": self.mark.id,
            "window_offset": self.window.offset_seconds(),
            "window_duration": self.window.duration_seconds(),
            "target_start_s": self.mark.start,
            "target_end_s": self.mark.end,
            "license_tier": self.split.license_tier.as_str(),
            "recording": self.is_recording() && capture.error().is_none() && !capture.limit_reached(),
            "capture_error": capture.error(),
            "capture_limit_reached": capture.limit_reached(),
            "playing": self.player.as_ref().is_some_and(Player::is_playing),
            "input_peak": self.input_peak(),
            "gain_db": self.gain_db,
            "tail_fade_ms": self.splice.tail_fade_ms,
            "room_blend": self.splice.room_blend,
            "active_take_id": self.active_take_id,
            "takes": takes,
        })
    }
}

impl Drop for RetakeSession {
    fn drop(&mut self) {
        self.stop_player();
        if let Some(input) = self.input.take() {
            let _ = input.stop();
        }
        let _ = std::fs::remove_dir_all(&self.temp_dir);
    }
}

impl super::SongApp {
    pub fn retake_split(&self) -> Option<RetakeSplit> {
        let hash = self.meta.as_ref().and_then(|m| m.audio_sha256.as_deref());
        RetakeSplit::from_stems(self.stems.as_ref(), hash)
    }

    pub fn retake_finished(&mut self, mark_id: &str, ok: bool, output: &str, deck: &mut dyn super::Deck) {
        self.reload_candidates(deck);
        let result = serde_json::from_str::<Value>(output).ok().or_else(|| {
            output.lines().rev().filter_map(|line| serde_json::from_str::<Value>(line).ok())
                .find(|v| v["id"].is_string())
        });
        let id = result.as_ref().and_then(|v| v["id"].as_str());
        let candidate = self.candidates.iter().rev()
            .find(|c| c.mark_id.as_deref() == Some(mark_id) && id.is_none_or(|wanted| c.id == wanted))
            .map(|c| c.id.clone());
        if let Some(candidate) = candidate.filter(|_| ok) {
            self.select_mark_with(Some(mark_id), false, false, deck);
            self.listen_to(Some(&candidate), Some(mark_id), Some(false), true, deck);
        } else {
            self.say_key("수정본을 읽지 못했어요");
        }
    }
}
