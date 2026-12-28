//! The project's own commands: a new beat, its JSON files read and written, audio into a slot or a stem.

use std::path::{Path, PathBuf};

use serde_json::{json, Value};

use crate::audio::{SLOT_COUNT, STEM_COUNT};
use crate::beat::app::BeatApp;
use crate::error::Result;
use crate::files::Host;
use crate::ffi::core::{invalid, Core};

impl Core {
    pub(super) fn create_beat(&self, title: String, template: Option<String>, dir: Option<String>) -> Result<Value> {
        let host = Host::current();
        let projects = self.config.projects_dir.as_ref().map(PathBuf::from).unwrap_or_else(|| host.projects_dir());
        let root = BeatApp::create(&title, template.as_deref(), dir.as_deref().map(Path::new), &projects)?;
        Ok(json!({"dir": root.to_string_lossy(), "kind": "beat"}))
    }

    pub(super) fn flush_project(&self) -> Result<Value> {
        let mut inner = self.lock();
        if let Some(s) = inner.session.as_mut() {
            if !s.app.flush_for_export() {
                let message = if s.app.has_conflict_draft() {
                    "marks.json 충돌을 해결한 뒤 다시 저장해 주세요"
                } else {
                    "marks.json을 저장하지 못했어요"
                };
                return Err(crate::error::CoreError::io(
                    s.files.path("marks.json"),
                    std::io::Error::other(message),
                ));
            }
            s.absorb_own_writes();
            return Ok(json!({"ok": true}));
        }
        if inner.beat.is_some() {
            return Ok(json!({"ok": true}));
        }
        Err(crate::error::CoreError::NoProject)
    }

    pub(super) fn read_json(&self, name: String) -> Result<Value> {
        self.with_session(|s| {
            s.path(&name)?;
            Ok(json!({"value": s.files.read_checked::<Value>(&name)?}))
        })
    }

    /// Only the files the app owns: everything else in a project is the engine's to write.
    pub(super) fn write_json(&self, name: String, value: Value) -> Result<Value> {
        if !matches!(name.as_str(), "marks.json" | "app.json" | "session.json" | "beat.json") {
            return Err(invalid(format!("WriteJson cannot write {name:?}")));
        }
        self.with_session(|s| {
            crate::app::file_tx::with_project_write_lock(&s.root, || s.files.write(&name, &value))?;
            Ok(json!({}))
        })
    }

    pub(super) fn load_slot(&self, slot: usize, name: &str, channels: Option<usize>, sample_rate: Option<f64>) -> Result<Value> {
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

    pub(super) fn clear_audio_slot(&self, slot: usize) -> Result<Value> {
        self.with_session(|s| {
            if slot >= SLOT_COUNT {
                return Err(invalid(format!("slot {slot} (there are {SLOT_COUNT})")));
            }
            s.player().set_source(slot, None);
            s.peaks.remove(&slot);
            s.spectrograms.remove(&slot);
            Ok(json!({}))
        })
    }

    pub(super) fn load_stem(&self, index: usize, name: Option<&str>) -> Result<Value> {
        if index >= STEM_COUNT {
            return Err(invalid(format!("stem {index} (there are {STEM_COUNT})")));
        }
        let generation = self.lock().session_gen;
        let pcm = match name {
            Some(name) => Some(self.read_audio(generation, name, None, None)?),
            None => None,
        };
        let (frames, peaks_reply) = match pcm.as_ref() {
            Some(p) => {
                let block_size = (p.frames() / 1600).max(crate::analysis::Peaks::BLOCK_SIZE);
                let peaks = crate::analysis::Peaks::compute(p.samples(), p.channels(), block_size)?;
                let seconds = p.frames() as f64 / p.sample_rate();
                (Some(p.frames()), Some((seconds, peaks.mins, peaks.maxs, peaks.top)))
            }
            None => (None, None),
        };
        self.with_current(generation, |s| {
            if !s.app.stem_matches(index, name) {
                return Err(invalid("stems_changed"));
            }
            s.transport.set_stem(index, pcm);
            Ok(match peaks_reply {
                Some((seconds, min, max, top)) => json!({"index": index, "frames": frames, "seconds": seconds, "min": min, "max": max, "top": top}),
                None => json!({"index": index, "frames": null}),
            })
        })
    }
}
