//! A beat project's files.
//!
//! `project.json` of a beat, `beat.json` ([`BeatDocument`]) and `beat_proposals.json` ([`BeatProposalsFile`]).
//! What Windows cannot play (recordings, Audio Units, automation) and any field without a name here is kept as it
//! is and written back, so nothing the Mac wrote is lost on Windows (`contract/fixtures/beat.json`).
//! [`BeatDocumentRaw`] carries the document untyped, to look at `schema_version`, `tempo` and `updated` only.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

use serde_json::Value;

use super::lenient::{int, lenient_f64, opt_int};
use super::{schema_version_of, Extra};

/// A beat's project.json: `{schema_version, kind: "beat", title, slug, sample_rate: 48000, channels: 2, created}`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatProjectMeta {
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub schema_version: Option<i64>,
    pub kind: String,
    pub title: String,
    pub slug: String,
    #[serde(deserialize_with = "int")]
    pub sample_rate: i64,
    #[serde(deserialize_with = "int")]
    pub channels: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// beat.json, carried as it is. `schema_version`, `tempo` and `updated` can be looked at; the rest is opaque.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct BeatDocumentRaw(pub Value);

impl BeatDocumentRaw {
    pub fn schema_version(&self) -> Option<i64> {
        schema_version_of(&self.0)
    }

    pub fn tempo(&self) -> Option<f64> {
        self.0.get("tempo").and_then(Value::as_f64)
    }

    pub fn updated(&self) -> Option<&str> {
        self.0.get("updated").and_then(Value::as_str)
    }
}

/// A typed beat document. Fields owned by the Mac app that this Windows build does not act on are retained
/// as `Value`s, and every object keeps unknown keys in `extra` so an edit round-trips newer Mac data.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatDocument {
    #[serde(deserialize_with = "int")]
    pub schema_version: i64,
    pub tempo: f64,
    pub swing: f64,
    pub key: BeatKey,
    pub tracks: Vec<BeatTrack>,
    pub sections: Vec<BeatSection>,
    pub keys: KeysPart,
    pub bass: BassPart,
    pub humanize: bool,
    #[serde(deserialize_with = "int")]
    pub seed: i64,
    pub updated: String,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub room: Option<f64>,
    #[serde(default)]
    pub instruments: Option<Vec<InstrumentTrack>>,
    #[serde(default)]
    pub clips: Option<Vec<MidiClip>>,
    #[serde(default)]
    pub mixer: Option<BTreeMap<String, Value>>,
    #[serde(default)]
    pub delay: Option<Value>,
    #[serde(default)]
    pub master: Option<Value>,
    #[serde(default)]
    pub automation: Option<Value>,
    #[serde(default)]
    pub audio_tracks: Option<Value>,
    #[serde(default)]
    pub audio_clips: Option<Value>,
    #[serde(default)]
    pub linked_song: Option<String>,
    #[serde(default)]
    pub midi_mappings: Option<Value>,
    #[serde(default)]
    pub stems_weights_license: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatKey {
    #[serde(deserialize_with = "int")]
    pub root: i64,
    pub mode: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatTrack {
    pub id: String,
    pub name: String,
    pub sound: String,
    #[serde(default)]
    pub gain_db: f64,
    #[serde(default)]
    pub pan: f64,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub pitch_semi: Option<f64>,
    #[serde(default)]
    pub sample: Option<String>,
    #[serde(default)]
    pub color: Option<String>,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub room_send: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatSection {
    pub id: String,
    pub name: String,
    #[serde(deserialize_with = "int")]
    pub bars: i64,
    pub pattern: DrumPattern,
    #[serde(default)]
    pub chords: Vec<Option<String>>,
    #[serde(default)]
    pub mute: Vec<String>,
    #[serde(default)]
    pub fills: Option<Vec<DrumFill>>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DrumPattern {
    #[serde(deserialize_with = "int")]
    pub bars: i64,
    #[serde(default)]
    pub hits: BTreeMap<String, Vec<StepHit>>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StepHit {
    #[serde(deserialize_with = "int")]
    pub step: i64,
    pub vel: f64,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub offset: Option<f64>,
    #[serde(default, deserialize_with = "opt_int")]
    pub ratchet: Option<i64>,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub prob: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DrumFill {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(deserialize_with = "int")]
    pub start_bar: i64,
    #[serde(default = "one", deserialize_with = "int")]
    pub bars: i64,
    #[serde(default)]
    pub hits: BTreeMap<String, Vec<StepHit>>,
    #[serde(default = "yes")]
    pub replace: bool,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct KeysPart {
    #[serde(default = "default_keys_sound")]
    pub sound: String,
    #[serde(default = "default_keys_rhythm")]
    pub rhythm: String,
    #[serde(default)]
    pub gain_db: f64,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub pan: Option<f64>,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub room_send: Option<f64>,
    #[serde(default)]
    pub muted: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BassPart {
    #[serde(default = "default_bass_sound")]
    pub sound: String,
    #[serde(default = "default_bass_rhythm")]
    pub rhythm: String,
    #[serde(default)]
    pub gain_db: f64,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub pan: Option<f64>,
    #[serde(default, deserialize_with = "lenient_f64")]
    pub room_send: Option<f64>,
    #[serde(default)]
    pub muted: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct InstrumentTrack {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_instrument_sound")]
    pub sound: String,
    #[serde(default)]
    pub gain_db: f64,
    #[serde(default)]
    pub pan: f64,
    #[serde(default = "default_instrument_room")]
    pub room_send: f64,
    #[serde(default, deserialize_with = "opt_int")]
    pub octave: Option<i64>,
    #[serde(default)]
    pub color: Option<String>,
    #[serde(default)]
    pub muted: Option<bool>,
    #[serde(default)]
    pub au_instrument: Option<Value>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MidiClip {
    pub id: String,
    pub track_id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default, deserialize_with = "int")]
    pub start_bar: i64,
    #[serde(default = "four", deserialize_with = "int")]
    pub bars: i64,
    #[serde(default, deserialize_with = "opt_int")]
    pub loop_bars: Option<i64>,
    #[serde(default)]
    pub notes: Vec<MidiNote>,
    #[serde(default)]
    pub muted: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MidiNote {
    pub id: String,
    #[serde(deserialize_with = "int")]
    pub pitch: i64,
    pub step: f64,
    pub len: f64,
    #[serde(default = "default_velocity")]
    pub vel: f64,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatProposalsFile {
    #[serde(default, deserialize_with = "opt_int")]
    pub schema_version: Option<i64>,
    #[serde(default)]
    pub proposals: Vec<BeatProposal>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatProposal {
    pub id: String,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub note: Option<String>,
    #[serde(default)]
    pub created: Option<String>,
    #[serde(default)]
    pub base_updated: Option<String>,
    // Decode at apply time so a malformed candidate does not hide the other proposals.
    #[serde(default)]
    pub beat: Option<Value>,
    #[serde(default)]
    pub audio_base: Option<Value>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub summary: Option<String>,
    #[serde(default)]
    pub changes: Option<Value>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatAppState {
    pub project: Value,
    pub beat: BeatDocument,
    #[serde(default, rename = "proposals")]
    pub pending_proposals: Vec<BeatProposal>,
    #[serde(flatten)]
    pub extra: Extra,
}

fn one() -> i64 { 1 }
fn four() -> i64 { 4 }
fn yes() -> bool { true }
fn default_velocity() -> f64 { 0.85 }
fn default_keys_sound() -> String { "ep".into() }
fn default_keys_rhythm() -> String { "comp".into() }
fn default_bass_sound() -> String { "808".into() }
fn default_bass_rhythm() -> String { "kick".into() }
fn default_instrument_sound() -> String { "lead".into() }
fn default_instrument_room() -> f64 { 0.30 }

impl BeatDocument {
    /// Clamp a valid document into the ranges used by the Mac editor before it is written or scheduled.
    pub fn sanitized(mut self) -> BeatDocument {
        self.migrate_legacy_mix();
        self.tempo = if self.tempo.is_finite() { self.tempo.clamp(50.0, 200.0) } else { 90.0 };
        self.swing = if self.swing.is_finite() { self.swing.clamp(0.5, 0.75) } else { 0.5 };
        self.key.root = self.key.root.rem_euclid(12);
        if self.key.mode != "minor" { self.key.mode = "major".into(); }
        self.room = self.room.filter(|x| x.is_finite()).map(|x| x.clamp(0.0, 1.0));
        let mut ids = BTreeSet::new();
        self.tracks.retain(|t| !t.id.is_empty() && ids.insert(t.id.clone()));
        self.tracks.truncate(24);
        if self.tracks.is_empty() { self.tracks = default_tracks(); }
        for t in &mut self.tracks {
            t.gain_db = clean_range(t.gain_db, -24.0, 12.0, 0.0);
            t.pan = clean_range(t.pan, -1.0, 1.0, 0.0);
            t.pitch_semi = t.pitch_semi.filter(|v| v.is_finite()).map(|v| v.clamp(-24.0, 24.0));
            t.room_send = t.room_send.filter(|v| v.is_finite()).map(|v| v.clamp(0.0, 1.0));
        }
        self.sections.truncate(32);
        if self.sections.is_empty() { self.sections = vec![default_section()]; }
        let mut section_ids = BTreeSet::new();
        for (i, s) in self.sections.iter_mut().enumerate() {
            if s.id.is_empty() || !section_ids.insert(s.id.clone()) {
                s.id = format!("section-{}", i + 1);
                section_ids.insert(s.id.clone());
            }
            s.bars = s.bars.clamp(1, 64);
            s.pattern.bars = [1, 2, 4].into_iter().min_by_key(|n| s.pattern.bars.abs_diff(*n)).unwrap_or(1);
            let max_steps = s.pattern.bars * 16;
            for hits in s.pattern.hits.values_mut() {
                hits.retain(|h| h.step >= 0 && h.step < max_steps && h.vel.is_finite());
                hits.sort_by_key(|h| h.step);
                hits.dedup_by_key(|h| h.step);
                for h in hits {
                    h.vel = h.vel.clamp(0.05, 1.0);
                    h.offset = h.offset.filter(|v| v.is_finite()).map(|v| v.clamp(-0.45, 0.45));
                    h.ratchet = h.ratchet.filter(|r| matches!(r, 2 | 3 | 4 | 6 | 8));
                    h.prob = h.prob.filter(|v| v.is_finite()).map(|v| v.clamp(0.1, 1.0));
                }
            }
            s.chords.truncate(8);
            if s.chords.is_empty() { s.chords.push(None); }
            if let Some(fills) = &mut s.fills {
                fills.truncate(64);
                for f in fills {
                    f.start_bar = f.start_bar.clamp(0, s.bars - 1);
                    f.bars = f.bars.clamp(1, (s.bars - f.start_bar).min(4));
                    for hs in f.hits.values_mut() { hs.retain(|h| h.step >= 0 && h.step < f.bars * 16); }
                }
            }
        }
        self.keys.gain_db = clean_range(self.keys.gain_db, -24.0, 12.0, 0.0);
        self.bass.gain_db = clean_range(self.bass.gain_db, -24.0, 12.0, 0.0);
        self.keys.pan = self.keys.pan.filter(|v| v.is_finite()).map(|v| v.clamp(-1.0, 1.0));
        self.bass.pan = self.bass.pan.filter(|v| v.is_finite()).map(|v| v.clamp(-1.0, 1.0));
        self.keys.room_send = self.keys.room_send.filter(|v| v.is_finite()).map(|v| v.clamp(0.0, 1.0));
        self.bass.room_send = self.bass.room_send.filter(|v| v.is_finite()).map(|v| v.clamp(0.0, 1.0));
        if let Some(instruments) = &mut self.instruments {
            instruments.truncate(16);
            for x in instruments {
                x.gain_db = clean_range(x.gain_db, -24.0, 12.0, 0.0);
                x.pan = clean_range(x.pan, -1.0, 1.0, 0.0);
                x.room_send = clean_range(x.room_send, 0.0, 1.0, 0.3);
            }
        }
        if let Some(clips) = &mut self.clips {
            clips.truncate(128);
            for c in clips {
                c.bars = c.bars.clamp(1, 64);
                c.start_bar = c.start_bar.max(0);
                c.loop_bars = c.loop_bars.map(|b| b.clamp(1, c.bars));
                c.notes.retain(|n| n.pitch >= 0 && n.pitch <= 127 && n.step.is_finite() && n.len.is_finite() && n.vel.is_finite());
                for n in &mut c.notes {
                    n.pitch = n.pitch.clamp(21, 108);
                    n.step = n.step.max(0.0);
                    n.len = n.len.clamp(0.25, 64.0);
                    n.vel = n.vel.clamp(0.05, 1.0);
                }
            }
        }
        self
    }

    /// Old Windows builds stored controls in mixer strips. Promote only defaults or missing
    /// values, once, so returning a canonical field to zero cannot revive a stale override.
    fn migrate_legacy_mix(&mut self) {
        let Some(mixer) = &mut self.mixer else { return };
        for (id, value) in mixer {
            let Some(strip) = value.as_object_mut() else { continue };
            let legacy = |key: &str| strip.get(key).and_then(Value::as_f64);
            let gain = legacy("gain_db");
            let pan = legacy("pan");
            let send = legacy("room_send");
            if let Some(t) = self.tracks.iter_mut().find(|t| t.id == *id) {
                if t.gain_db == 0.0 { t.gain_db = gain.unwrap_or(t.gain_db); }
                let default_pan = DEFAULT_TRACKS.iter().find(|track| track.0 == id).map_or(0.0, |track| track.3);
                if t.pan == default_pan { t.pan = pan.unwrap_or(t.pan); }
                t.room_send = t.room_send.or(send);
            } else if id == "keys" || id == "bass" {
                let (g, p, r) = if id == "keys" {
                    (&mut self.keys.gain_db, &mut self.keys.pan, &mut self.keys.room_send)
                } else {
                    (&mut self.bass.gain_db, &mut self.bass.pan, &mut self.bass.room_send)
                };
                if *g == 0.0 { *g = gain.unwrap_or(*g); }
                *p = p.or(pan);
                *r = r.or(send);
            } else if let Some(t) = self.instruments.as_mut().and_then(|xs| xs.iter_mut().find(|t| t.id == *id)) {
                if t.gain_db == 0.0 { t.gain_db = gain.unwrap_or(t.gain_db); }
                if t.pan == 0.0 { t.pan = pan.unwrap_or(t.pan); }
                if t.room_send == default_instrument_room() { t.room_send = send.unwrap_or(t.room_send); }
            } else {
                continue;
            }
            for key in ["gain_db", "pan", "room_send"] { strip.remove(key); }
        }
    }

    pub fn total_bars(&self) -> i64 { self.sections.iter().map(|s| s.bars.max(0)).sum() }
}

fn clean_range(v: f64, low: f64, high: f64, fallback: f64) -> f64 {
    if v.is_finite() { v.clamp(low, high) } else { fallback }
}

const DEFAULT_TRACKS: [(&str, &str, &str, f64); 7] = [
    ("kick", "킥", "kick", 0.0), ("snare", "스네어", "snare", 0.0), ("hat", "하이햇", "hat", 0.25),
    ("openhat", "오픈 햇", "openhat", 0.25), ("shaker", "셰이커", "shaker", -0.4),
    ("clap", "클랩", "clap", 0.0), ("rim", "림", "rim", -0.15),
];

fn default_tracks() -> Vec<BeatTrack> {
    DEFAULT_TRACKS.into_iter().map(|(id, name, sound, pan)| BeatTrack {
        id: id.into(), name: name.into(), sound: sound.into(), gain_db: 0.0, pan, pitch_semi: None,
        sample: None, color: None, room_send: None, extra: Extra::new(),
    }).collect()
}

fn default_section() -> BeatSection {
    BeatSection { id: "section-1".into(), name: "인트로".into(), bars: 8,
        pattern: DrumPattern { bars: 1, hits: BTreeMap::new(), extra: Extra::new() },
        chords: vec![None], mute: vec![], fills: None, extra: Extra::new() }
}

impl BeatDocument {
    /// The Windows mixer cannot render Mac audio clips or Audio Units. Keep their state opaque.
    pub fn needs_mac_audio(&self) -> bool {
        fn present(value: &Value) -> bool {
            match value {
                Value::Null => false,
                Value::Array(items) => !items.is_empty(),
                Value::Object(fields) => !fields.is_empty(),
                _ => true,
            }
        }
        fn inserts(v: &Value) -> bool { v.get("au_inserts").is_some_and(present) }
        self.audio_clips.as_ref().is_some_and(present)
            || self.instruments.iter().flatten().any(|i| i.au_instrument.is_some())
            || self.master.as_ref().is_some_and(inserts)
            || self.mixer.iter().flat_map(|rows| rows.values()).any(inserts)
            || self.extra.get("au_inserts").is_some_and(present)
            || self.tracks.iter().any(|row| ["au_instrument", "au_inserts"].iter().any(|k| row.extra.get(*k).is_some_and(present)))
    }
}

/// A deterministic starter beat, with the same named templates as the Mac and Python engine.
pub fn starter_beat(template: &str) -> BeatDocument {
    let preset = match template { "boombap" => "boombap", "trap" => "trap", "lofi" => "lofi", _ => "boombap" };
    let mut section = default_section();
    section.name = "1절".into();
    section.pattern = drum_preset_pattern(preset);
    let mut doc = BeatDocument {
        schema_version: 1, tempo: if template == "trap" { 140.0 } else if template == "lofi" { 82.0 } else { 92.0 },
        swing: if matches!(template, "boombap" | "lofi") { 0.57 } else { 0.5 },
        key: BeatKey { root: 0, mode: "minor".into(), extra: Extra::new() },
        tracks: default_tracks(), sections: vec![section],
        keys: KeysPart { sound: "ep".into(), rhythm: "comp".into(), gain_db: 0.0, pan: None, room_send: None, muted: None, extra: Extra::new() },
        bass: BassPart { sound: "808".into(), rhythm: "kick".into(), gain_db: 0.0, pan: None, room_send: None, muted: None, extra: Extra::new() },
        humanize: false, seed: 1, updated: super::iso::now(), room: Some(0.22), instruments: None, clips: None,
        mixer: None, delay: None, master: None, automation: None, audio_tracks: None, audio_clips: None,
        linked_song: None, midi_mappings: None, stems_weights_license: None, extra: Extra::new(),
    };
    doc.sections[0].chords = vec![Some("Cm7".into()), Some("Abmaj7".into()), Some("Ebmaj7".into()), Some("Bb7".into())];
    doc.sanitized()
}

/// Small native presets used by the editor; presets with `-full` add secondary percussion.
pub fn drum_preset_pattern(preset: &str) -> DrumPattern {
    let mut hits: BTreeMap<String, Vec<StepHit>> = BTreeMap::new();
    let mut put = |row: &str, steps: &[(i64, f64)]| {
        hits.insert(row.into(), steps.iter().map(|(step, vel)| StepHit {
            step: *step, vel: *vel, offset: None, ratchet: None, prob: None, extra: Extra::new(),
        }).collect());
    };
    let hats: Vec<(i64, f64)> = (0..16).step_by(2).map(|s| (s, if s % 4 == 0 { 0.7 } else { 0.45 })).collect();
    match preset {
        "boombap" | "boombap-full" => {
            put("kick", &[(0,1.0),(7,0.72),(10,0.9),(16,1.0),(23,0.72),(26,0.9)]);
            put("snare", &[(4,1.0),(12,1.0),(20,1.0),(28,1.0),(31,0.23)]);
            put("hat", &hats.iter().flat_map(|(s,v)| [(*s,*v),(*s+16,*v)]).chain([(13,0.3),(29,0.3)]).collect::<Vec<_>>());
            if preset.ends_with("-full") { put("openhat", &[(6,0.75),(14,0.75),(22,0.75),(30,0.75)]); }
        }
        "trap" | "trap-full" => {
            put("kick", &[(0,1.0),(10,0.85),(16,1.0),(23,0.8),(26,0.85)]);
            put("snare", &[(8,1.0),(24,1.0)]);
            put("clap", &[(8,0.7),(24,0.7)]);
            let sixteenths: Vec<(i64,f64)> = (0..32).map(|s| (s, if s%4==0 {0.6} else if s%2==0 {0.45} else {0.3})).collect();
            put("hat", &sixteenths);
        }
        "lofi" | "lofi-full" => {
            put("kick", &[(0,1.0),(9,0.8)]); put("snare", &[(4,0.9),(12,0.9)]);
            let mut hs = hats.clone(); hs.push((15,0.25)); put("hat", &hs);
            put("rim", &[(14,0.35)]);
            if preset.ends_with("-full") { put("openhat", &[(14,0.6)]); }
        }
        "four" => { put("kick", &[(0,1.0),(4,0.95),(8,1.0),(12,0.95)]); put("clap", &[(4,0.9),(12,0.9)]); put("openhat", &[(2,0.6),(6,0.6),(10,0.6),(14,0.6)]); }
        "ballad" => { put("kick", &[(0,0.85),(10,0.6)]); put("rim", &[(4,0.6),(12,0.6)]); put("hat", &hats); }
        "pop" => { put("kick", &[(0,0.95),(8,0.9),(10,0.7)]); put("snare", &[(4,0.9),(12,0.9)]); put("hat", &hats); }
        "kick-hat" => { put("kick", &[(0,1.0),(8,0.85)]); put("hat", &hats); }
        "hats" => put("hat", &hats),
        _ => {}
    }
    let bars = if matches!(preset, "boombap" | "boombap-full" | "trap" | "trap-full") { 2 } else { 1 };
    DrumPattern { bars, hits, extra: Extra::new() }
}

/// A chord symbol and its recognized quality. `root == None` represents the explicit `N.C.` rest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chord { pub root: Option<i64>, pub quality: String }

impl Chord {
    pub const QUALITIES: [&'static str; 16] = ["", "m", "7", "maj7", "m7", "m7b5", "dim", "sus4", "sus2", "6", "m6", "add9", "9", "maj9", "m9", "13"];

    pub fn parse(symbol: &str) -> Option<Chord> {
        let s = symbol.trim();
        if s.eq_ignore_ascii_case("N.C.") { return Some(Chord { root: None, quality: "N.C.".into() }); }
        let mut chars = s.char_indices();
        let (at, first) = chars.next()?;
        let mut root: i64 = match first.to_ascii_uppercase() { 'C'=>0,'D'=>2,'E'=>4,'F'=>5,'G'=>7,'A'=>9,'B'=>11,_=>return None };
        let mut end = at + first.len_utf8();
        if let Some((idx, acc)) = chars.next() {
            if acc == '#' { root += 1; end = idx + 1; }
            else if acc == 'b' || acc == '♭' { root -= 1; end = idx + acc.len_utf8(); }
        }
        let quality = &s[end..];
        Self::QUALITIES.contains(&quality).then(|| Chord { root: Some(root.rem_euclid(12)), quality: quality.into() })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_beat_document_goes_through_untouched() {
        let doc = json!({"schema_version": 1.0, "tempo": 96, "swing": 0.57, "tracks": [{"id": "kick", "gain_db": 0.0}],
                         "sections": [{"pattern": {"hits": {"hat": [{"step": 0, "vel": 0.7}]}}}], "updated": "2026-12-01T20:15:00.000+09:00"});
        let raw: BeatDocumentRaw = serde_json::from_value(doc.clone()).unwrap();
        assert_eq!((raw.schema_version(), raw.tempo(), raw.updated()), (Some(1), Some(96.0), Some("2026-12-01T20:15:00.000+09:00")));
        assert_eq!(serde_json::to_value(&raw).unwrap(), doc);
    }

    #[test]
    fn typed_document_keeps_mac_only_fields_across_an_edit_and_sanitize() {
        let mut value = serde_json::to_value(starter_beat("default")).unwrap();
        value["au_inserts"] = json!([{"type": "aufx", "state": {"opaque": [1, 2, 3]}}]);
        value["tracks"][0]["au_instrument"] = json!({"component": "instrument", "state": "opaque"});
        value["sections"][0]["future_section_field"] = json!({"kept": true});
        value["sections"][0]["pattern"]["future_pattern_field"] = json!(17);
        value["sections"][0]["pattern"]["hits"]["kick"][0]["future_hit_field"] = json!("preserve");
        value["automation"] = json!([{"target": "keys.gain_db", "points": [[0, 1], [16, 0.5]]}]);
        let mut typed: BeatDocument = serde_json::from_value(value.clone()).unwrap();
        typed.tempo = 201.0;
        let written = serde_json::to_value(typed.sanitized()).unwrap();
        assert_eq!(written["tempo"], json!(200.0));
        assert_eq!(written["au_inserts"], value["au_inserts"]);
        assert_eq!(written["tracks"][0]["au_instrument"], value["tracks"][0]["au_instrument"]);
        assert_eq!(written["sections"][0]["future_section_field"], value["sections"][0]["future_section_field"]);
        assert_eq!(written["sections"][0]["pattern"]["future_pattern_field"], value["sections"][0]["pattern"]["future_pattern_field"]);
        assert_eq!(written["sections"][0]["pattern"]["hits"]["kick"][0]["future_hit_field"], json!("preserve"));
        assert_eq!(written["automation"], value["automation"]);
    }

    #[test]
    fn all_contract_chord_qualities_and_no_chord_parse() {
        for quality in Chord::QUALITIES {
            let symbol = format!("C{quality}");
            assert_eq!(Chord::parse(&symbol).unwrap().quality, quality);
        }
        assert_eq!(Chord::parse("Bbmaj7").unwrap().root, Some(10));
        assert_eq!(Chord::parse("N.C.").unwrap().root, None);
        assert!(Chord::parse("Cunknown").is_none());
    }

    #[test]
    fn empty_mac_tracks_and_insert_lists_do_not_block_a_native_beat() {
        let mut doc = starter_beat("lofi");
        doc.audio_tracks = Some(serde_json::json!([{"id":"empty"}]));
        doc.audio_clips = Some(serde_json::json!([]));
        doc.master = Some(serde_json::json!({"au_inserts":[]}));
        assert!(!doc.needs_mac_audio());
        doc.audio_clips = Some(serde_json::json!([{"track_id":"empty"}]));
        assert!(doc.needs_mac_audio());
    }
}
