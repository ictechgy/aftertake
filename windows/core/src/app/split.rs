//! 로컬 스템 분리 (engine `stems-local`) and 이전 스템 되돌리기 (engine `stems-restore`), one stem job at a time:
//! the Mac's `AppModel.separateLocalStems` and `restorePreviousStems`. The engine picks the runtime: on Windows
//! ONNX Runtime, where "vocals" is Kim MelBand RoFormer (MIT) and "4stems" Kim's vocals plus SCNet-large's drums
//! and bass (MUSDB18-HQ: the research-weights notice); "6stems" is refused there (MLX on a Mac only).

use serde_json::{json, Value};

use super::state::text_json;
use super::{Deck, EngineRequest, SongApp};
use crate::model::text::{self, Arg, Text};

/// The engine's local split modes (`stems_local.MODES`).
pub const STEM_MODES: [&str; 3] = ["vocals", "4stems", "6stems"];
/// The engine's split qualities (`stems_local.QUALITIES`): fast, or precise (about twice as long).
pub const STEM_QUALITIES: [&str; 2] = ["fast", "precise"];
/// Optional 4-stem model overrides accepted by `stems-local --mode 4stems --model <id>`.
pub const FOUR_STEM_MODELS: [&str; 5] = ["auto", "subroformer", "scnet", "hybrid", "htdemucs"];

/// The stem job that runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StemJob {
    Split,
    Restore,
    Import,
}

impl StemJob {
    pub fn raw(self) -> &'static str {
        match self {
            StemJob::Split => "split",
            StemJob::Restore => "restore",
            StemJob::Import => "import",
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
    /// unknown 4stems model override, or model specified outside 4stems
    Model,
    /// 4 or 6 stems without the research-weights notice agreed to
    Consent,
    /// no file or folder paths given for external import
    EmptyPaths,
    /// unknown or invalid custom runner id
    Runner,
    /// invalid sample_locked override for custom runner
    SampleLock,
    /// a split, restore or import is running
    Busy,
    /// no project is currently open
    NoProject,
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

    /// 로컬 스템 분리: asks for the engine's `stems-local`. Requires `accept_research_weights` (the person
    /// agreed to the dataset/research-weights notice); the engine records that consent.
    pub fn separate_local_stems(&mut self, mode: &str, quality: &str, accept_research_weights: bool) -> Result<(), StemRefusal> {
        self.separate_local_stems_with_model(mode, quality, None, accept_research_weights)
    }

    /// `separate_local_stems` with an optional 4-stem `--model` (`subroformer`, `scnet`, `hybrid`, `htdemucs`).
    pub fn separate_local_stems_with_model(
        &mut self,
        mode: &str,
        quality: &str,
        model: Option<&str>,
        accept_research_weights: bool,
    ) -> Result<(), StemRefusal> {
        if !STEM_MODES.contains(&mode) {
            return Err(StemRefusal::Mode);
        }
        if !STEM_QUALITIES.contains(&quality) {
            return Err(StemRefusal::Quality);
        }
        let chosen_model = model.map(str::trim).filter(|m| !m.is_empty());
        if let Some(m) = chosen_model {
            if !FOUR_STEM_MODELS.contains(&m) || (m != "auto" && mode != "4stems") {
                return Err(StemRefusal::Model);
            }
        }
        if self.stem_job.is_some() {
            return Err(StemRefusal::Busy);
        }
        if !accept_research_weights {
            self.say_key("로컬 스템 분리 안내에 동의해야 분리할 수 있어요");
            return Err(StemRefusal::Consent);
        }
        let Some(root) = self.root.clone() else { return Err(StemRefusal::NoProject) };
        let mut args = vec!["stems-local".to_string(), root.to_string_lossy().into_owned(), "--mode".into(), mode.into(), "--quality".into(), quality.into()];
        if let Some(m) = chosen_model.filter(|m| *m != "auto") {
            args.push("--model".into());
            args.push(m.into());
        }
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
            // the Mac's revealStemsAfterSplit: how many stems the lanes on the left now hold
            let count = self.stems.as_ref().map_or(0, |s| s.present().len());
            if count > 0 {
                self.say(Text::with("스템 %lld개가 왼쪽 줄에 생겼어요", vec![Arg::Int(count as i64)]));
            } else {
                self.status = None;
            }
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
        let Some(root) = self.root.clone() else { return Err(StemRefusal::NoProject) };
        if !self.has_stems_backup() {
            return Err(StemRefusal::NoBackup);
        }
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

    /// 외부 스템 가져오기: runs `import --json --attach-to <project> --stems-only` with optional
    /// lossless sample-locked verification and provenance flags (`provider`, `tool`, `terms_url`, `commercial_cleared`).
    pub fn import_external_stems(
        &mut self,
        paths: &[String],
        provider: Option<&str>,
        tool: Option<&str>,
        terms_url: Option<&str>,
        commercial_cleared: bool,
        sample_locked: bool,
    ) -> Result<(), StemRefusal> {
        if self.stem_job.is_some() {
            return Err(StemRefusal::Busy);
        }
        let cleaned_paths: Vec<String> = paths
            .iter()
            .map(|p| p.trim())
            .filter(|p| !p.is_empty())
            .map(str::to_string)
            .collect();
        if cleaned_paths.is_empty() {
            return Err(StemRefusal::EmptyPaths);
        }
        let Some(root) = self.root.clone() else { return Err(StemRefusal::NoProject) };
        let tool = tool.map(str::trim).filter(|s| !s.is_empty());
        let terms_url = terms_url.map(str::trim).filter(|s| !s.is_empty());
        let explicit_provider = provider.map(str::trim).filter(|s| !s.is_empty());
        let has_external_meta = sample_locked || commercial_cleared || tool.is_some() || terms_url.is_some();
        let chosen_provider = explicit_provider.or(has_external_meta.then_some("external"));

        let mut args = vec![
            "import".to_string(),
            "--json".into(),
            "--attach-to".into(),
            root.to_string_lossy().into_owned(),
            "--stems-only".into(),
        ];
        if let Some(p) = chosen_provider {
            args.push("--provider".into());
            args.push(p.into());
        }
        if let Some(t) = tool {
            args.push("--tool".into());
            args.push(t.into());
        }
        if let Some(u) = terms_url {
            args.push("--terms-url".into());
            args.push(u.into());
        }
        if commercial_cleared {
            args.push("--commercial-cleared".into());
        }
        if sample_locked {
            args.push("--sample-locked".into());
        }
        args.push("--".into());
        args.extend(cleaned_paths);

        self.stem_job = Some(StemJob::Import);
        self.say_key("외부 스템 가져오는 중…");
        self.engine_requests.push(EngineRequest::StemsImport { args });
        Ok(())
    }

    /// 커스텀 외부 스템 러너 실행: runs `stems-custom <project> --runner <id> [--sample-locked ...]`
    /// without `--json` so progress lines stream cleanly to the desktop UI.
    pub fn run_custom_stem_runner(&mut self, runner_id: &str, sample_locked: Option<&str>) -> Result<(), StemRefusal> {
        if self.stem_job.is_some() {
            return Err(StemRefusal::Busy);
        }
        let rid = runner_id.trim().to_ascii_lowercase();
        if !crate::files::runners::is_valid_runner_id(&rid) {
            return Err(StemRefusal::Runner);
        }
        let clean_sample_locked = match sample_locked.map(str::trim).filter(|s| !s.is_empty()) {
            Some(raw) => {
                let lower = raw.to_ascii_lowercase();
                if !crate::files::runners::SAMPLE_LOCKED_MODES.contains(&lower.as_str()) {
                    return Err(StemRefusal::SampleLock);
                }
                Some(lower)
            }
            None => None,
        };
        let Some(root) = self.root.clone() else { return Err(StemRefusal::NoProject) };

        let mut args = vec![
            "stems-custom".to_string(),
            root.to_string_lossy().into_owned(),
            "--runner".into(),
            rid,
        ];
        if let Some(sl) = clean_sample_locked {
            args.push("--sample-locked".into());
            args.push(sl);
        }

        self.stem_job = Some(StemJob::Import);
        self.say_key("외부 스템 가져오는 중…");
        self.engine_requests.push(EngineRequest::StemsImport { args });
        Ok(())
    }

    pub fn stems_import_finished(&mut self, ok: bool, cancelled: bool, output: &str, deck: &mut dyn Deck) {
        self.stem_job = None;
        self.reload("stems.json", deck);
        self.reload("melody.json", deck);
        if cancelled {
            self.say_key("외부 스템 가져오기를 취소했어요");
        } else if ok {
            self.say_key("외부 스템을 가져왔어요");
        } else {
            let last = last_line(output);
            self.say(if last.is_empty() {
                Text::key("외부 스템을 가져오지 못했어요")
            } else {
                Text::Concat(vec![Text::key("외부 스템을 가져오지 못했어요: "), Text::plain(last)])
            });
        }
    }

    /// The state's "stems": where the stems came from and what can be done with them.
    pub(crate) fn stems_state(&self) -> Value {
        let source = self.stems.as_ref().and_then(|s| s.source.as_ref());
        let backup = self.stems.as_ref().and_then(|s| s.backup.as_ref());
        let retake_split = self.retake_split();
        let parts: Vec<Value> = self
            .stems
            .as_ref()
            .map(|s| {
                s.present()
                    .into_iter()
                    .take(crate::audio::STEM_COUNT)
                    .enumerate()
                    .map(|(index, p)| {
                        json!({
                            "index": index,
                            "part": p.part,
                            "name": p.name,
                            "label": text_json(&text::part_name(&p.part, &p.name)),
                            "file": p.file,
                            "fix": p.fix == Some(true),
                            "pitch_ok": p.pitch_ok == Some(true),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        json!({
            "has_stems": self.stems.is_some(),
            "generation": self.stems.as_ref().and_then(|s| s.generation.clone()),
            "part_count": self.stems.as_ref().map(|s| s.present().len()),
            "parts": parts,
            "at": self.stems.as_ref().and_then(|s| s.at.clone()),
            "running": self.stem_job.map(StemJob::raw),
            "provider": source.and_then(|s| s.provider.clone()),
            "tool": source.and_then(|s| s.tool.clone()),
            "runner_id": source.and_then(|s| s.runner_id.clone()),
            "terms_url": source.and_then(|s| s.terms_url.clone()),
            "mode": source.and_then(|s| s.mode.clone()),
            "model": source.and_then(|s| s.model.clone()),
            "weights_license": source.and_then(|s| s.weights_license.clone()),
            "license_tier": source.map(|s| s.license_tier().as_str()),
            "is_local_split": source.is_some_and(|s| s.is_local_split()),
            "is_external_split": source.is_some_and(|s| s.is_external_split()),
            "is_research_weights": source.is_some_and(|s| s.is_research_weights()),
            "sample_locked": source.and_then(|s| s.sample_locked),
            "quality": source.and_then(|s| s.quality.clone()),
            "retake_eligible": retake_split.is_some(),
            "retake_license_tier": retake_split.as_ref().map(|s| s.license_tier.as_str()),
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
