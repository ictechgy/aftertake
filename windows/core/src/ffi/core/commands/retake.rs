//! Vocal Retake (직접 다시 부르기): a session on one marker, its takes recorded or imported, heard, and
//! committed as a fix through the engine. The commit's job is kept by `jobs` (it outlives this session).

use std::path::Path;

use serde_json::{json, Value};

use crate::error::{CoreError, Result};
use crate::ffi::core::{invalid, Core};
use crate::model::{ProjectMeta, StemsFile};

impl Core {
    pub(super) fn start_retake_session(&self, mark: String) -> Result<Value> {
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

    pub(super) fn retake_get_state(&self) -> Result<Value> {
        self.with_session(|s| Ok(s.retake.as_ref().map_or_else(|| json!({"active": false}), |r| r.state_json())))
    }

    pub(super) fn retake_record_start(&self, latency_ms: Option<f64>) -> Result<Value> {
        let kind = self.kind.clone();
        self.with_session(|s| {
            let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
            r.record_start(kind, latency_ms.unwrap_or(0.0))?;
            Ok(r.state_json())
        })
    }

    pub(super) fn retake_record_stop(&self) -> Result<Value> {
        self.with_session(|s| {
            let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
            r.record_stop()?;
            Ok(r.state_json())
        })
    }

    pub(super) fn retake_import_take(&self, path: String) -> Result<Value> {
        self.with_session(|s| {
            let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
            r.import_take_wav(Path::new(&path))?;
            Ok(r.state_json())
        })
    }

    pub(super) fn retake_update(&self, active_take_id: Option<String>, gain_db: Option<f64>, latency_comp_ms: Option<f64>, tail_fade_ms: Option<f64>, room_blend: Option<f64>) -> Result<Value> {
        self.with_session(|s| {
            let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
            r.update(active_take_id.as_deref(), gain_db, latency_comp_ms, tail_fade_ms, room_blend);
            Ok(r.state_json())
        })
    }

    pub(super) fn retake_delete_take(&self, id: String) -> Result<Value> {
        self.with_session(|s| {
            let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
            if !r.delete_take(&id) {
                return Err(invalid(format!("unknown take {id:?}")));
            }
            Ok(r.state_json())
        })
    }

    pub(super) fn retake_preview(&self, solo: Option<bool>) -> Result<Value> {
        let kind = self.kind.clone();
        self.with_session(|s| {
            let r = s.retake.as_mut().ok_or_else(|| invalid("no active retake session"))?;
            r.preview(kind, solo.unwrap_or(false))?;
            Ok(r.state_json())
        })
    }

    pub(super) fn retake_commit(&self) -> Result<Value> {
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
        let id = self.spawn_retake(root, mark_id, wav_path, args)?;
        Ok(json!({"started": true, "job": id}))
    }

    pub(super) fn retake_close(&self) -> Result<Value> {
        self.with_session(|s| {
            s.retake = None;
            Ok(json!({"active": false}))
        })
    }
}
