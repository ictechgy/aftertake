//! Beat project persistence and edit history. All file changes use the shared atomic project writer.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use serde_json::{json, Value};

use crate::error::{CoreError, Result};
use crate::audio::output::{self, Output, OutputFormat, OutputKind};
use crate::audio::player::Chain;
use crate::files::ProjectFiles;
use crate::model::beat::{
    drum_preset_pattern, starter_beat, BeatDocument, BeatProjectMeta, BeatProposal,
    BeatProposalsFile, InstrumentTrack, MidiClip, MidiNote, StepHit,
};
use crate::model::iso;
use crate::model::{guard_schema_version, SCHEMA_VERSION};

use super::{BeatMixer, SharedBeatMixer};

const HISTORY_LIMIT: usize = 100;

pub struct BeatApp {
    pub root: PathBuf,
    pub meta: BeatProjectMeta,
    pub doc: BeatDocument,
    pub proposals: BeatProposalsFile,
    pub files: ProjectFiles,
    pub undo: Vec<BeatDocument>,
    pub redo: Vec<BeatDocument>,
    pub mixer: SharedBeatMixer,
    pub looked: Instant,
    output: Option<Box<dyn Output>>,
    handled: BTreeMap<String, String>,
}

impl BeatApp {
    pub fn create(title: &str, template: Option<&str>, dir: Option<&Path>, projects_dir: &Path) -> Result<PathBuf> {
        let title = title.trim();
        if title.is_empty() { return Err(invalid("a beat title is empty")); }
        let slug = dir.and_then(|p| p.file_name()).map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| slugify(title));
        let root = dir.map(Path::to_path_buf).unwrap_or_else(|| projects_dir.join(&slug));
        let parent = root.parent().unwrap_or(projects_dir);
        fs::create_dir_all(parent).map_err(|e| CoreError::io(parent, e))?;
        match fs::create_dir(&root) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                return Err(invalid(format!("project folder already exists: {}", root.display())));
            }
            Err(e) => return Err(CoreError::io(&root, e)),
        }
        let mut files = ProjectFiles::new(&root);
        let mut doc = starter_beat(template.unwrap_or("default"));
        doc.updated = iso::now();
        let meta = BeatProjectMeta {
            schema_version: Some(SCHEMA_VERSION), kind: "beat".into(), title: title.into(), slug: slug.clone(),
            sample_rate: 48_000, channels: 2, created: Some(iso::now()), extra: BTreeMap::new(),
        };
        let project_json = json!({
            "schema_version": SCHEMA_VERSION, "kind": "beat", "title": title, "slug": slug,
            "sample_rate": 48000, "channels": 2, "created": meta.created,
        });
        let result = files.write("beat.json", &doc).and_then(|_| files.write("project.json", &project_json));
        if let Err(e) = result {
            let _ = fs::remove_dir_all(&root);
            return Err(e);
        }
        Ok(root)
    }

    pub fn open(root: &Path) -> Result<BeatApp> {
        let files = ProjectFiles::new(root);
        let meta: BeatProjectMeta = files.read_checked("project.json")?.ok_or_else(|| {
            CoreError::io(files.path("project.json"), std::io::Error::new(std::io::ErrorKind::NotFound, "no beat project.json"))
        })?;
        if meta.kind != "beat" { return Err(invalid("project.json is not a beat project")); }
        let value: Value = files.read_checked("beat.json")?.ok_or_else(|| {
            CoreError::io(files.path("beat.json"), std::io::Error::new(std::io::ErrorKind::NotFound, "no beat.json"))
        })?;
        guard_schema_version("beat.json", &value)?;
        let doc: BeatDocument = serde_json::from_value(value).map_err(|e| CoreError::Decode { file: "beat.json".into(), message: e.to_string() })?;
        let doc = doc.sanitized();
        let proposals = files.read_checked::<BeatProposalsFile>("beat_proposals.json")?.unwrap_or(BeatProposalsFile {
            schema_version: Some(SCHEMA_VERSION), proposals: vec![], extra: BTreeMap::new(),
        });
        let handled = files.read_checked::<Value>("app.json")?.unwrap_or_else(|| json!({}))
            .get("handled_proposals").and_then(Value::as_object).map(|m| {
                m.iter().filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_owned()))).collect()
            }).unwrap_or_default();
        let mixer = Arc::new(Mutex::new(BeatMixer::new(doc.clone())));
        Ok(BeatApp { root: root.to_path_buf(), meta, doc, proposals, files, undo: vec![], redo: vec![], mixer, looked: Instant::now(), output: None, handled })
    }

    pub fn state_json(&self) -> Value {
        let pending: Vec<&BeatProposal> = self.proposals.proposals.iter()
            .filter(|p| !self.handled.contains_key(&p.id)).collect();
        json!({
            "project": {"dir": self.root.to_string_lossy(), "kind": "beat", "title": self.meta.title,
                "slug": self.meta.slug, "sample_rate": self.meta.sample_rate, "channels": self.meta.channels},
            "beat": self.doc,
            "proposals": pending,
            "can_undo": !self.undo.is_empty(), "can_redo": !self.redo.is_empty(),
        })
    }

    pub fn play(&mut self, kind: OutputKind) -> Result<()> {
        if self.output.is_none() {
            let mixer = self.mixer.clone();
            let make_chain = Arc::new(move |device| Chain::new_beat(mixer.clone(), device));
            let on_event = Arc::new(|_: &crate::audio::output::OutputEvent| {});
            self.output = Some(output::open(&kind, make_chain, on_event)?);
        }
        if let Some(output) = self.output.as_mut() { output.start()?; }
        self.mixer.lock().unwrap_or_else(|e| e.into_inner()).play();
        Ok(())
    }

    pub fn pump(&mut self, frames: usize) -> Option<Vec<f32>> {
        self.output.as_mut().and_then(|output| output.pump(frames))
    }

    pub fn simulate_device_change(&mut self, format: OutputFormat) -> bool {
        self.output.as_mut().is_some_and(|output| output.simulate_device_change(format))
    }

    pub fn output_format(&self) -> Option<OutputFormat> { self.output.as_ref().map(|o| o.format()) }

    pub fn persist(&mut self) -> Result<()> {
        self.doc = self.doc.clone().sanitized();
        self.doc.updated = iso::now();
        self.files.write("beat.json", &self.doc)?;
        self.sync_mixer();
        Ok(())
    }

    pub fn set_tempo(&mut self, tempo: f64) -> Result<()> {
        self.edit(|d| if tempo.is_finite() { d.tempo = tempo.clamp(50.0, 200.0); });
        self.persist()
    }

    pub fn set_swing(&mut self, swing: f64) -> Result<()> {
        self.edit(|d| if swing.is_finite() { d.swing = swing.clamp(0.5, 0.75); });
        self.persist()
    }

    pub fn set_key(&mut self, root: i64, mode: &str) -> Result<()> {
        self.edit(|d| { d.key.root = root.rem_euclid(12); d.key.mode = if mode == "minor" { "minor" } else { "major" }.into(); });
        self.persist()
    }

    pub fn set_humanize(&mut self, on: bool) -> Result<()> {
        self.edit(|d| d.humanize = on); self.persist()
    }

    pub fn set_room(&mut self, amount: f64) -> Result<()> {
        self.edit(|d| if amount.is_finite() { d.room = Some(amount.clamp(0.0, 1.0)); }); self.persist()
    }

    pub fn toggle_hit(&mut self, section_id: &str, track_id: &str, step: usize) -> Result<()> {
        let section = self.doc.sections.iter().find(|section| section.id == section_id)
            .ok_or_else(|| invalid("unknown beat section"))?;
        if !self.doc.tracks.iter().any(|track| track.id == track_id) { return Err(invalid("unknown drum track")); }
        if step >= section.pattern.bars.clamp(1, 4) as usize * 16 { return Err(invalid("drum step is outside the pattern")); }
        self.edit(|d| {
            let section = d.sections.iter_mut().find(|s| s.id == section_id).expect("validated section");
            let step = step as i64;
            let row = section.pattern.hits.entry(track_id.into()).or_default();
            if row.iter().any(|h| h.step == step) { row.retain(|h| h.step != step); }
            else { row.push(StepHit { step, vel: 0.85, offset: None, ratchet: None, prob: None, extra: BTreeMap::new() }); row.sort_by_key(|h| h.step); }
        }); self.persist()
    }

    pub fn set_hit_velocity(&mut self, section_id: &str, track_id: &str, step: usize, vel: Option<f64>) -> Result<()> {
        let section = self.doc.sections.iter().find(|section| section.id == section_id)
            .ok_or_else(|| invalid("unknown beat section"))?;
        if !self.doc.tracks.iter().any(|track| track.id == track_id) { return Err(invalid("unknown drum track")); }
        if step >= section.pattern.bars.clamp(1, 4) as usize * 16 { return Err(invalid("drum step is outside the pattern")); }
        self.edit(|d| {
            let section = d.sections.iter_mut().find(|s| s.id == section_id).expect("validated section");
            let row = section.pattern.hits.entry(track_id.into()).or_default();
            let step = step as i64;
            if let Some(hit) = row.iter_mut().find(|h| h.step == step) {
                if let Some(v) = vel.filter(|x| x.is_finite()) { hit.vel = v.clamp(0.05, 1.0); }
                else { row.retain(|h| h.step != step); }
            } else if let Some(v) = vel.filter(|x| x.is_finite()) {
                row.push(StepHit { step, vel: v.clamp(0.05, 1.0), offset: None, ratchet: None, prob: None, extra: BTreeMap::new() });
                row.sort_by_key(|h| h.step);
            }
        }); self.persist()
    }

    pub fn set_track_mix(&mut self, id: &str, gain_db: Option<f64>, pan: Option<f64>, mute: Option<bool>, solo: Option<bool>, room_send: Option<f64>) -> Result<()> {
        self.edit(|d| {
            let mut mixer = d.mixer.take().unwrap_or_default();
            let strip = mixer.entry(id.into()).or_insert_with(|| json!({}));
            if let Some(v) = gain_db.filter(|v| v.is_finite()) { strip["gain_db"] = json!(v.clamp(-24.0, 12.0)); }
            if let Some(v) = pan.filter(|v| v.is_finite()) { strip["pan"] = json!(v.clamp(-1.0, 1.0)); }
            if let Some(v) = mute { strip["mute"] = json!(v); }
            if let Some(v) = solo { strip["solo"] = json!(v); }
            if let Some(v) = room_send.filter(|v| v.is_finite()) { strip["room_send"] = json!(v.clamp(0.0, 1.0)); }
            d.mixer = Some(mixer);
        });
        self.persist()
    }

    pub fn set_track_sound(&mut self, id: &str, sound: &str) -> Result<()> {
        if !row_exists(&self.doc, id) { return Err(invalid("unknown BeatMixer row")); }
        self.edit(|d| {
            if let Some(t) = d.tracks.iter_mut().find(|t| t.id == id) { t.sound = sound.into(); }
            if id == "keys" { d.keys.sound = sound.into(); }
            if id == "bass" { d.bass.sound = sound.into(); }
            if let Some(t) = d.instruments.as_mut().and_then(|xs| xs.iter_mut().find(|t| t.id == id)) { t.sound = sound.into(); }
        }); self.persist()
    }

    pub fn set_keys(&mut self, sound: Option<String>, rhythm: Option<String>, gain: Option<f64>, pan: Option<f64>, room: Option<f64>, muted: Option<bool>) -> Result<()> {
        self.edit(|d| {
            if let Some(v) = sound { d.keys.sound = v; }
            if let Some(v) = rhythm { d.keys.rhythm = v; }
            if let Some(v) = gain.filter(|x| x.is_finite()) {
                let v = v.clamp(-24.0, 12.0); d.keys.gain_db = v;
                d.mixer.get_or_insert_with(BTreeMap::new).entry("keys".into()).or_insert_with(|| json!({}))["gain_db"] = json!(v);
            }
            if let Some(v) = pan.filter(|x| x.is_finite()) {
                let v = v.clamp(-1.0, 1.0); d.keys.pan = Some(v);
                d.mixer.get_or_insert_with(BTreeMap::new).entry("keys".into()).or_insert_with(|| json!({}))["pan"] = json!(v);
            }
            if let Some(v) = room.filter(|x| x.is_finite()) {
                let v = v.clamp(0.0, 1.0); d.keys.room_send = Some(v);
                d.mixer.get_or_insert_with(BTreeMap::new).entry("keys".into()).or_insert_with(|| json!({}))["room_send"] = json!(v);
            }
            if let Some(v) = muted { d.keys.muted = Some(v); d.mixer.get_or_insert_with(BTreeMap::new).entry("keys".into()).or_insert_with(|| json!({}))["mute"] = json!(v); }
        }); self.persist()
    }

    pub fn set_bass(&mut self, sound: Option<String>, rhythm: Option<String>, gain: Option<f64>, pan: Option<f64>, room: Option<f64>, muted: Option<bool>) -> Result<()> {
        self.edit(|d| {
            if let Some(v) = sound { d.bass.sound = v; }
            if let Some(v) = rhythm { d.bass.rhythm = v; }
            if let Some(v) = gain.filter(|x| x.is_finite()) {
                let v = v.clamp(-24.0, 12.0); d.bass.gain_db = v;
                d.mixer.get_or_insert_with(BTreeMap::new).entry("bass".into()).or_insert_with(|| json!({}))["gain_db"] = json!(v);
            }
            if let Some(v) = pan.filter(|x| x.is_finite()) {
                let v = v.clamp(-1.0, 1.0); d.bass.pan = Some(v);
                d.mixer.get_or_insert_with(BTreeMap::new).entry("bass".into()).or_insert_with(|| json!({}))["pan"] = json!(v);
            }
            if let Some(v) = room.filter(|x| x.is_finite()) {
                let v = v.clamp(0.0, 1.0); d.bass.room_send = Some(v);
                d.mixer.get_or_insert_with(BTreeMap::new).entry("bass".into()).or_insert_with(|| json!({}))["room_send"] = json!(v);
            }
            if let Some(v) = muted { d.bass.muted = Some(v); d.mixer.get_or_insert_with(BTreeMap::new).entry("bass".into()).or_insert_with(|| json!({}))["mute"] = json!(v); }
        }); self.persist()
    }

    pub fn add_section(&mut self, name: Option<String>, bars: Option<i64>, preset: Option<&str>) -> Result<String> {
        if self.doc.sections.len() >= 32 { return Err(invalid("a Beat supports at most 32 sections")); }
        let mut serial = 1;
        while self.doc.sections.iter().any(|section| section.id == format!("section-{serial}")) { serial += 1; }
        let id = format!("section-{serial}");
        let section_id = id.clone();
        self.edit(|d| {
            let mut pattern = drum_preset_pattern(preset.unwrap_or("none"));
            if preset.is_none() { pattern.hits.clear(); }
            d.sections.push(crate::model::beat::BeatSection { id: section_id, name: name.unwrap_or_else(|| "구간".into()),
                bars: bars.unwrap_or(4).clamp(1, 64), pattern, chords: vec![None], mute: vec![], fills: None, extra: BTreeMap::new() });
        }); self.persist()?; Ok(id)
    }

    pub fn remove_section(&mut self, id: &str) -> Result<()> {
        if !self.doc.sections.iter().any(|section| section.id == id) { return Err(invalid("unknown beat section")); }
        if self.doc.sections.len() <= 1 { return Err(invalid("a beat must keep at least one section")); }
        self.edit(|d| d.sections.retain(|s| s.id != id)); self.persist()
    }

    pub fn set_section(&mut self, id: &str, name: Option<String>, bars: Option<i64>, pattern_bars: Option<i64>, chords: Option<Vec<Option<String>>>) -> Result<()> {
        if !self.doc.sections.iter().any(|section| section.id == id) { return Err(invalid("unknown beat section")); }
        self.edit(|d| if let Some(s) = d.sections.iter_mut().find(|s| s.id == id) {
            if let Some(v) = name { s.name = v; }
            if let Some(v) = bars { s.bars = v.clamp(1, 64); }
            if let Some(v) = pattern_bars { s.pattern.bars = v; }
            if let Some(v) = chords { s.chords = v; }
        }); self.persist()
    }

    pub fn apply_drum_preset(&mut self, id: &str, preset: &str) -> Result<()> {
        if !self.doc.sections.iter().any(|section| section.id == id) { return Err(invalid("unknown beat section")); }
        self.edit(|d| if let Some(s) = d.sections.iter_mut().find(|s| s.id == id) { s.pattern = drum_preset_pattern(preset); }); self.persist()
    }

    pub fn add_instrument(&mut self, name: String, sound: Option<String>) -> Result<String> {
        let instruments = self.doc.instruments.as_deref().unwrap_or_default();
        if instruments.len() >= 16 { return Err(invalid("a Beat supports at most 16 instrument tracks")); }
        let mut serial = 1;
        while instruments.iter().any(|item| item.id == format!("instrument-{serial}")) { serial += 1; }
        let id = format!("instrument-{serial}");
        let next = id.clone();
        self.edit(|d| {
            let items = d.instruments.get_or_insert_with(Vec::new);
            items.push(InstrumentTrack { id: next, name: name.clone(), sound: sound.unwrap_or_else(|| "lead".into()),
                gain_db: 0.0, pan: 0.0, room_send: 0.3, octave: None, color: None, muted: None, au_instrument: None, extra: BTreeMap::new() });
        }); self.persist()?; Ok(id)
    }

    pub fn set_midi_note(&mut self, clip_id: Option<String>, track_id: String, note: MidiNote) -> Result<String> {
        let id = clip_id.unwrap_or_else(|| "clip-1".into());
        if !row_exists(&self.doc, &track_id) { return Err(invalid("unknown MIDI track")); }
        if !note.step.is_finite() || !note.len.is_finite() || !note.vel.is_finite() { return Err(invalid("MIDI note has a non-finite value")); }
        let existing = self.doc.clips.as_deref().unwrap_or_default().iter().find(|clip| clip.id == id);
        if existing.is_some_and(|clip| clip.track_id != track_id) { return Err(invalid("MIDI clip belongs to a different track")); }
        if existing.is_none() && self.doc.clips.as_deref().is_some_and(|clips| clips.len() >= 128) {
            return Err(invalid("a Beat supports at most 128 MIDI clips"));
        }
        let result_id = id.clone();
        self.edit(|d| {
            let clips = d.clips.get_or_insert_with(Vec::new);
            let existing = clips.iter().position(|c| c.id == id);
            let clip_idx = if let Some(idx) = existing { Some(idx) } else if clips.len() < 128 {
                clips.push(MidiClip { id: id.clone(), track_id: track_id.clone(), name: String::new(), start_bar: 0, bars: 4,
                    loop_bars: None, notes: vec![], muted: None, extra: BTreeMap::new() });
                Some(clips.len() - 1)
            } else { None };
            if let Some(clip) = clip_idx.and_then(|idx| clips.get_mut(idx)) {
                if let Some(old) = clip.notes.iter_mut().find(|n| n.id == note.id) { *old = note; }
                else { clip.notes.push(note); }
            }
        }); self.persist()?; Ok(result_id)
    }

    pub fn remove_midi_note(&mut self, clip_id: &str, note_id: &str) -> Result<()> {
        if !self.doc.clips.as_deref().unwrap_or_default().iter().any(|clip| clip.id == clip_id) {
            return Err(invalid("unknown MIDI clip"));
        }
        self.edit(|d| if let Some(c) = d.clips.as_mut().and_then(|cs| cs.iter_mut().find(|c| c.id == clip_id)) { c.notes.retain(|n| n.id != note_id); }); self.persist()
    }

    pub fn undo_once(&mut self) -> Result<bool> {
        let Some(previous) = self.undo.pop() else { return Ok(false); };
        self.redo.push(self.doc.clone()); self.doc = previous; self.persist()?; Ok(true)
    }

    pub fn redo_once(&mut self) -> Result<bool> {
        let Some(next) = self.redo.pop() else { return Ok(false); };
        self.undo.push(self.doc.clone()); self.doc = next; self.persist()?; Ok(true)
    }

    pub fn handle_proposal(&mut self, id: &str, apply: bool) -> Result<()> {
        let proposal = self.proposals.proposals.iter().find(|p| p.id == id).cloned().ok_or_else(|| invalid("unknown beat proposal"))?;
        if apply {
            if let Some(changes) = proposal.changes.as_ref() {
                let mut value = serde_json::to_value(&self.doc).map_err(|e| CoreError::Encode { file: "beat.json".into(), message: e.to_string() })?;
                let patch = changes.get("beat").unwrap_or(changes);
                merge_json(&mut value, patch);
                let updated = serde_json::from_value::<BeatDocument>(value)
                    .map_err(|e| CoreError::Decode { file: "beat_proposals.json".into(), message: e.to_string() })?;
                self.edit(|d| *d = updated);
            }
            self.persist()?;
        }
        self.handled.insert(id.into(), if apply { "applied" } else { "dismissed" }.into());
        self.write_handled()
    }

    fn write_handled(&mut self) -> Result<()> {
        let mut app = self.files.read_checked::<Value>("app.json")?.unwrap_or_else(|| json!({}));
        if !app.is_object() { app = json!({}); }
        app["handled_proposals"] = json!(&self.handled);
        self.files.write("app.json", &app)
    }

    fn edit(&mut self, edit: impl FnOnce(&mut BeatDocument)) {
        self.undo.push(self.doc.clone());
        if self.undo.len() > HISTORY_LIMIT { self.undo.remove(0); }
        self.redo.clear();
        edit(&mut self.doc);
        self.doc = self.doc.clone().sanitized();
    }

    fn sync_mixer(&mut self) {
        if let Ok(mut mixer) = self.mixer.lock() { mixer.replace_document(self.doc.clone()); }
    }
}

fn invalid(message: impl Into<String>) -> CoreError { CoreError::InvalidArgument { message: message.into() } }

fn row_exists(doc: &BeatDocument, id: &str) -> bool {
    id == "keys" || id == "bass" || doc.tracks.iter().any(|track| track.id == id)
        || doc.instruments.as_deref().unwrap_or_default().iter().any(|track| track.id == id)
}

fn slugify(title: &str) -> String {
    let mut out = String::new();
    let mut dash = false;
    for ch in title.chars() {
        if ch.is_alphanumeric() {
            if dash && !out.is_empty() { out.push('-'); }
            out.extend(ch.to_lowercase());
            dash = false;
        } else { dash = true; }
    }
    if out.is_empty() { "beat".into() } else { out }
}

fn merge_json(target: &mut Value, patch: &Value) {
    match (target, patch) {
        (Value::Object(dst), Value::Object(src)) => {
            for (key, value) in src {
                if let Some(existing) = dst.get_mut(key) { merge_json(existing, value); }
                else { dst.insert(key.clone(), value.clone()); }
            }
        }
        (dst, src) => *dst = src.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::atomic::testdir::TestDir;

    #[test]
    fn create_open_edit_undo_redo_and_unknown_field_round_trip() {
        let temp = TestDir::new("beat-app");
        let dir = BeatApp::create("Synthetic Beat", Some("trap"), None, temp.path()).unwrap();
        assert!(dir.join("beat.json").exists());
        assert!(dir.join("project.json").exists());
        let mut app = BeatApp::open(&dir).unwrap();
        let mut raw = serde_json::to_value(&app.doc).unwrap();
        raw["au_inserts"] = json!([{"state": "keep"}]);
        app.doc = serde_json::from_value(raw).unwrap();
        app.persist().unwrap();
        let section = app.doc.sections[0].id.clone();
        app.set_keys(None, None, Some(-6.0), Some(-0.25), Some(0.75), Some(true)).unwrap();
        app.set_tempo(151.0).unwrap();
        {
            let mixer = app.mixer.lock().unwrap();
            let keys = mixer.rows().iter().find(|row| row.id == "keys").unwrap();
            assert_eq!(keys.gain_db, -6.0);
            assert_eq!(keys.pan, -0.25);
            assert!(keys.mute);
            assert_eq!(keys.room_send, 0.75);
        }
        let second = app.add_section(Some("Second".into()), Some(1), Some("lofi")).unwrap();
        let third = app.add_section(Some("Third".into()), Some(1), Some("trap")).unwrap();
        app.remove_section(&second).unwrap();
        let fourth = app.add_section(Some("Fourth".into()), Some(1), Some("pop")).unwrap();
        assert_ne!(third, fourth);
        assert_eq!(app.doc.sections.iter().filter(|section| section.id == fourth).count(), 1);
        assert!(app.toggle_hit("missing-section", "kick", 0).is_err());
        app.toggle_hit(&section, "kick", 3).unwrap();
        assert!(app.undo_once().unwrap());
        assert!(app.redo_once().unwrap());
        app.proposals.proposals.push(BeatProposal { id: "invalid".into(), title: None, summary: None,
            changes: Some(json!({"beat": {"tempo": "not a number"}})), extra: BTreeMap::new() });
        assert!(app.handle_proposal("invalid", true).is_err());
        assert!(!app.handled.contains_key("invalid"));
        let saved: Value = app.files.read_checked("beat.json").unwrap().unwrap();
        assert_eq!(saved["au_inserts"][0]["state"], "keep");
    }
}
