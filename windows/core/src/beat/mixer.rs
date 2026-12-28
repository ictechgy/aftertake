//! Precompiled beat events and fixed-capacity real-time mixer.

use std::sync::{Arc, Mutex};

use serde_json::Value;

use crate::model::beat::BeatDocument;

use super::schedule::{Schedule, ScheduledEvent, SAMPLE_RATE};
use super::synth::{VoiceKind, VoicePool};

const ROOM_FRAMES: usize = 24_013;
const VOICE_SEED: u32 = 0x51a7_1e5d;

#[derive(Debug, Clone)]
pub struct RowMix {
    pub id: String,
    pub sound: String,
    pub kind: VoiceKind,
    pub gain_db: f64,
    pub gain: f32,
    pub pan: f32,
    pub mute: bool,
    pub solo: bool,
    pub room_send: f32,
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct BeatSnapshot {
    pub is_playing: bool,
    pub frame: u64,
    pub time: f64,
    pub duration: f64,
    pub current_bar: u64,
    pub current_step: u8,
    pub level_l: f64,
    pub level_r: f64,
}

/// The immutable event stream is built on the control thread. Voices and mutable
/// channel strips live outside it so the audio callback never releases a plan.
struct CompiledPlan {
    schedule: Schedule,
    beat_frames: u64,
}

struct Prepared {
    plan: Arc<CompiledPlan>,
    doc: BeatDocument,
    rows: Vec<RowMix>,
}

impl Prepared {
    fn new(doc: BeatDocument) -> Self {
        let doc = doc.sanitized();
        let schedule = Schedule::from_sanitized(&doc);
        let rows = make_rows(&doc, &schedule.rows);
        let beat_frames = (schedule.frames_per_bar / 4.0).round().max(1.0) as u64;
        Self { plan: Arc::new(CompiledPlan { schedule, beat_frames }), doc, rows }
    }
}

pub struct BeatMixer {
    doc: BeatDocument,
    plan: Arc<CompiledPlan>,
    rows: Vec<RowMix>,
    voices: VoicePool,
    frame: u64,
    event_at: usize,
    playing: bool,
    loop_range: Option<(u64, u64)>,
    looping: bool,
    metronome: bool,
    room_amount: f32,
    room_l: Vec<f32>,
    room_r: Vec<f32>,
    room_at: usize,
    peak_l: f32,
    peak_r: f32,
    peak_hold_l: f32,
    peak_hold_r: f32,
}

impl BeatMixer {
    pub fn new(doc: BeatDocument) -> BeatMixer {
        let Prepared { plan, doc, rows } = Prepared::new(doc);
        BeatMixer {
            room_amount: doc.room.unwrap_or(0.0).clamp(0.0, 1.0) as f32,
            doc, plan, rows, voices: VoicePool::new(), frame: 0, event_at: 0, playing: false,
            loop_range: None, looping: false, metronome: false,
            room_l: vec![0.0; ROOM_FRAMES], room_r: vec![0.0; ROOM_FRAMES], room_at: 0,
            peak_l: 0.0, peak_r: 0.0, peak_hold_l: 0.0, peak_hold_r: 0.0,
        }
    }

    pub fn document(&self) -> &BeatDocument { &self.doc }
    pub fn rows(&self) -> &[RowMix] { &self.rows }
    pub fn schedule(&self) -> &Schedule { &self.plan.schedule }
    pub fn is_playing(&self) -> bool { self.playing }
    pub fn is_looping(&self) -> bool { self.looping }

    pub fn play(&mut self) {
        if self.frame >= self.plan.schedule.total_frames { self.seek(0.0); }
        self.playing = true;
    }

    pub fn pause(&mut self) { self.playing = false; }
    pub fn toggle_play(&mut self) { if self.playing { self.pause() } else { self.play() } }

    pub fn seek(&mut self, time: f64) {
        let seconds = if time.is_finite() { time.max(0.0) } else { 0.0 };
        self.frame = (seconds * SAMPLE_RATE as f64).round().min(self.plan.schedule.total_frames as f64) as u64;
        self.event_at = self.plan.schedule.events.partition_point(|e| e.frame < self.frame);
        self.voices = VoicePool::new();
        self.peak_l = 0.0; self.peak_r = 0.0;
    }

    pub fn set_loop(&mut self, range: Option<[f64; 2]>, looping: Option<bool>) {
        self.loop_range = range.and_then(|r| {
            if !r[0].is_finite() || !r[1].is_finite() || r[0] < 0.0 || r[1] <= r[0] { None }
            else {
                let start = (r[0] * SAMPLE_RATE as f64).round().min(self.plan.schedule.total_frames as f64) as u64;
                let end = (r[1] * SAMPLE_RATE as f64).round().min(self.plan.schedule.total_frames as f64) as u64;
                (end > start).then_some((start, end))
            }
        });
        self.looping = looping.unwrap_or(self.loop_range.is_some()) && self.loop_range.is_some();
    }

    pub fn set_metronome(&mut self, on: bool) { self.metronome = on; }

    pub fn set_room(&mut self, amount: f64) {
        if amount.is_finite() {
            self.room_amount = amount.clamp(0.0, 1.0) as f32;
            self.doc.room = Some(f64::from(self.room_amount));
        }
    }

    pub fn set_tempo(&mut self, tempo: f64) {
        if tempo.is_finite() { self.doc.tempo = tempo.clamp(50.0, 200.0); self.recompile(); }
    }

    pub fn set_swing(&mut self, swing: f64) {
        if swing.is_finite() { self.doc.swing = swing.clamp(0.5, 0.75); self.recompile(); }
    }

    pub fn set_key(&mut self, root: i64, mode: &str) {
        self.doc.key.root = root.rem_euclid(12);
        self.doc.key.mode = if mode == "minor" { "minor" } else { "major" }.into();
        self.recompile();
    }

    pub fn set_humanize(&mut self, on: bool) { self.doc.humanize = on; self.recompile(); }

    pub fn replace_document(&mut self, doc: BeatDocument) {
        self.install(Prepared::new(doc));
    }

    /// Prepare a live edit without holding the shared mixer. Release retired resources
    /// on this control thread, after the callback is free to use the new plan.
    pub fn replace_shared(mixer: &SharedBeatMixer, doc: BeatDocument) {
        let next = Prepared::new(doc);
        let retired = mixer.lock().unwrap_or_else(|e| e.into_inner()).install(next);
        drop(retired);
    }

    /// A strip-only change keeps the schedule. Replace the document on the same short lock,
    /// releasing its old strings, clips and undo-sized collections on the caller afterwards.
    pub(crate) fn mix_shared(mixer: &SharedBeatMixer, doc: BeatDocument, id: Option<&str>) {
        let strip = id.and_then(|id| make_rows(&doc, &[id.to_string()]).pop());
        let retired = {
            let mut mixer = mixer.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(r) = &strip {
                mixer.set_row_mix(&r.id, Some(r.gain_db), Some(r.pan.into()), Some(r.mute), Some(r.solo), Some(r.room_send.into()));
            }
            mixer.room_amount = doc.room.unwrap_or_default().clamp(0.0, 1.0) as f32;
            std::mem::replace(&mut mixer.doc, doc)
        };
        drop(retired);
    }

    pub fn set_row_mix(&mut self, id: &str, gain_db: Option<f64>, pan: Option<f64>, mute: Option<bool>,
                       solo: Option<bool>, room_send: Option<f64>) -> bool {
        let Some(row) = self.rows.iter_mut().find(|r| r.id == id) else { return false; };
        if let Some(v) = gain_db.filter(|v| v.is_finite()) {
            row.gain_db = v.clamp(-24.0, 12.0);
            row.gain = 10.0f32.powf(row.gain_db as f32 / 20.0);
        }
        if let Some(v) = pan.filter(|v| v.is_finite()) { row.pan = v.clamp(-1.0, 1.0) as f32; }
        if let Some(v) = mute { row.mute = v; }
        if let Some(v) = solo { row.solo = v; }
        if let Some(v) = room_send.filter(|v| v.is_finite()) { row.room_send = v.clamp(0.0, 1.0) as f32; }
        true
    }

    pub fn set_row_sound(&mut self, id: &str, sound: &str) -> bool {
        let Some(row) = self.rows.iter_mut().find(|r| r.id == id) else { return false; };
        row.sound.clear(); row.sound.push_str(sound);
        row.kind = VoiceKind::from_sound(sound);
        if let Some(track) = self.doc.tracks.iter_mut().find(|t| t.id == id) { track.sound = sound.into(); }
        if id == "keys" { self.doc.keys.sound = sound.into(); }
        if id == "bass" { self.doc.bass.sound = sound.into(); }
        if let Some(x) = self.doc.instruments.as_mut().and_then(|xs| xs.iter_mut().find(|t| t.id == id)) { x.sound = sound.into(); }
        true
    }

    pub fn audition(&mut self, id: &str) -> bool {
        let Some((row_idx, row)) = self.rows.iter().enumerate().find(|(_, r)| r.id == id) else { return false; };
        let (kind, freq) = (row.kind, if row.kind.is_drum() { 220.0 } else { 440.0 });
        self.voices.trigger_audition(row_idx, kind, freq, 0.75, (SAMPLE_RATE / 2) as u64, VOICE_SEED);
        true
    }

    pub fn snapshot(&self) -> BeatSnapshot {
        let bar = (self.frame as f64 / self.plan.schedule.frames_per_bar).floor() as u64;
        let pos = (self.frame as f64 / self.plan.schedule.frames_per_bar).fract();
        BeatSnapshot {
            is_playing: self.playing, frame: self.frame, time: self.frame as f64 / SAMPLE_RATE as f64,
            duration: self.plan.schedule.total_frames as f64 / SAMPLE_RATE as f64,
            current_bar: bar + 1, current_step: (pos * 16.0).floor().clamp(0.0, 15.0) as u8 + 1,
            level_l: f64::from(self.peak_hold_l), level_r: f64::from(self.peak_hold_r),
        }
    }

    /// Render separate stereo slices. All working memory was allocated by `new`; this method does not resize,
    /// allocate, or free. It is safe to call from the output callback.
    pub fn render_stereo(&mut self, left: &mut [f32], right: &mut [f32]) {
        let n = left.len().min(right.len());
        left.fill(0.0);
        right.fill(0.0);
        self.render(n, |i, l, r| { left[i] = l; right[i] = r; });
    }

    /// Interleaved device callback; mono and multichannel outputs need no scratch buffer.
    pub fn render_interleaved(&mut self, out: &mut [f32], channels: usize) {
        out.fill(0.0);
        if channels == 0 { return; }
        self.render(out.len() / channels, |i, l, r| {
            let at = i * channels;
            if channels == 1 { out[at] = (l + r) * 0.5; }
            else { out[at] = l; out[at + 1] = r; }
        });
    }

    fn render(&mut self, frames: usize, mut emit: impl FnMut(usize, f32, f32)) {
        if !self.playing {
            if !self.voices.any_audition_active() { return; }
            for i in 0..frames {
                let (l, r) = self.next_sample_audition();
                emit(i, l, r);
            }
            return;
        }
        let any_solo = self.rows.iter().any(|r| r.solo);
        for i in 0..frames {
            if let Some((start, end)) = self.loop_range.filter(|_| self.looping) {
                if self.frame >= end {
                    self.frame = start;
                    self.event_at = self.plan.schedule.events.partition_point(|e| e.frame < start);
                }
            }
            if self.frame >= self.plan.schedule.total_frames {
                self.playing = false;
                break;
            }
            while let Some(&event) = self.plan.schedule.events.get(self.event_at) {
                if event.frame > self.frame { break; }
                self.start_event(event);
                self.event_at += 1;
            }
            let (l, r) = self.next_sample(any_solo);
            emit(i, l, r);
            self.frame += 1;
        }
    }

    fn next_sample_audition(&mut self) -> (f32, f32) {
        let mut dry_l = 0.0f32; let mut dry_r = 0.0f32;
        for voice in self.voices.voices_mut() {
            if !voice.active || !voice.audition { continue; }
            let Some(row) = self.rows.get(voice.row_idx) else { continue; };
            let sample = voice.next(SAMPLE_RATE as f32);
            let lg = ((1.0 - row.pan) * 0.5).sqrt(); let rg = ((1.0 + row.pan) * 0.5).sqrt();
            let scaled = sample * row.gain;
            dry_l += scaled * lg; dry_r += scaled * rg;
        }
        let l = soft_clip(dry_l); let r = soft_clip(dry_r);
        self.peak_l = l.abs().max(self.peak_l * 0.997); self.peak_r = r.abs().max(self.peak_r * 0.997);
        self.peak_hold_l = l.abs().max(self.peak_hold_l * 0.9995); self.peak_hold_r = r.abs().max(self.peak_hold_r * 0.9995);
        (l, r)
    }

    fn next_sample(&mut self, any_solo: bool) -> (f32, f32) {
        let mut dry_l = 0.0f32; let mut dry_r = 0.0f32; let mut send_l = 0.0f32; let mut send_r = 0.0f32;
        for voice in self.voices.voices_mut() {
            if !voice.active { continue; }
            let Some(row) = self.rows.get(voice.row_idx) else { continue; };
            let sample = voice.next(SAMPLE_RATE as f32);
            if row.mute || (any_solo && !row.solo) { continue; }
            let lg = ((1.0 - row.pan) * 0.5).sqrt(); let rg = ((1.0 + row.pan) * 0.5).sqrt();
            let scaled = sample * row.gain;
            dry_l += scaled * lg; dry_r += scaled * rg;
            let send = row.room_send * self.room_amount;
            send_l += scaled * lg * send; send_r += scaled * rg * send;
        }
        if self.metronome {
            let beat = self.plan.beat_frames;
            let offset = self.frame % beat;
            if offset < 384 {
                let freq = if (self.frame / beat) % 4 == 0 { 1450.0 } else { 980.0 };
                let click = (std::f32::consts::TAU * freq * offset as f32 / SAMPLE_RATE as f32).sin()
                    * (1.0 - offset as f32 / 384.0) * 0.08;
                dry_l += click; dry_r += click;
            }
        }
        let at = self.room_at; let el = self.room_l[at]; let er = self.room_r[at];
        self.room_l[at] = send_l + er * 0.27 + el * 0.21; self.room_r[at] = send_r + el * 0.27 + er * 0.21;
        self.room_at += 1; if self.room_at == ROOM_FRAMES { self.room_at = 0; }
        let l = soft_clip(dry_l + el * 0.34); let r = soft_clip(dry_r + er * 0.34);
        self.peak_l = l.abs().max(self.peak_l * 0.997); self.peak_r = r.abs().max(self.peak_r * 0.997);
        self.peak_hold_l = l.abs().max(self.peak_hold_l * 0.9995); self.peak_hold_r = r.abs().max(self.peak_hold_r * 0.9995);
        (l, r)
    }

    fn start_event(&mut self, event: ScheduledEvent) {
        if event.row_idx >= self.rows.len() { return; }
        let row = &self.rows[event.row_idx];
        let kind = row.kind;
        let seed = VOICE_SEED.wrapping_add(event.frame as u32).wrapping_add(event.row_idx as u32 * 37);
        self.voices.trigger(event.row_idx, kind, event.freq_hz, event.velocity,
            event.duration_frames.max((SAMPLE_RATE / 100) as u64), seed);
    }

    fn recompile(&mut self) {
        self.replace_document(self.doc.clone());
    }

    fn install(&mut self, next: Prepared) -> Prepared {
        // Preserve oscillator/envelope state. A reordered row follows its identity.
        if self.plan.schedule.rows != next.plan.schedule.rows {
            for voice in self.voices.voices_mut().iter_mut().filter(|v| v.active) {
                let id = &self.rows[voice.row_idx].id;
                if let Some(index) = next.rows.iter().position(|r| &r.id == id) {
                    voice.row_idx = index;
                } else {
                    voice.active = false;
                }
            }
        }
        self.room_amount = next.doc.room.unwrap_or_default().clamp(0.0, 1.0) as f32;
        let total = next.plan.schedule.total_frames;
        self.frame = self.frame.min(total);
        self.event_at = next.plan.schedule.events.partition_point(|e| e.frame < self.frame);
        self.loop_range = self.loop_range.and_then(|(a, b)| (a < total).then_some((a, b.min(total))));
        self.looping &= self.loop_range.is_some();
        Prepared {
            plan: std::mem::replace(&mut self.plan, next.plan),
            doc: std::mem::replace(&mut self.doc, next.doc),
            rows: std::mem::replace(&mut self.rows, next.rows),
        }
    }

}

fn make_rows(doc: &BeatDocument, ids: &[String]) -> Vec<RowMix> {
    ids.iter().map(|id| {
        let (sound, gain, pan, send, muted) = if let Some(t) = doc.tracks.iter().find(|t| &t.id == id) {
            (t.sound.clone(), t.gain_db, t.pan, t.room_send.unwrap_or(default_drum_send(&t.sound)), false)
        } else if id == "keys" {
            (doc.keys.sound.clone(), doc.keys.gain_db, doc.keys.pan.unwrap_or(0.0), doc.keys.room_send.unwrap_or(0.34), doc.keys.muted.unwrap_or(false))
        } else if id == "bass" {
            (doc.bass.sound.clone(), doc.bass.gain_db, doc.bass.pan.unwrap_or(0.0), doc.bass.room_send.unwrap_or(0.08), doc.bass.muted.unwrap_or(false))
        } else if let Some(t) = doc.instruments.as_deref().unwrap_or_default().iter().find(|t| &t.id == id) {
            (t.sound.clone(), t.gain_db, t.pan, t.room_send, t.muted.unwrap_or(false))
        } else { ("lead".into(), 0.0, 0.0, 0.2, false) };
        let strip = doc.mixer.as_ref().and_then(|m| m.get(id));
        // sanitized() has already promoted legacy strip values into missing/default fields.
        let gain_db = gain.clamp(-24.0, 12.0);
        let pan = pan.clamp(-1.0, 1.0) as f32;
        let mute = strip.and_then(|s| s.get("mute").and_then(Value::as_bool)).unwrap_or(muted);
        let solo = strip.and_then(|s| s.get("solo").and_then(Value::as_bool)).unwrap_or(false);
        let room_send = send.clamp(0.0, 1.0) as f32;
        RowMix { id: id.clone(), kind: VoiceKind::from_sound(&sound), sound, gain_db,
            gain: 10.0f32.powf(gain_db as f32 / 20.0), pan, mute, solo, room_send }
    }).collect()
}

fn default_drum_send(sound: &str) -> f64 {
    match sound { "kick" | "808-kick" => 0.0, "snare" | "clap" | "rim" | "tom-hi" | "tom-lo" => 0.32,
        "crash" => 0.42, _ => 0.18 }
}

#[inline]
fn soft_clip(x: f32) -> f32 { x / (1.0 + x.abs() * 0.4) }

pub type SharedBeatMixer = Arc<Mutex<BeatMixer>>;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::beat::starter_beat;

    #[test]
    fn shared_install_keeps_sounding_voices_and_mix_edits_keep_the_plan() {
        let mut doc = starter_beat("none");
        let shared = Arc::new(Mutex::new(BeatMixer::new(doc.clone())));
        let mut out = [0.0; 256];
        let first = {
            let mut mixer = shared.lock().unwrap();
            mixer.play();
            mixer.seek(0.1);
            assert!(mixer.audition("keys"));
            mixer.render_interleaved(&mut out, 2);
            Arc::downgrade(&mixer.plan)
        };
        doc.tempo = 137.0;
        BeatMixer::replace_shared(&shared, doc.clone());
        assert!(first.upgrade().is_none());
        let next = {
            let mut mixer = shared.lock().unwrap();
            assert_eq!(mixer.snapshot().frame, 4928);
            mixer.render_interleaved(&mut out, 2);
            assert!(out.iter().any(|x| x.abs() > 0.0001));
            Arc::downgrade(&mixer.plan)
        };
        doc.keys.muted = Some(true);
        BeatMixer::mix_shared(&shared, doc, Some("keys"));
        let mut mixer = shared.lock().unwrap();
        assert!(Arc::ptr_eq(&next.upgrade().unwrap(), &mixer.plan));
        mixer.render_interleaved(&mut out, 2);
        assert_eq!(out, [0.0; 256]);
    }

    #[test]
    fn stereo_and_interleaved_render_are_bit_identical_through_loop_seams() {
        let doc = starter_beat("trap");
        let (mut a, mut b) = (BeatMixer::new(doc.clone()), BeatMixer::new(doc));
        for mixer in [&mut a, &mut b] {
            mixer.set_loop(Some([0.0, 0.05]), Some(true));
            mixer.set_metronome(true);
            mixer.set_room(0.75);
            mixer.play();
        }
        let (mut l, mut r, mut out) = ([0.0; 512], [0.0; 512], [0.0; 1024]);
        for _ in 0..64 {
            a.render_stereo(&mut l, &mut r);
            b.render_interleaved(&mut out, 2);
            for i in 0..512 { assert_eq!([l[i], r[i]], out[2 * i..2 * i + 2]); }
            assert_eq!(a.snapshot(), b.snapshot());
        }
    }

    #[test]
    fn mixer_schedules_playback_and_stereo_meter_state() {
        let mut doc = starter_beat("default");
        doc.sections[0].pattern.hits = super::super::schedule::Schedule::compile(&doc).events.iter()
            .take(1).map(|_| ("kick".into(), vec![crate::model::beat::StepHit {
                step: 0, vel: 1.0, offset: None, ratchet: None, prob: None, extra: Default::default(),
            }])).collect();
        doc.sections[0].bars = 2;
        let mut mixer = BeatMixer::new(doc);
        mixer.set_row_mix("kick", None, Some(-0.5), None, None, Some(0.5));
        mixer.set_metronome(true);
        mixer.play();
        let (mut l, mut r) = (vec![0.0; 4096], vec![0.0; 4096]);
        mixer.render_stereo(&mut l, &mut r);
        assert!(l.iter().chain(&r).all(|x| x.is_finite()));
        assert!(l.iter().chain(&r).any(|x| x.abs() > 0.001));
        assert!(mixer.snapshot().level_l > 0.0 || mixer.snapshot().level_r > 0.0);
    }

    #[test]
    fn audition_while_paused_sounds_without_starting_transport() {
        let mut mixer = BeatMixer::new(starter_beat("trap"));
        mixer.set_row_mix("keys", None, None, Some(true), None, None);
        assert!(mixer.audition("keys"));
        assert!(!mixer.is_playing());
        let mut out = vec![0.0f32; 2048];
        mixer.render_interleaved(&mut out, 2);
        assert!(out.iter().any(|x| x.abs() > 0.001));
        assert!(!mixer.is_playing());
        assert_eq!(mixer.snapshot().frame, 0);
    }
}
