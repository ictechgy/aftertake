//! Beat project persistence and edit history. All file changes use the shared atomic project writer.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::error::{CoreError, Result};
use crate::audio::output::{self, Output, OutputFormat, OutputKind};
use crate::audio::player::Chain;
use crate::files::ProjectFiles;
use crate::model::beat::{
    drum_preset_pattern, starter_beat, BeatDocument, BeatProjectMeta, BeatProposal,
    BeatProposalsFile, BeatSection, DrumPattern, InstrumentTrack, MidiClip, MidiNote, StepHit,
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
    output_failed: Arc<AtomicBool>,
    handled: BTreeMap<String, String>,
    disk_signature: Option<[u8; 32]>,
    pub last_conflict_backup: Option<PathBuf>,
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
        let mut files = ProjectFiles::new(root);
        let meta: BeatProjectMeta = files.read_checked("project.json")?.ok_or_else(|| {
            CoreError::io(files.path("project.json"), io::Error::new(io::ErrorKind::NotFound, "no beat project.json"))
        })?;
        if meta.kind != "beat" { return Err(invalid("project.json is not a beat project")); }
        let beat_path = files.path("beat.json");
        let raw = match fs::read(&beat_path) {
            Ok(b) => b,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                return Err(CoreError::io(beat_path, io::Error::new(io::ErrorKind::NotFound, "no beat.json")));
            }
            Err(e) => return Err(CoreError::io(beat_path, e)),
        };
        let disk_signature = Some(crate::link::crypto::sha256(&raw));
        let value: Value = serde_json::from_slice(&raw)
            .map_err(|e| CoreError::Decode { file: "beat.json".into(), message: e.to_string() })?;
        guard_schema_version("beat.json", &value)?;
        let doc: BeatDocument = serde_json::from_value(value).map_err(|e| CoreError::Decode { file: "beat.json".into(), message: e.to_string() })?;
        let doc = doc.sanitized();
        files.mark_seen("beat.json");
        let proposals = files.read_checked::<BeatProposalsFile>("beat_proposals.json")?.unwrap_or(BeatProposalsFile {
            schema_version: Some(SCHEMA_VERSION), proposals: vec![], extra: BTreeMap::new(),
        });
        let handled = files.read_checked::<Value>("app.json")?.unwrap_or_else(|| json!({}))
            .get("handled_proposals").and_then(Value::as_object).map(|m| {
                m.iter().filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_owned()))).collect()
            }).unwrap_or_default();
        let mixer = Arc::new(Mutex::new(BeatMixer::new(doc.clone())));
        Ok(BeatApp { root: root.to_path_buf(), meta, doc, proposals, files, undo: vec![], redo: vec![], mixer, looked: Instant::now(), output: None, output_failed: Arc::default(), handled, disk_signature, last_conflict_backup: None })
    }

    pub fn state_json(&self) -> Value {
        let pending: Vec<&BeatProposal> = self.proposals.proposals.iter()
            .filter(|p| !self.handled.contains_key(&p.id)).collect();
        json!({
            "project": {"dir": self.root.to_string_lossy(), "kind": "beat", "title": self.meta.title,
                "slug": self.meta.slug, "sample_rate": self.meta.sample_rate, "channels": self.meta.channels},
            "beat": self.doc,
            "needs_mac_audio": self.doc.needs_mac_audio(),
            "proposals": pending,
            "can_undo": !self.undo.is_empty(), "can_redo": !self.redo.is_empty(),
        })
    }

    pub(crate) fn take_output_failure(&self) -> bool {
        self.output_failed.swap(false, Ordering::AcqRel)
    }

    fn ensure_output_started(&mut self, kind: OutputKind) -> Result<()> {
        if self.output.is_none() {
            let mixer = self.mixer.clone();
            let make_chain = Arc::new(move |device| Chain::new_beat(mixer.clone(), device));
            let mixer = self.mixer.clone();
            let failed = self.output_failed.clone();
            let on_event = Arc::new(move |event: &output::OutputEvent| {
                if matches!(event, output::OutputEvent::Lost(_)) {
                    mixer.lock().unwrap_or_else(|e| e.into_inner()).pause();
                    failed.store(true, Ordering::Release);
                }
            });
            self.output = Some(output::open(&kind, make_chain, on_event)?);
        }
        if let Some(output) = self.output.as_mut() { output.start()?; }
        Ok(())
    }

    pub fn play(&mut self, kind: OutputKind) -> Result<()> {
        self.ensure_output_started(kind)?;
        self.mixer.lock().unwrap_or_else(|e| e.into_inner()).play();
        Ok(())
    }

    pub fn audition_row(&mut self, row_id: &str, kind: OutputKind) -> Result<bool> {
        let (ok, playing) = {
            let mut mixer = self.mixer.lock().unwrap_or_else(|e| e.into_inner());
            let ok = mixer.audition(row_id);
            (ok, mixer.is_playing())
        };
        if !ok { return Err(invalid(format!("unknown BeatMixer row {row_id}"))); }
        self.ensure_output_started(kind)?;
        Ok(playing)
    }

    pub fn pump(&mut self, frames: usize) -> Option<Vec<f32>> {
        self.output.as_mut().and_then(|output| output.pump(frames))
    }

    pub fn simulate_device_change(&mut self, format: OutputFormat) -> bool {
        self.output.as_mut().is_some_and(|output| output.simulate_device_change(format))
    }

    pub fn output_format(&self) -> Option<OutputFormat> { self.output.as_ref().map(|o| o.format()) }

    fn keep_conflict_copy(&self, bytes: &[u8]) -> Result<PathBuf> {
        let base = format!("beat.conflict-{}", conflict_stamp(SystemTime::now()));
        for n in 1..=1000usize {
            let name = if n == 1 { format!("{base}.json") } else { format!("{base}-{n}.json") };
            let path = self.root.join(name);
            match OpenOptions::new().write(true).create_new(true).open(&path) {
                Ok(mut f) => {
                    f.write_all(bytes).and_then(|_| f.flush()).map_err(|e| CoreError::io(&path, e))?;
                    return Ok(path);
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(CoreError::io(&path, e)),
            }
        }
        Err(CoreError::io(self.root.join(format!("{base}.json")), io::Error::new(io::ErrorKind::AlreadyExists, "too many conflict backups")))
    }

    fn write_document(&mut self, next: &BeatDocument) -> Result<()> {
        let text = crate::files::atomic::to_json_text("beat.json", next)?;
        let data = text.as_bytes();
        let path = self.files.path("beat.json");
        let mut kept = None;
        match fs::read(&path) {
            Ok(existing) => {
                if let Ok(val) = serde_json::from_slice::<Value>(&existing) {
                    guard_schema_version("beat.json", &val)?;
                }
                if self.disk_signature.is_some_and(|sig| sig != crate::link::crypto::sha256(&existing))
                    && existing != data
                {
                    kept = Some(self.keep_conflict_copy(&existing)?);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(CoreError::io(&path, e)),
        }
        crate::files::atomic::write_atomic(&path, data)?;
        self.files.mark_seen("beat.json");
        self.disk_signature = Some(crate::link::crypto::sha256(data));
        if let Some(backup) = kept {
            self.last_conflict_backup = Some(backup);
        }
        Ok(())
    }

    /// Reloads `beat.json` from disk when an external writer modified it. Clears stale local undo/redo history.
    pub fn reload_from_disk(&mut self) -> bool {
        let path = self.files.path("beat.json");
        let Ok(raw) = fs::read(&path) else { return false };
        let sig = crate::link::crypto::sha256(&raw);
        if self.disk_signature == Some(sig) {
            return false;
        }
        let Ok(value) = serde_json::from_slice::<Value>(&raw) else { return false };
        if guard_schema_version("beat.json", &value).is_err() {
            return false;
        }
        let Ok(doc) = serde_json::from_value::<BeatDocument>(value) else { return false };
        self.doc = doc.sanitized();
        self.disk_signature = Some(sig);
        self.files.mark_seen("beat.json");
        self.undo.clear();
        self.redo.clear();
        self.sync_mixer();
        true
    }

    fn apply_edit(&mut self, mix_id: Option<&str>, full_sync: bool, edit: impl FnOnce(&mut BeatDocument)) -> Result<()> {
        let mut next = self.doc.clone();
        edit(&mut next);
        next = next.sanitized();
        next.updated = iso::now();
        self.write_document(&next)?;
        let previous = std::mem::replace(&mut self.doc, next);
        self.record_undo(previous);
        if full_sync {
            self.sync_mixer();
        } else {
            BeatMixer::mix_shared(&self.mixer, self.doc.clone(), mix_id);
        }
        Ok(())
    }

    pub fn persist(&mut self) -> Result<()> {
        let mut next = self.doc.clone().sanitized();
        next.updated = iso::now();
        self.write_document(&next)?;
        self.doc = next;
        self.sync_mixer();
        Ok(())
    }

    pub fn set_tempo(&mut self, tempo: f64) -> Result<()> {
        self.apply_edit(None, true, |d| if tempo.is_finite() { d.tempo = tempo.clamp(50.0, 200.0); })
    }

    pub fn set_swing(&mut self, swing: f64) -> Result<()> {
        self.apply_edit(None, true, |d| if swing.is_finite() { d.swing = swing.clamp(0.5, 0.75); })
    }

    pub fn set_key(&mut self, root: i64, mode: &str) -> Result<()> {
        self.apply_edit(None, true, |d| { d.key.root = root.rem_euclid(12); d.key.mode = if mode == "minor" { "minor" } else { "major" }.into(); })
    }

    pub fn set_humanize(&mut self, on: bool) -> Result<()> {
        self.apply_edit(None, true, |d| d.humanize = on)
    }

    pub fn set_room(&mut self, amount: f64) -> Result<()> {
        self.apply_edit(None, false, |d| if amount.is_finite() { d.room = Some(amount.clamp(0.0, 1.0)); })
    }

    pub fn toggle_hit(&mut self, section_id: &str, track_id: &str, step: usize) -> Result<()> {
        let section = self.doc.sections.iter().find(|section| section.id == section_id)
            .ok_or_else(|| invalid("unknown beat section"))?;
        if !self.doc.tracks.iter().any(|track| track.id == track_id) { return Err(invalid("unknown drum track")); }
        if step >= section.pattern.bars.clamp(1, 4) as usize * 16 { return Err(invalid("drum step is outside the pattern")); }
        self.apply_edit(None, true, |d| {
            let section = d.sections.iter_mut().find(|s| s.id == section_id).expect("validated section");
            let step = step as i64;
            let row = section.pattern.hits.entry(track_id.into()).or_default();
            if row.iter().any(|h| h.step == step) { row.retain(|h| h.step != step); }
            else { row.push(StepHit { step, vel: 0.85, offset: None, ratchet: None, prob: None, extra: BTreeMap::new() }); row.sort_by_key(|h| h.step); }
        })
    }

    pub fn set_hit_velocity(&mut self, section_id: &str, track_id: &str, step: usize, vel: Option<f64>) -> Result<()> {
        let section = self.doc.sections.iter().find(|section| section.id == section_id)
            .ok_or_else(|| invalid("unknown beat section"))?;
        if !self.doc.tracks.iter().any(|track| track.id == track_id) { return Err(invalid("unknown drum track")); }
        if step >= section.pattern.bars.clamp(1, 4) as usize * 16 { return Err(invalid("drum step is outside the pattern")); }
        self.apply_edit(None, true, |d| {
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
        })
    }

    pub fn set_track_mix(&mut self, id: &str, gain_db: Option<f64>, pan: Option<f64>, mute: Option<bool>, solo: Option<bool>, room_send: Option<f64>) -> Result<()> {
        if !row_exists(&self.doc, id) { return Err(invalid("unknown BeatMixer row")); }
        self.apply_edit(Some(id), false, |d| update_mix(d, id, gain_db, pan, mute, solo, room_send))
    }

    pub fn set_track_sound(&mut self, id: &str, sound: &str) -> Result<()> {
        if !row_exists(&self.doc, id) { return Err(invalid("unknown BeatMixer row")); }
        self.apply_edit(None, true, |d| {
            if let Some(t) = d.tracks.iter_mut().find(|t| t.id == id) { t.sound = sound.into(); }
            if id == "keys" { d.keys.sound = sound.into(); }
            if id == "bass" { d.bass.sound = sound.into(); }
            if let Some(t) = d.instruments.as_mut().and_then(|xs| xs.iter_mut().find(|t| t.id == id)) { t.sound = sound.into(); }
        })
    }

    pub fn set_keys(&mut self, sound: Option<String>, rhythm: Option<String>, gain: Option<f64>, pan: Option<f64>, room: Option<f64>, muted: Option<bool>) -> Result<()> {
        let mix_only = sound.is_none() && rhythm.is_none();
        self.apply_edit(mix_only.then_some("keys"), !mix_only, |d| {
            if let Some(v) = sound { d.keys.sound = v; }
            if let Some(v) = rhythm { d.keys.rhythm = v; }
            update_mix(d, "keys", gain, pan, muted, None, room);
        })
    }

    pub fn set_bass(&mut self, sound: Option<String>, rhythm: Option<String>, gain: Option<f64>, pan: Option<f64>, room: Option<f64>, muted: Option<bool>) -> Result<()> {
        let mix_only = sound.is_none() && rhythm.is_none();
        self.apply_edit(mix_only.then_some("bass"), !mix_only, |d| {
            if let Some(v) = sound { d.bass.sound = v; }
            if let Some(v) = rhythm { d.bass.rhythm = v; }
            update_mix(d, "bass", gain, pan, muted, None, room);
        })
    }

    pub fn add_section(&mut self, name: Option<String>, bars: Option<i64>, preset: Option<&str>) -> Result<String> {
        if self.doc.sections.len() >= 32 { return Err(invalid("a Beat supports at most 32 sections")); }
        let mut serial = 1;
        while self.doc.sections.iter().any(|section| section.id == format!("section-{serial}")) { serial += 1; }
        let id = format!("section-{serial}");
        let section_id = id.clone();
        self.apply_edit(None, true, |d| {
            let mut pattern = drum_preset_pattern(preset.unwrap_or("none"));
            if preset.is_none() { pattern.hits.clear(); }
            d.sections.push(crate::model::beat::BeatSection { id: section_id, name: name.unwrap_or_else(|| "구간".into()),
                bars: bars.unwrap_or(4).clamp(1, 64), pattern, chords: vec![None], mute: vec![], fills: None, extra: BTreeMap::new() });
        })?;
        Ok(id)
    }

    pub fn remove_section(&mut self, id: &str) -> Result<()> {
        if !self.doc.sections.iter().any(|section| section.id == id) { return Err(invalid("unknown beat section")); }
        if self.doc.sections.len() <= 1 { return Err(invalid("a beat must keep at least one section")); }
        self.apply_edit(None, true, |d| {
            let Some(idx) = d.sections.iter().position(|s| s.id == id) else { return };
            let orig_start = section_start_bar(&d.sections, idx);
            let orig_bars = d.sections[idx].bars.max(1);
            let orig_end = orig_start + orig_bars;
            d.sections.remove(idx);
            if let Some(mut clips) = d.clips.take() {
                clips.retain(|c| c.start_bar < orig_start || c.start_bar >= orig_end);
                d.clips = (!clips.is_empty()).then_some(clips);
            }
            shift_clips(&mut d.clips, orig_end, -orig_bars, orig_start);
        })
    }

    pub fn duplicate_section(&mut self, id: &str) -> Result<(String, Vec<(String, String)>)> {
        let Some(orig_idx) = self.doc.sections.iter().position(|section| section.id == id) else {
            return Err(invalid("unknown beat section"));
        };
        if self.doc.sections.len() >= 32 {
            return Err(invalid("a Beat supports at most 32 sections"));
        }
        let orig_start = section_start_bar(&self.doc.sections, orig_idx);
        let orig_bars = self.doc.sections[orig_idx].bars.max(1);
        let orig_end = orig_start + orig_bars;
        if let Some(clips) = self.doc.clips.as_deref() {
            let to_clone = clips.iter().filter(|c| c.start_bar >= orig_start && c.start_bar < orig_end).count();
            if clips.len() + to_clone > 128 {
                return Err(invalid("a Beat supports at most 128 MIDI clips"));
            }
        }
        let mut serial = 1;
        while self.doc.sections.iter().any(|section| section.id == format!("section-{serial}")) { serial += 1; }
        let new_id = format!("section-{serial}");
        let mut copy = self.doc.sections[orig_idx].clone();
        copy.id = new_id.clone();
        let mut used_fills: BTreeSet<String> = self
            .doc
            .sections
            .iter()
            .flat_map(|s| s.fills.as_deref().unwrap_or_default())
            .map(|f| f.id.clone())
            .collect();
        if let Some(fills) = &mut copy.fills {
            let mut fill_serial = 1;
            for fill in fills.iter_mut() {
                while used_fills.contains(&format!("fill-{fill_serial}")) { fill_serial += 1; }
                let fid = format!("fill-{fill_serial}");
                used_fills.insert(fid.clone());
                fill.id = fid;
            }
        }
        let mut cloned_clips: Vec<(String, String)> = Vec::new();
        self.apply_edit(None, true, |d| {
            let Some(idx) = d.sections.iter().position(|s| s.id == id) else { return };
            let orig_start = section_start_bar(&d.sections, idx);
            let orig_bars = d.sections[idx].bars.max(1);
            let orig_end = orig_start + orig_bars;
            d.sections.insert(idx + 1, copy);
            shift_clips(&mut d.clips, orig_end, orig_bars, orig_end);
            if let Some(mut clips) = d.clips.take() {
                let mut used_clips: BTreeSet<String> = clips.iter().map(|c| c.id.clone()).collect();
                let mut used_notes: BTreeSet<String> = clips.iter().flat_map(|c| c.notes.iter().map(|n| n.id.clone())).collect();
                let mut clip_serial = 1;
                let mut note_serial = 1;
                let cap = 128usize.saturating_sub(clips.len());
                let clones: Vec<MidiClip> = clips
                    .iter()
                    .filter(|c| c.start_bar >= orig_start && c.start_bar < orig_end)
                    .take(cap)
                    .map(|c| {
                        let mut dup = c.clone();
                        while used_clips.contains(&format!("clip-{clip_serial}")) { clip_serial += 1; }
                        let cid = format!("clip-{clip_serial}");
                        used_clips.insert(cid.clone());
                        cloned_clips.push((c.id.clone(), cid.clone()));
                        dup.id = cid;
                        dup.start_bar += orig_bars;
                        for note in &mut dup.notes {
                            while used_notes.contains(&format!("note-{note_serial}")) { note_serial += 1; }
                            let nid = format!("note-{note_serial}");
                            used_notes.insert(nid.clone());
                            note.id = nid;
                        }
                        dup
                    })
                    .collect();
                clips.extend(clones);
                d.clips = Some(clips);
            }
        })?;
        Ok((new_id, cloned_clips))
    }

    pub fn move_section(&mut self, id: &str, delta: i64) -> Result<()> {
        if delta != -1 && delta != 1 {
            return Err(invalid("delta must be -1 or 1"));
        }
        let Some(idx) = self.doc.sections.iter().position(|section| section.id == id) else {
            return Err(invalid("unknown beat section"));
        };
        let other_isize = idx as isize + delta as isize;
        if other_isize < 0 || other_isize >= self.doc.sections.len() as isize {
            return Ok(());
        }
        let other = other_isize as usize;
        self.apply_edit(None, true, |d| {
            let lo = idx.min(other);
            let hi = idx.max(other);
            let s_lo = section_start_bar(&d.sections, lo);
            let b_lo = d.sections[lo].bars.max(1);
            let s_hi = s_lo + b_lo;
            let b_hi = d.sections[hi].bars.max(1);
            let hi_end = s_hi + b_hi;
            if let Some(clips) = d.clips.as_mut() {
                for clip in clips.iter_mut() {
                    if clip.start_bar >= s_lo && clip.start_bar < s_hi {
                        clip.start_bar += b_hi;
                    } else if clip.start_bar >= s_hi && clip.start_bar < hi_end {
                        clip.start_bar -= b_lo;
                    }
                }
            }
            d.sections.swap(idx, other);
        })
    }

    pub fn set_section(&mut self, id: &str, name: Option<String>, bars: Option<i64>, pattern_bars: Option<i64>, chords: Option<Vec<Option<String>>>) -> Result<()> {
        let Some(orig_idx) = self.doc.sections.iter().position(|section| section.id == id) else {
            return Err(invalid("unknown beat section"));
        };
        let trimmed_name = match name {
            Some(v) => {
                let t = v.trim().to_string();
                if t.is_empty() { return Err(invalid("section name cannot be empty")); }
                Some(t)
            }
            None => None,
        };
        if let Some(v) = bars {
            let clamped = v.clamp(1, 64);
            let old_bars = self.doc.sections[orig_idx].bars.max(1);
            if clamped < old_bars {
                let sec_start = section_start_bar(&self.doc.sections, orig_idx);
                let new_end = sec_start + clamped;
                let old_end = sec_start + old_bars;
                if self.doc.clips.as_deref().unwrap_or_default().iter().any(|c| c.start_bar >= new_end && c.start_bar < old_end && !c.notes.is_empty()) {
                    return Err(invalid("section_shrink_clips_in_removed_bars"));
                }
            }
        }
        self.apply_edit(None, true, |d| {
            let Some(idx) = d.sections.iter().position(|s| s.id == id) else { return };
            if let Some(v) = trimmed_name {
                d.sections[idx].name = v;
            }
            if let Some(v) = bars {
                let clamped = v.clamp(1, 64);
                let old_bars = d.sections[idx].bars.max(1);
                let delta = clamped - old_bars;
                if delta != 0 {
                    let sec_start = section_start_bar(&d.sections, idx);
                    let sec_end = sec_start + old_bars;
                    let new_end = sec_start + clamped;
                    d.sections[idx].bars = clamped;
                    if delta < 0 {
                        if let Some(mut clips) = d.clips.take() {
                            clips.retain(|c| !(c.start_bar >= new_end && c.start_bar < sec_end && c.notes.is_empty()));
                            d.clips = (!clips.is_empty()).then_some(clips);
                        }
                    }
                    shift_clips(&mut d.clips, sec_end, delta, new_end);
                }
            }
            if let Some(pb) = pattern_bars {
                resize_pattern(&mut d.sections[idx].pattern, pb);
            }
            if let Some(v) = chords {
                d.sections[idx].chords = v;
            }
        })
    }

    pub fn apply_drum_preset(&mut self, id: &str, preset: &str) -> Result<()> {
        if !self.doc.sections.iter().any(|section| section.id == id) { return Err(invalid("unknown beat section")); }
        self.apply_edit(None, true, |d| if let Some(s) = d.sections.iter_mut().find(|s| s.id == id) { s.pattern = drum_preset_pattern(preset); })
    }

    pub fn add_instrument(&mut self, name: String, sound: Option<String>) -> Result<String> {
        let instruments = self.doc.instruments.as_deref().unwrap_or_default();
        if instruments.len() >= 16 { return Err(invalid("a Beat supports at most 16 instrument tracks")); }
        let mut serial = 1;
        while instruments.iter().any(|item| item.id == format!("instrument-{serial}")) { serial += 1; }
        let id = format!("instrument-{serial}");
        let next = id.clone();
        self.apply_edit(None, true, |d| {
            let items = d.instruments.get_or_insert_with(Vec::new);
            items.push(InstrumentTrack { id: next, name: name.clone(), sound: sound.unwrap_or_else(|| "lead".into()),
                gain_db: 0.0, pan: 0.0, room_send: 0.3, octave: None, color: None, muted: None, au_instrument: None, extra: BTreeMap::new() });
        })?;
        Ok(id)
    }

    /// `start_bar`: where a clip that is not there yet begins (song bars, 0-based); an existing clip stays put.
    pub fn set_midi_note(&mut self, clip_id: Option<String>, track_id: String, note: MidiNote, start_bar: Option<i64>) -> Result<String> {
        let id = clip_id.unwrap_or_else(|| "clip-1".into());
        if !row_exists(&self.doc, &track_id) { return Err(invalid("unknown MIDI track")); }
        if !note.step.is_finite() || !note.len.is_finite() || !note.vel.is_finite() { return Err(invalid("MIDI note has a non-finite value")); }
        let existing = self.doc.clips.as_deref().unwrap_or_default().iter().find(|clip| clip.id == id);
        if existing.is_some_and(|clip| clip.track_id != track_id) { return Err(invalid("MIDI clip belongs to a different track")); }
        if existing.is_none() && self.doc.clips.as_deref().is_some_and(|clips| clips.len() >= 128) {
            return Err(invalid("a Beat supports at most 128 MIDI clips"));
        }
        let start_bar = start_bar.unwrap_or(0);
        if existing.is_none() && !(0..self.doc.total_bars().max(1)).contains(&start_bar) {
            return Err(invalid("a new MIDI clip starts outside the song"));
        }
        let result_id = id.clone();
        self.apply_edit(None, true, |d| {
            let clips = d.clips.get_or_insert_with(Vec::new);
            let existing = clips.iter().position(|c| c.id == id);
            let clip_idx = if let Some(idx) = existing { Some(idx) } else if clips.len() < 128 {
                clips.push(MidiClip { id: id.clone(), track_id: track_id.clone(), name: String::new(), start_bar, bars: 4,
                    loop_bars: None, notes: vec![], muted: None, extra: BTreeMap::new() });
                Some(clips.len() - 1)
            } else { None };
            if let Some(clip) = clip_idx.and_then(|idx| clips.get_mut(idx)) {
                if let Some(old) = clip.notes.iter_mut().find(|n| n.id == note.id) { *old = note; }
                else { clip.notes.push(note); }
            }
        })?;
        Ok(result_id)
    }

    pub fn remove_midi_note(&mut self, clip_id: &str, note_id: &str) -> Result<()> {
        if !self.doc.clips.as_deref().unwrap_or_default().iter().any(|clip| clip.id == clip_id) {
            return Err(invalid("unknown MIDI clip"));
        }
        self.apply_edit(None, true, |d| if let Some(c) = d.clips.as_mut().and_then(|cs| cs.iter_mut().find(|c| c.id == clip_id)) { c.notes.retain(|n| n.id != note_id); })
    }

    pub fn undo_once(&mut self) -> Result<bool> {
        let Some(mut target) = self.undo.last().cloned() else { return Ok(false); };
        target = target.sanitized();
        target.updated = iso::now();
        self.write_document(&target)?;
        let _ = self.undo.pop();
        let current = std::mem::replace(&mut self.doc, target);
        self.redo.push(current);
        self.sync_mixer();
        Ok(true)
    }

    pub fn redo_once(&mut self) -> Result<bool> {
        let Some(mut target) = self.redo.last().cloned() else { return Ok(false); };
        target = target.sanitized();
        target.updated = iso::now();
        self.write_document(&target)?;
        let _ = self.redo.pop();
        let current = std::mem::replace(&mut self.doc, target);
        self.undo.push(current);
        self.sync_mixer();
        Ok(true)
    }

    pub fn handle_proposal(&mut self, id: &str, apply: bool) -> Result<()> {
        let proposal = self.proposals.proposals.iter().find(|p| p.id == id).cloned().ok_or_else(|| invalid("unknown beat proposal"))?;
        // Validate receipt destinations before changing the music. Mac and Python use
        // app.json, and the Windows receipt file mirrors the same decisions.
        let mut app = self.files.read_checked::<Value>("app.json")?.unwrap_or_else(|| json!({}));
        if !app.is_object() { return Err(invalid("expected a beat app.json object")); }
        guard_schema_version("app.json", &app)?;
        if let Some(existing) = self.files.read_checked::<Value>("beat_proposals_handled.json")? {
            guard_schema_version("beat_proposals_handled.json", &existing)?;
        }
        let mut handled = self.handled.clone();
        if let Some(receipts) = app.get("handled_proposals").and_then(Value::as_object) {
            handled.extend(receipts.iter().filter_map(|(key, v)| v.as_str().map(|s| (key.clone(), s.to_owned()))));
        }
        if handled.contains_key(id) { return Err(invalid("beat proposal already handled")); }
        if apply {
            let candidate = if let Some(beat) = proposal.beat {
                beat
            } else if let Some(changes) = proposal.changes {
                let patch = changes.get("beat").unwrap_or(&changes);
                if !patch.is_object() { return Err(invalid("expected a beat proposal object")); }
                let mut value = serde_json::to_value(&self.doc).map_err(|e| CoreError::Encode { file: "beat.json".into(), message: e.to_string() })?;
                merge_json(&mut value, patch);
                value
            } else {
                return Err(invalid("beat proposal has neither beat nor changes"));
            };
            guard_schema_version("beat.json", &candidate)?;
            let mut updated = serde_json::from_value::<BeatDocument>(candidate)
                .map_err(|e| invalid(format!("invalid beat proposal: {e}")))?.sanitized();
            updated.updated.clone_from(&self.doc.updated);
            if updated == self.doc { return Err(invalid("beat proposal contains no changes")); }
            updated.updated = iso::now();
            self.write_document(&updated)?;
            let previous = std::mem::replace(&mut self.doc, updated);
            self.record_undo(previous);
            self.sync_mixer();
        }
        handled.insert(id.into(), if apply { "applied" } else { "dismissed" }.into());
        app["handled_proposals"] = json!(&handled);
        self.files.write("app.json", &app)?;
        self.handled = handled;
        self.files.write("beat_proposals_handled.json", &json!({"schema_version": SCHEMA_VERSION, "handled": self.handled}))
    }

    fn record_undo(&mut self, previous: BeatDocument) {
        self.undo.push(previous);
        if self.undo.len() > HISTORY_LIMIT { self.undo.remove(0); }
        self.redo.clear();
    }

    pub(crate) fn sync_mixer(&self) {
        BeatMixer::replace_shared(&self.mixer, self.doc.clone());
    }
}

fn invalid(message: impl Into<String>) -> CoreError { CoreError::InvalidArgument { message: message.into() } }

fn section_start_bar(sections: &[BeatSection], idx: usize) -> i64 {
    sections.iter().take(idx).map(|s| s.bars.max(1)).sum()
}

fn shift_clips(clips: &mut Option<Vec<MidiClip>>, from_bar: i64, delta_bars: i64, min_bar: i64) {
    if delta_bars == 0 {
        return;
    }
    if let Some(list) = clips.as_mut() {
        for clip in list.iter_mut() {
            if clip.start_bar >= from_bar {
                clip.start_bar = (clip.start_bar + delta_bars).max(min_bar);
            }
        }
    }
}

fn resize_pattern(pattern: &mut DrumPattern, new_bars: i64) {
    let n = [1, 2, 4].into_iter().min_by_key(|x| new_bars.abs_diff(*x)).unwrap_or(1);
    let old = pattern.bars.clamp(1, 4) * 16;
    let target = n * 16;
    let reps = ((target + old - 1) / old).max(1);
    let mut out: BTreeMap<String, Vec<StepHit>> = BTreeMap::new();
    for (track, row) in &pattern.hits {
        let mut hits = Vec::new();
        for rep in 0..reps {
            for hit in row {
                let step = hit.step + rep * old;
                if step >= 0 && step < target {
                    let mut copy = hit.clone();
                    copy.step = step;
                    hits.push(copy);
                }
            }
        }
        if !hits.is_empty() {
            hits.sort_by_key(|h| h.step);
            hits.dedup_by_key(|h| h.step);
            out.insert(track.clone(), hits);
        }
    }
    pattern.bars = n;
    pattern.hits = out;
}

fn conflict_stamp(now: SystemTime) -> String {
    let secs = now.duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let (hour, minute, sec) = (rem / 3_600, (rem % 3_600) / 60, rem % 60);
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(month <= 2);
    format!("{year:04}{month:02}{day:02}-{hour:02}{minute:02}{sec:02}")
}

fn update_mix(doc: &mut BeatDocument, id: &str, gain: Option<f64>, pan: Option<f64>,
              mute: Option<bool>, solo: Option<bool>, room: Option<f64>) {
    let gain = gain.filter(|v| v.is_finite());
    let pan = pan.filter(|v| v.is_finite());
    let room = room.filter(|v| v.is_finite());
    if let Some(t) = doc.tracks.iter_mut().find(|t| t.id == id) {
        t.gain_db = gain.unwrap_or(t.gain_db);
        t.pan = pan.unwrap_or(t.pan);
        t.room_send = room.or(t.room_send);
    } else if id == "keys" {
        doc.keys.gain_db = gain.unwrap_or(doc.keys.gain_db);
        doc.keys.pan = pan.or(doc.keys.pan);
        doc.keys.room_send = room.or(doc.keys.room_send);
        doc.keys.muted = mute.or(doc.keys.muted);
    } else if id == "bass" {
        doc.bass.gain_db = gain.unwrap_or(doc.bass.gain_db);
        doc.bass.pan = pan.or(doc.bass.pan);
        doc.bass.room_send = room.or(doc.bass.room_send);
        doc.bass.muted = mute.or(doc.bass.muted);
    } else if let Some(t) = doc.instruments.as_mut().and_then(|xs| xs.iter_mut().find(|t| t.id == id)) {
        t.gain_db = gain.unwrap_or(t.gain_db);
        t.pan = pan.unwrap_or(t.pan);
        t.room_send = room.unwrap_or(t.room_send);
        t.muted = mute.or(t.muted);
    }
    if mute.is_some() || solo.is_some() {
        let strip = doc.mixer.get_or_insert_with(BTreeMap::new).entry(id.into()).or_insert_with(|| json!({}));
        if !strip.is_object() { *strip = json!({}); }
        if let Some(v) = mute { strip["mute"] = json!(v); }
        if let Some(v) = solo { strip["solo"] = json!(v); }
    }
}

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
        let track = app.add_instrument("Lead".into(), None).unwrap();
        let note = |id: &str| MidiNote { id: id.into(), pitch: 60, step: 0.0, len: 1.0, vel: 0.8, extra: BTreeMap::new() };
        let last = app.doc.total_bars() - 1;
        assert!(app.set_midi_note(Some("late".into()), track.clone(), note("n1"), Some(last + 1)).is_err());
        app.set_midi_note(Some("late".into()), track.clone(), note("n1"), Some(last)).unwrap();
        app.set_midi_note(Some("late".into()), track, note("n2"), Some(0)).unwrap();
        let clip = app.doc.clips.as_ref().unwrap().iter().find(|c| c.id == "late").unwrap();
        assert_eq!((clip.start_bar, clip.notes.len()), (last, 2));
        assert!(app.undo_once().unwrap());
        assert!(app.redo_once().unwrap());
        app.proposals.proposals.push(serde_json::from_value(json!({
            "id": "invalid", "changes": {"beat": {"tempo": "not a number"}}
        })).unwrap());
        assert!(app.handle_proposal("invalid", true).is_err());
        assert!(!app.handled.contains_key("invalid"));
        let saved: Value = app.files.read_checked("beat.json").unwrap().unwrap();
        assert_eq!(saved["au_inserts"][0]["state"], "keep");
    }

    #[test]
    fn midi_note_pitch_is_clamped_to_canonical_piano_range() {
        let temp = TestDir::new("beat-pitch-clamp");
        let dir = BeatApp::create("Pitch Beat", None, None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        let track = app.add_instrument("Keys".into(), None).unwrap();
        let note = |id: &str, pitch: i64| MidiNote { id: id.into(), pitch, step: 0.0, len: 1.0, vel: 0.8, extra: BTreeMap::new() };
        app.set_midi_note(Some("c1".into()), track.clone(), note("low", 5), Some(0)).unwrap();
        app.set_midi_note(Some("c1".into()), track, note("high", 125), Some(0)).unwrap();
        let notes = &app.doc.clips.as_ref().unwrap()[0].notes;
        assert_eq!(notes.iter().find(|n| n.id == "low").unwrap().pitch, 21);
        assert_eq!(notes.iter().find(|n| n.id == "high").unwrap().pitch, 108);
        let mut raw_doc = app.doc.clone();
        raw_doc.clips.as_mut().unwrap()[0].notes[0].pitch = 10;
        let sanitized = raw_doc.sanitized();
        assert_eq!(sanitized.clips.as_ref().unwrap()[0].notes[0].pitch, 21);
    }

    #[test]
    fn audition_row_plays_voice_without_starting_transport() {
        let temp = TestDir::new("beat-audition");
        let dir = BeatApp::create("Audition Beat", Some("trap"), None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        let kind = OutputKind::Headless(OutputFormat { sample_rate: 48_000.0, channels: 2 });
        assert!(!app.audition_row("keys", kind.clone()).unwrap());
        let audio = app.pump(1024).unwrap();
        assert!(audio.iter().any(|x| x.abs() > 0.001));
        assert!(!app.mixer.lock().unwrap().is_playing());
        assert_eq!(app.mixer.lock().unwrap().snapshot().frame, 0);
        app.play(kind.clone()).unwrap();
        assert!(app.audition_row("keys", kind).unwrap());
        assert!(app.mixer.lock().unwrap().is_playing());
    }

    fn proposed(temp: &TestDir) -> BeatApp {
        let dir = BeatApp::create("Proposal", None, None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        let mut beat = app.doc.clone();
        beat.tempo = 123.0;
        app.files.write("beat_proposals.json", &json!({"schema_version":1,"proposals":[
            {"id":"p1", "label":"Faster", "note":"Demo", "created":"now", "base_updated":app.doc.updated,
             "beat":beat, "audio_base":{"file":"bases/demo.wav"}},
            {"id":"p2","beat":{"tempo":120}}, {"id":"p3","label":"Empty"}, {"id":"p4","changes":{}},
            {"id":"legacy","title":"Older", "changes":{"tempo":100}}
        ]})).unwrap();
        BeatApp::open(&dir).unwrap()
    }

    #[test]
    fn python_proposal_replaces_the_document_and_persists_receipts() {
        let temp = TestDir::new("proposal");
        let mut app = proposed(&temp);
        assert_eq!(app.state_json()["proposals"][0]["label"], "Faster");
        let old = app.doc.clone();
        app.files.write("app.json", &json!({"handled_proposals":{"old":"dismissed"}, "keep":1})).unwrap();
        app.handle_proposal("p1", true).unwrap();
        assert_eq!(app.undo, [old]);
        assert_eq!(app.files.read::<Value>("app.json").unwrap()["keep"], 1);
        let reopened = BeatApp::open(&app.root).unwrap();
        assert_eq!(reopened.doc.tempo, 123.0);
        assert_eq!(reopened.handled["p1"], "applied");
        assert_eq!(reopened.handled["old"], "dismissed");
        assert_eq!(reopened.files.read::<Value>("beat_proposals_handled.json").unwrap()["handled"]["p1"], "applied");
        app.handle_proposal("legacy", true).unwrap();
        assert_eq!(app.doc.tempo, 100.0);
    }

    #[test]
    fn malformed_and_empty_proposals_remain_pending() {
        let temp = TestDir::new("bad-proposal");
        let mut app = proposed(&temp);
        let old = app.doc.clone();
        for id in ["p2", "p3", "p4"] {
            assert!(matches!(app.handle_proposal(id, true), Err(CoreError::InvalidArgument { .. })));
        }
        assert_eq!(app.doc, old);
        assert!(app.undo.is_empty() && app.handled.is_empty());
        assert!(!app.files.exists("app.json") && !app.files.exists("beat_proposals_handled.json"));
    }

    #[test]
    fn proposal_persist_failure_keeps_document_mixer_history_and_receipts() {
        let temp = TestDir::new("proposal-failed");
        let mut app = proposed(&temp);
        let old = app.doc.clone();
        app.redo.push(old.clone());
        app.files.write("beat.json", &json!({"schema_version":99})).unwrap();
        assert!(app.handle_proposal("p1", true).is_err());
        assert_eq!(app.doc, old);
        assert_eq!(app.mixer.lock().unwrap().document(), &old);
        assert_eq!(app.redo, [old]);
        assert!(app.undo.is_empty() && app.handled.is_empty());
        assert!(!app.files.exists("app.json") && !app.files.exists("beat_proposals_handled.json"));
        assert_eq!(app.files.read::<Value>("beat.json").unwrap()["schema_version"], 99);
    }

    #[test]
    fn mix_is_saved_on_each_track_and_only_switches_are_in_the_strip() {
        let temp = TestDir::new("beat-mix");
        let dir = BeatApp::create("Mix", None, None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        let instrument = app.add_instrument("Lead".into(), None).unwrap();
        let ids = ["kick", "keys", "bass", &instrument];
        for id in ids {
            app.set_track_mix(id, Some(-8.25), Some(-0.5), Some(true), Some(false), Some(0.625)).unwrap();
        }
        let raw: Value = app.files.read("beat.json").unwrap();
        for (id, track) in ids.into_iter().zip([&raw["tracks"][0], &raw["keys"], &raw["bass"], &raw["instruments"][0]]) {
            assert_eq!(track["gain_db"], -8.25);
            assert_eq!(track["pan"], -0.5);
            assert_eq!(track["room_send"], 0.625);
            if id != "kick" { assert_eq!(track["muted"], true); }
            assert_eq!(raw["mixer"][id], json!({"mute":true, "solo":false}));
        }
        let app = BeatApp::open(&dir).unwrap();
        let mixer = app.mixer.lock().unwrap();
        for id in ids {
            let row = mixer.rows().iter().find(|r| r.id == id).unwrap();
            assert_eq!((row.gain_db, row.pan, row.room_send, row.mute), (-8.25, -0.5, 0.625, true));
        }
    }

    #[test]
    fn legacy_strips_fill_defaults_only_and_never_override_later_edits() {
        let temp = TestDir::new("beat-mix-legacy");
        let dir = BeatApp::create("Legacy", None, None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        let mut raw: Value = app.files.read("beat.json").unwrap();
        raw["mixer"] = json!({"kick":{"gain_db":-6.0, "pan":0.5, "room_send":0.25, "fx":"keep"},
                               "hat":{"pan":-0.5}, "keys":{"gain_db":-12.0,"pan":0.75,"room_send":0.875}});
        raw["keys"]["gain_db"] = json!(-2.0);
        raw["keys"]["pan"] = json!(-0.25);
        raw["keys"]["room_send"] = json!(0.125);
        app.files.write("beat.json", &raw).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        {
            let mixer = app.mixer.lock().unwrap();
            let kick = &mixer.rows()[0];
            assert_eq!((kick.gain_db, kick.pan, kick.room_send), (-6.0, 0.5, 0.25));
            assert_eq!(mixer.rows().iter().find(|r| r.id == "hat").unwrap().pan, -0.5);
            let keys = mixer.rows().iter().find(|r| r.id == "keys").unwrap();
            assert_eq!((keys.gain_db, keys.pan, keys.room_send), (-2.0, -0.25, 0.125));
        }
        app.set_track_mix("kick", Some(0.0), None, None, None, None).unwrap();
        let doc = BeatApp::open(&dir).unwrap().doc;
        assert_eq!((doc.tracks[0].gain_db, doc.tracks[0].pan, doc.tracks[0].room_send), (0.0, 0.5, Some(0.25)));
        assert_eq!(doc.mixer.unwrap()["kick"], json!({"fx":"keep"}));
    }

    #[test]
    fn external_edit_writes_conflict_copy_reload_clears_history_and_errors_roll_back() {
        let temp = TestDir::new("beat-p03");
        let dir = BeatApp::create("Conflict", Some("trap"), None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        app.set_tempo(128.0).unwrap();

        // 1. External edit before poll + local edit -> conflict backup keeps exact external bytes
        let mut ext = app.doc.clone();
        ext.tempo = 77.0;
        let ext_text = crate::files::atomic::to_json_text("beat.json", &ext).unwrap();
        crate::files::atomic::write_atomic(&dir.join("beat.json"), ext_text.as_bytes()).unwrap();

        app.set_tempo(136.0).unwrap();
        assert_eq!(app.doc.tempo, 136.0);
        let backup = app.last_conflict_backup.clone().expect("conflict backup written");
        assert!(backup.file_name().unwrap().to_string_lossy().starts_with("beat.conflict-"));
        assert_eq!(fs::read(&backup).unwrap(), ext_text.as_bytes());
        let saved: BeatDocument = app.files.read("beat.json").unwrap();
        assert_eq!(saved.tempo, 136.0);

        // 2. External edit + reload_from_disk clears undo/redo so undo cannot clobber external state
        assert!(!app.undo.is_empty());
        let mut ext2 = saved;
        ext2.tempo = 94.0;
        let ext2_text = crate::files::atomic::to_json_text("beat.json", &ext2).unwrap();
        crate::files::atomic::write_atomic(&dir.join("beat.json"), ext2_text.as_bytes()).unwrap();
        assert!(app.reload_from_disk());
        assert_eq!(app.doc.tempo, 94.0);
        assert!(app.undo.is_empty());
        assert!(app.redo.is_empty());
        assert!(!app.undo_once().unwrap());

        // 3. Persist failure (newer schema_version) rolls back set_tempo, undo_once, and redo_once atomically
        app.set_tempo(142.0).unwrap();
        app.set_tempo(148.0).unwrap();
        assert!(app.undo_once().unwrap());
        assert_eq!(app.doc.tempo, 142.0);
        crate::files::atomic::write_atomic(&dir.join("beat.json"), br#"{"schema_version":99}"#).unwrap();

        let before = app.doc.clone();
        let before_undo = app.undo.clone();
        let before_redo = app.redo.clone();
        assert!(app.set_tempo(160.0).is_err());
        assert!(app.undo_once().is_err());
        assert!(app.redo_once().is_err());
        assert_eq!(app.doc, before);
        assert_eq!(app.undo, before_undo);
        assert_eq!(app.redo, before_redo);
        assert_eq!(app.mixer.lock().unwrap().document(), &before);
    }

    #[test]
    fn section_rename_resize_pattern_duplicate_move_and_remove_shift_clips() {
        let temp = TestDir::new("beat-section-ops");
        let dir = BeatApp::create("Section Ops", Some("boombap"), None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        let s0 = app.doc.sections[0].id.clone();
        app.doc.sections.truncate(1);
        app.doc.sections[0].bars = 2;
        app.doc.sections[0].pattern = DrumPattern {
            bars: 1,
            hits: BTreeMap::from([(
                "kick".to_string(),
                vec![StepHit { step: 0, vel: 0.9, offset: None, ratchet: None, prob: None, extra: BTreeMap::new() }],
            )]),
            extra: BTreeMap::new(),
        };
        app.doc.sections[0].fills = Some(vec![crate::model::beat::DrumFill {
            id: "fill-1".into(),
            name: "Roll".into(),
            start_bar: 1,
            bars: 1,
            hits: BTreeMap::new(),
            replace: true,
            extra: BTreeMap::new(),
        }]);
        app.persist().unwrap();

        let s1 = app.add_section(Some("Verse".into()), Some(4), Some("lofi")).unwrap();
        let inst = app.add_instrument("Lead".into(), None).unwrap();
        let note = |id: &str| MidiNote { id: id.into(), pitch: 60, step: 0.0, len: 1.0, vel: 0.8, extra: BTreeMap::new() };
        app.set_midi_note(Some("clip-1".into()), inst.clone(), note("note-1"), Some(0)).unwrap();
        app.set_midi_note(Some("clip-2".into()), inst.clone(), note("note-2"), Some(2)).unwrap();

        // Rename & empty-name refusal
        assert!(app.set_section(&s0, Some("   ".into()), None, None, None).is_err());
        app.set_section(&s0, Some("  Intro  ".into()), None, None, None).unwrap();
        assert_eq!(app.doc.sections[0].name, "Intro");

        // Resize bars 2 -> 4 shifts clip-2 from bar 2 to bar 4
        app.set_section(&s0, None, Some(4), None, None).unwrap();
        assert_eq!(app.doc.clips.as_ref().unwrap().iter().find(|c| c.id == "clip-2").unwrap().start_bar, 4);

        // Resize pattern bars 1 -> 2 -> 4 repeats kick, 4 -> 1 truncates
        app.set_section(&s0, None, None, Some(2), None).unwrap();
        let steps_2: Vec<i64> = app.doc.sections[0].pattern.hits["kick"].iter().map(|h| h.step).collect();
        assert_eq!((app.doc.sections[0].pattern.bars, steps_2), (2, vec![0, 16]));
        app.set_section(&s0, None, None, Some(4), None).unwrap();
        let steps_4: Vec<i64> = app.doc.sections[0].pattern.hits["kick"].iter().map(|h| h.step).collect();
        assert_eq!((app.doc.sections[0].pattern.bars, steps_4), (4, vec![0, 16, 32, 48]));
        app.set_section(&s0, None, None, Some(1), None).unwrap();
        let steps_1: Vec<i64> = app.doc.sections[0].pattern.hits["kick"].iter().map(|h| h.step).collect();
        assert_eq!((app.doc.sections[0].pattern.bars, steps_1), (1, vec![0]));

        // Duplicate s0 -> unique section/fill/clip/note IDs and clip-2 shifts from 4 to 8
        let (dup_id, cloned_map) = app.duplicate_section(&s0).unwrap();
        assert_ne!(dup_id, s0);
        assert_eq!(cloned_map.len(), 1);
        assert_eq!(cloned_map[0].0, "clip-1");
        assert_eq!(app.doc.sections[1].id, dup_id);
        let fill_ids: BTreeSet<_> = app.doc.sections.iter().flat_map(|s| s.fills.as_deref().unwrap_or_default()).map(|f| f.id.as_str()).collect();
        assert_eq!(fill_ids.len(), 2);
        let clips = app.doc.clips.as_ref().unwrap();
        assert_eq!(clips.len(), 3);
        assert_eq!(clips.iter().find(|c| c.id == "clip-2").unwrap().start_bar, 8);
        let dup_clip = clips.iter().find(|c| c.id != "clip-1" && c.id != "clip-2").unwrap();
        assert_eq!(dup_clip.id, cloned_map[0].1);
        assert_eq!(dup_clip.start_bar, 4);
        assert_ne!(dup_clip.notes[0].id, "note-1");
        let dup_clip_id = dup_clip.id.clone();

        // Move section: invalid delta rejected, out-of-bounds is no-op without undo
        assert!(app.move_section(&s0, 2).is_err());
        let undo_len = app.undo.len();
        app.move_section(&s0, -1).unwrap();
        assert_eq!(app.undo.len(), undo_len);
        // Move s1 (4 bars, starts at 8) up past dup_id (4 bars, starts at 4)
        app.move_section(&s1, -1).unwrap();
        assert_eq!(app.doc.sections.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(), vec![s0.as_str(), s1.as_str(), dup_id.as_str()]);
        assert_eq!(app.doc.clips.as_ref().unwrap().iter().find(|c| c.id == "clip-2").unwrap().start_bar, 4);
        assert_eq!(app.doc.clips.as_ref().unwrap().iter().find(|c| c.id == dup_clip_id).unwrap().start_bar, 8);
        assert!(app.undo_once().unwrap());
        assert_eq!(app.doc.sections[1].id, dup_id);
        assert!(app.redo_once().unwrap());
        assert_eq!(app.doc.sections[1].id, s1);

        // Remove middle section s1 removes clip-2 and shifts dup_clip back from 8 to 4
        app.remove_section(&s1).unwrap();
        let remaining = app.doc.clips.as_ref().unwrap();
        assert!(remaining.iter().all(|c| c.id != "clip-2"));
        assert_eq!(remaining.iter().find(|c| c.id == dup_clip_id).unwrap().start_bar, 4);

        // 32-section cap on duplicate
        while app.doc.sections.len() < 32 {
            app.add_section(Some("Extra".into()), Some(1), None).unwrap();
        }
        assert!(app.duplicate_section(&s0).is_err());

        // 128-clip cap on duplicate
        let cap_temp = TestDir::new("beat-section-clip-cap");
        let cap_dir = BeatApp::create("Cap Ops", Some("boombap"), None, cap_temp.path()).unwrap();
        let mut temp2 = BeatApp::open(&cap_dir).unwrap();
        let inst2 = temp2.add_instrument("Cap".into(), None).unwrap();
        let sec0 = temp2.doc.sections[0].id.clone();
        temp2.doc.sections[0].bars = 2;
        temp2.doc.clips = Some((0..128).map(|i| MidiClip {
            id: format!("fill-clip-{i}"),
            track_id: inst2.clone(),
            name: String::new(),
            start_bar: 0,
            bars: 1,
            loop_bars: None,
            notes: vec![],
            muted: None,
            extra: BTreeMap::new(),
        }).collect());
        temp2.persist().unwrap();
        let err = temp2.duplicate_section(&sec0).unwrap_err();
        assert!(err.to_string().contains("128 MIDI clips"));
        assert_eq!(temp2.doc.sections.len(), 1);
        assert_eq!(temp2.doc.clips.as_ref().unwrap().len(), 128);
        let empty_sec = temp2.add_section(Some("Empty".into()), Some(2), None).unwrap();
        let (_, cap_cloned) = temp2.duplicate_section(&empty_sec).unwrap();
        assert!(cap_cloned.is_empty());
        assert_eq!(temp2.doc.clips.as_ref().unwrap().len(), 128);
    }

    #[test]
    fn shrinking_section_rejects_clips_in_removed_bars() {
        let temp = TestDir::new("beat-shrink-clip-guard");
        let dir = BeatApp::create("Shrink Guard", Some("boombap"), None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        let s0 = app.doc.sections[0].id.clone();
        app.doc.sections.truncate(1);
        app.doc.sections[0].bars = 8;
        app.persist().unwrap();
        let s1 = app.add_section(Some("B".into()), Some(4), None).unwrap();
        let inst = app.add_instrument("Lead".into(), None).unwrap();
        let note = |id: &str| MidiNote { id: id.into(), pitch: 60, step: 0.0, len: 1.0, vel: 0.8, extra: BTreeMap::new() };
        app.set_midi_note(Some("clip-in-removed".into()), inst.clone(), note("n1"), Some(4)).unwrap();
        app.set_midi_note(Some("clip-in-b".into()), inst.clone(), note("n2"), Some(8)).unwrap();

        let undo_len = app.undo.len();
        let err = app.set_section(&s0, Some("Renamed".into()), Some(4), None, None).unwrap_err();
        assert!(err.to_string().contains("section_shrink_clips_in_removed_bars"));
        assert_eq!(app.doc.sections[0].bars, 8);
        assert_ne!(app.doc.sections[0].name, "Renamed");
        assert_eq!(app.undo.len(), undo_len);

        // Single-section song with clip at bar 4 must also refuse shrinking to 4.
        let single_temp = TestDir::new("beat-shrink-single-guard");
        let single_dir = BeatApp::create("Single Guard", Some("boombap"), None, single_temp.path()).unwrap();
        let mut single = BeatApp::open(&single_dir).unwrap();
        let only = single.doc.sections[0].id.clone();
        single.doc.sections.truncate(1);
        single.doc.sections[0].bars = 8;
        single.persist().unwrap();
        let single_inst = single.add_instrument("Keys".into(), None).unwrap();
        single.set_midi_note(Some("clip-mid".into()), single_inst, note("n3"), Some(4)).unwrap();
        assert!(single.set_section(&only, None, Some(4), None, None).is_err());
        assert_eq!(single.doc.sections[0].bars, 8);

        // Emptying the clip in removed bars allows shrinking safely, prunes the empty clip (undoable), and preserves clip-in-b at bar 4.
        app.set_midi_note(Some("clip-kept".into()), inst, note("n4"), Some(2)).unwrap();
        app.remove_midi_note("clip-in-removed", "n1").unwrap();
        app.set_section(&s0, None, Some(4), None, None).unwrap();
        assert!(app.doc.clips.as_ref().unwrap().iter().all(|c| c.id != "clip-in-removed"));
        assert_eq!(app.doc.clips.as_ref().unwrap().iter().find(|c| c.id == "clip-kept").unwrap().start_bar, 2);
        assert_eq!(app.doc.clips.as_ref().unwrap().iter().find(|c| c.id == "clip-in-b").unwrap().start_bar, 4);
        assert!(app.undo_once().unwrap());
        assert_eq!(app.doc.sections[0].bars, 8);
        assert!(app.doc.clips.as_ref().unwrap().iter().any(|c| c.id == "clip-in-removed"));
        assert_eq!(app.doc.clips.as_ref().unwrap().iter().find(|c| c.id == "clip-in-b").unwrap().start_bar, 8);
        assert!(app.redo_once().unwrap());
        app.remove_section(&s1).unwrap();
        let kept = app.doc.clips.as_ref().unwrap();
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].id, "clip-kept");
        assert_eq!(kept[0].start_bar, 2);
    }

    #[test]
    fn duplicate_section_returns_source_to_clone_clip_mapping() {
        let temp = TestDir::new("beat-dup-clip-map");
        let dir = BeatApp::create("Dup Map", Some("boombap"), None, temp.path()).unwrap();
        let mut app = BeatApp::open(&dir).unwrap();
        let s0 = app.doc.sections[0].id.clone();
        app.doc.sections.truncate(1);
        app.doc.sections[0].bars = 2;
        app.persist().unwrap();
        let inst = app.add_instrument("Lead".into(), None).unwrap();
        let note = MidiNote { id: "n1".into(), pitch: 60, step: 0.0, len: 1.0, vel: 0.8, extra: BTreeMap::new() };
        app.set_midi_note(Some("active".into()), inst, note, Some(0)).unwrap();

        let (new_id, mapping) = app.duplicate_section(&s0).unwrap();
        assert_ne!(new_id, s0);
        assert_eq!(mapping, vec![("active".to_string(), "clip-1".to_string())]);
        let clips = app.doc.clips.as_ref().unwrap();
        assert_eq!(clips.iter().find(|c| c.id == "active").unwrap().start_bar, 0);
        assert_eq!(clips.iter().find(|c| c.id == "clip-1").unwrap().start_bar, 2);
    }
}
