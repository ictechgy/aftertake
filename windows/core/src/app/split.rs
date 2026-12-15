//! 로컬 스템 분리 (engine `stems-local`) and 이전 스템 되돌리기 (engine `stems-restore`), one stem job at a time:
//! the Mac's `AppModel.separateLocalStems` and `restorePreviousStems`. The engine picks the runtime: on Windows
//! ONNX Runtime, where "vocals" is Kim MelBand RoFormer (MIT) and "4stems" Kim's vocals plus SCNet-large's drums
//! and bass (MUSDB18-HQ: the research-weights notice); "6stems" is refused there (MLX on a Mac only).

use serde_json::{json, Value};

use super::{Deck, EngineRequest, SongApp};
use crate::model::text::Text;

/// The engine's local split modes (`stems_local.MODES`).
pub const STEM_MODES: [&str; 3] = ["vocals", "4stems", "6stems"];
/// The engine's split qualities (`stems_local.QUALITIES`): fast, or precise (about twice as long).
pub const STEM_QUALITIES: [&str; 2] = ["fast", "precise"];

/// The stem job that runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StemJob {
    Split,
    Restore,
}

impl StemJob {
    pub fn raw(self) -> &'static str {
        match self {
            StemJob::Split => "split",
            StemJob::Restore => "restore",
        }
    }
}

/// Why a stem job was not started.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StemRefusal {
    /// not vocals, 4stems or 6stems
    Mode,
    /// not fast or precise
    Quality,
    /// 4 or 6 stems without the research-weights notice agreed to
    Consent,
    /// a split or a restore is running
    Busy,
    /// no set kept in stems/.backup
    NoBackup,
}

fn last_line(output: &str) -> &str {
    output.lines().rev().map(str::trim).find(|l| !l.is_empty()).unwrap_or("")
}

impl SongApp {
    /// The stem job running, if one is.
    pub fn stem_job(&self) -> Option<StemJob> {
        self.stem_job
    }

    /// Whether 이전 스템 되돌리기 has a set to bring back.
    pub fn has_stems_backup(&self) -> bool {
        self.stems.as_ref().is_some_and(|s| s.backup.is_some())
    }

    /// 로컬 스템 분리: asks for the engine's `stems-local`. 4 and 6 stems run only with
    /// `accept_research_weights` (the person agreed to the research-weights notice); the engine records that
    /// consent. Its progress comes as the job's engine_progress lines.
    pub fn separate_local_stems(&mut self, mode: &str, quality: &str, accept_research_weights: bool) -> Result<(), StemRefusal> {
        if !STEM_MODES.contains(&mode) {
            return Err(StemRefusal::Mode);
        }
        if !STEM_QUALITIES.contains(&quality) {
            return Err(StemRefusal::Quality);
        }
        if self.stem_job.is_some() {
            return Err(StemRefusal::Busy);
        }
        if !accept_research_weights {
            self.say_key("로컬 스템 분리 안내에 동의해야 분리할 수 있어요");
            return Err(StemRefusal::Consent);
        }
        let Some(root) = self.root.clone() else { return Err(StemRefusal::Busy) };
        let mut args = vec!["stems-local".to_string(), root.to_string_lossy().into_owned(), "--mode".into(), mode.into(), "--quality".into(), quality.into()];
        if accept_research_weights {
            args.push("--accept-research-weights".into());
        }
        self.stem_job = Some(StemJob::Split);
        self.say_key("로컬에서 스템 나누는 중… (처음엔 모델을 내려받아요)");
        self.engine_requests.push(EngineRequest::Stems { args });
        Ok(())
    }

    /// The split ended (`cancelled` when the person stopped it): the stems and the notes are read again
    /// (a failed or cancelled split published nothing, so they are as they were).
    pub fn stems_finished(&mut self, ok: bool, cancelled: bool, output: &str, deck: &mut dyn Deck) {
        self.stem_job = None;
        self.reload("stems.json", deck);
        self.reload("melody.json", deck);
        if cancelled {
            self.say_key("스템 분리를 취소했어요");
        } else if ok {
            self.say_key("로컬 스템을 나눴어요");
        } else {
            let last = last_line(output);
            self.say(if last.is_empty() {
                Text::key("로컬 스템을 나누지 못했어요")
            } else {
                Text::Concat(vec![Text::key("스템을 나누지 못했어요: "), Text::plain(last)])
            });
        }
    }

    /// 이전 스템 되돌리기: asks for the engine's `stems-restore`, which brings back the set a local split kept.
    pub fn restore_stems_backup(&mut self) -> Result<(), StemRefusal> {
        if self.stem_job.is_some() {
            return Err(StemRefusal::Busy);
        }
        if !self.has_stems_backup() {
            return Err(StemRefusal::NoBackup);
        }
        let Some(root) = self.root.clone() else { return Err(StemRefusal::NoBackup) };
        self.stem_job = Some(StemJob::Restore);
        self.say_key("이전 스템 되돌리는 중…");
        self.engine_requests.push(EngineRequest::StemsRestore { args: vec!["stems-restore".into(), root.to_string_lossy().into_owned(), "--json".into()] });
        Ok(())
    }

    pub fn stems_restore_finished(&mut self, ok: bool, output: &str, deck: &mut dyn Deck) {
        self.stem_job = None;
        self.reload("stems.json", deck);
        self.reload("melody.json", deck);
        if ok {
            self.say_key("이전 스템을 되돌렸어요");
        } else {
            let last = last_line(output);
            self.say(if last.is_empty() {
                Text::key("이전 스템을 되돌리지 못했어요")
            } else {
                Text::Concat(vec![Text::key("이전 스템을 되돌리지 못했어요"), Text::plain(format!(": {last}"))])
            });
        }
    }

    /// The state's "stems": where the stems came from and what can be done with them.
    pub(crate) fn stems_state(&self) -> Value {
        let source = self.stems.as_ref().and_then(|s| s.source.as_ref());
        let backup = self.stems.as_ref().and_then(|s| s.backup.as_ref());
        json!({
            "has_stems": self.stems.is_some(),
            "generation": self.stems.as_ref().and_then(|s| s.generation.clone()),
            "running": self.stem_job.map(StemJob::raw),
            "provider": source.and_then(|s| s.provider.clone()),
            "mode": source.and_then(|s| s.mode.clone()),
            "model": source.and_then(|s| s.model.clone()),
            "weights_license": source.and_then(|s| s.weights_license.clone()),
            "license_tier": source.map(|s| s.license_tier().as_str()),
            "is_local_split": source.is_some_and(|s| s.is_local_split()),
            "is_research_weights": source.is_some_and(|s| s.is_research_weights()),
            "sample_locked": source.and_then(|s| s.sample_locked),
            "quality": source.and_then(|s| s.quality.clone()),
            "can_restore_backup": backup.is_some() && self.stem_job.is_none(),
            "backup": backup.map(|b| json!({
                "provider": b.provider,
                "mode": b.mode,
                "part_count": b.part_count,
                "at": b.at,
                "weights_license": b.weights_license,
                "license_tier": b.license_tier().as_str(),
                "is_research_weights": b.license_tier().requires_review(),
            })),
        })
    }
}
