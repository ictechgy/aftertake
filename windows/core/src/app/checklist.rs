//! 발매 전 점검표 (`ReleaseChecklist.swift`, `ReleaseChecklistSheet.swift`): a read-only summary of the song
//! open. Nothing here is saved or is a decision about rights.
//!
//! One note is the Windows build's own: the Apple AAC encoder exists only on a Mac, so on Windows the
//! 완성본's Apple Music preview is made with FFmpeg's `aac`, an approximation of what Apple Music plays. The
//! codec row says so with the Mac app's own words for that case.

use std::collections::BTreeSet;

use super::SongApp;
use crate::model::stems::LicenseTier;
use crate::model::text::{Arg, Text};
use crate::model::candidates::MarkNow;
use crate::model::{Candidate, CheckupFile, CodecFile, CodecVersion, Mark, MasterFile};

/// One row's state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CheckState {
    Checked,
    Review,
    Pending,
}

impl CheckState {
    pub fn raw(self) -> &'static str {
        match self {
            CheckState::Checked => "checked",
            CheckState::Review => "review",
            CheckState::Pending => "pending",
        }
    }

    /// 확인됨 / 봐야 함 / 아직 안 함
    pub fn label(self) -> Text {
        Text::key(match self {
            CheckState::Checked => "확인됨",
            CheckState::Review => "봐야 함",
            CheckState::Pending => "아직 안 함",
        })
    }
}

/// `ReleaseChecklist`: the six states and the counts the quality row says.
#[derive(Debug, Clone, PartialEq)]
pub struct ReleaseChecklist {
    pub checkup: CheckState,
    pub quality: CheckState,
    pub loudness: CheckState,
    pub codec: CheckState,
    pub license: CheckState,
    pub license_tier: Option<LicenseTier>,
    pub comparison: CheckState,
    pub melody_warnings: usize,
    pub seam_warnings: usize,
    pub unchecked: usize,
}

impl ReleaseChecklist {
    /// `chosen`: each chosen fix (None: its file is gone). `comparison`: how many passages 유사 구간 후보 비교
    /// found (None: not compared in this sheet).
    #[allow(clippy::too_many_arguments)]
    pub fn new(checkup: Option<&CheckupFile>, remaining: usize, chosen: &[Option<&Candidate>], stale: bool, master: Option<&MasterFile>, outdated: bool, codec: Option<&CodecFile>, comparison: Option<usize>) -> ReleaseChecklist {
        let checkup_state = match checkup {
            None => CheckState::Pending,
            Some(_) if remaining > 0 => CheckState::Review,
            Some(_) => CheckState::Checked,
        };
        let melody_warnings = chosen.iter().filter(|c| c.and_then(|c| c.melody.as_ref()).is_some_and(|m| m.kept == Some(false) || m.differs.as_ref().is_some_and(|d| !d.is_empty()))).count();
        let seam_warnings = chosen.iter().map(|c| c.and_then(|c| c.seams.as_ref()).map_or(0, Vec::len)).sum();
        let unchecked = chosen.iter().filter(|c| c.and_then(|c| c.melody.as_ref()).and_then(|m| m.kept).is_none() || c.and_then(|c| c.seams.as_ref()).is_none()).count();
        let quality = if stale || melody_warnings > 0 || seam_warnings > 0 || chosen.iter().any(Option::is_none) {
            CheckState::Review
        } else if unchecked > 0 || chosen.is_empty() {
            CheckState::Pending
        } else {
            CheckState::Checked
        };

        let current = if outdated || stale { None } else { master };
        let loudness = match current.map(|m| &m.loudness) {
            Some(l) if l.after.i.is_some() && l.after.tp.is_some() => {
                let (i, tp) = (l.after.i.unwrap_or(0.0), l.after.tp.unwrap_or(0.0));
                let missed = l.on && (l.stopped_by_peak || !l.target_met.unwrap_or((i - l.target).abs() <= 0.35));
                let clips = current.and_then(|m| m.diagnostics.as_ref()).and_then(|d| d.clip_runs).unwrap_or(0) > 0;
                if missed || clips || tp > l.ceiling || tp >= 0.0 {
                    CheckState::Review
                } else {
                    CheckState::Checked
                }
            }
            _ => CheckState::Pending,
        };
        let codec_state = match (current, codec) {
            (Some(m), Some(c)) if c.master_file == m.file && c.recipe == Some(CodecFile::CURRENT_RECIPE) => {
                if c.versions.iter().any(over) {
                    CheckState::Review
                } else {
                    let measured: BTreeSet<&str> = c.versions.iter().filter(|v| v.tp.is_some()).map(|v| v.preset.as_str()).collect();
                    if ["apple", "youtube", "spotify"].iter().all(|p| measured.contains(p)) {
                        CheckState::Checked
                    } else {
                        CheckState::Pending
                    }
                }
            }
            _ => CheckState::Pending,
        };
        let (license, license_tier) = match current.and_then(|m| m.stem_provenance.as_ref()) {
            Some(p) => {
                let tier = p.license_tier();
                let state = match tier {
                    LicenseTier::AuthorRestricted | LicenseTier::DatasetNotice => CheckState::Review,
                    LicenseTier::Cleared => CheckState::Checked,
                    LicenseTier::Unverified => CheckState::Pending,
                };
                (state, Some(tier))
            }
            // older exports can lack the provenance record even when a fix used a stem
            None => {
                let state = if current.is_none() || chosen.iter().any(|c| c.is_none_or(|c| c.stem.is_some())) {
                    CheckState::Pending
                } else {
                    CheckState::Checked
                };
                (state, None)
            }
        };
        let comparison = match comparison {
            None | Some(0) => CheckState::Pending,
            Some(_) => CheckState::Review,
        };
        ReleaseChecklist { checkup: checkup_state, quality, loudness, codec: codec_state, license, license_tier, comparison, melody_warnings, seam_warnings, unchecked }
    }
}

/// A codec version that went past full scale somewhere.
pub fn over(v: &CodecVersion) -> bool {
    v.overs.samples > 0 || v.overs.count > 0 || v.tp.unwrap_or(f64::NEG_INFINITY) > 0.0 || v.peak_db.unwrap_or(f64::NEG_INFINITY) > 0.0
}

/// The one text of this module that the Mac app has no use for (`windows/i18n/extra.py`): the engine on
/// Windows never has Apple's encoder, so it made the Apple Music preview with FFmpeg's `aac`.
pub const WINDOWS_AAC_NOTE: &str = "Apple Music처럼 AAC 256kbps로 압축했어요. Windows에는 Apple 인코더가 없어 FFmpeg 인코더로 비슷하게 만들었어요. Apple Music에서 들리는 소리와 조금 다를 수 있어요";

/// How a codec preview was encoded (ContentView's codec rows): Apple's own AAC encoder, or FFmpeg's `aac`
/// standing in for it, and why. With no Apple encoder tried at all (always so on Windows) the Windows words.
pub fn codec_encoder_note(v: &CodecVersion) -> Option<Text> {
    if v.preset != "apple" {
        return None;
    }
    let tried = v.tried.as_deref().unwrap_or(&[]);
    Some(Text::key(if v.encoder.as_deref() != Some("aac") {
        "Apple Music처럼 Apple의 AAC 인코더로 256kbps 압축했어요"
    } else if tried.is_empty() {
        WINDOWS_AAC_NOTE
    } else if tried.iter().any(|t| t.why == "failed") {
        // only a run that failed is "could not compress"; one that came back short or off the clock is not
        "Apple Music처럼 AAC 256kbps로 압축했어요. Apple 인코더가 이 곡을 압축하지 못해 FFmpeg 인코더를 썼어요"
    } else {
        "Apple Music처럼 AAC 256kbps로 압축했어요. Apple 인코더로 만든 소리를 쓸 수 없어 FFmpeg 인코더를 썼어요"
    }))
}

/// One row as the sheet shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct ChecklistRow {
    /// checkup, quality, loudness, codec, license, comparison
    pub id: &'static str,
    pub title: Text,
    pub state: CheckState,
    pub detail: Text,
    /// FFmpeg's AAC stood in for Apple's (the codec row)
    pub caution: Option<Text>,
}

impl SongApp {
    /// The chosen fixes in marker order: (marker number, marker id, the fix or None when its file is gone).
    pub fn chosen_fixes(&self) -> Vec<(usize, String, Option<&Candidate>)> {
        self.marks
            .iter()
            .enumerate()
            .filter_map(|(i, m)| {
                let id = m.chosen_candidate_id.as_deref().filter(|id| *id != "original")?;
                Some((i + 1, m.id.clone(), self.candidate(id)))
            })
            .collect()
    }

    /// Stale chosen fixes whose files exist, in marker order: `(number, mark_id, candidate_id, candidate_file)`.
    pub fn stale_chosen_details(&self) -> Vec<(usize, String, String, String)> {
        let stale_ids = self.stale_chosen_marks();
        self.chosen_fixes()
            .into_iter()
            .filter_map(|(number, id, candidate)| {
                let c = candidate?;
                if self.files.as_ref().is_some_and(|f| f.path(&c.file).is_file()) && stale_ids.contains(&id) {
                    Some((number, id, c.id.clone(), c.file.clone()))
                } else {
                    None
                }
            })
            .collect()
    }

    /// Recheck the actual WAVs even when candidates.json has not changed.
    pub fn master_guards(&self) -> (Vec<usize>, Vec<usize>) {
        let mut missing = Vec::new();
        let mut stale = Vec::new();
        let stale_ids = self.stale_chosen_marks();
        for (number, id, candidate) in self.chosen_fixes() {
            if !candidate.is_some_and(|c| self.files.as_ref().is_some_and(|f| f.path(&c.file).is_file())) {
                missing.push(number);
            } else if stale_ids.contains(&id) {
                stale.push(number);
            }
        }
        (missing, stale)
    }

    /// Markers with fixed versions (not put away) but none chosen: they stay original in the 완성본.
    pub fn unchosen_marks(&self) -> Vec<usize> {
        self.marks.iter().enumerate().filter(|(_, m)| m.chosen_candidate_id.is_none() && !self.shown_candidates(Some(&m.id)).is_empty()).map(|(i, _)| i + 1).collect()
    }

    /// Markers whose chosen card fix no longer matches the place or settings the marker has now: the changes seen
    /// this session and what the files say ([`Self::persistent_stale_marks`]), so neither reopening the project
    /// nor choosing the same fix again hides it (Mac `staleChosenMarkIDs`).
    pub fn stale_chosen_marks(&self) -> BTreeSet<String> {
        let mut out = self.stale_chosen_marks.clone();
        out.extend(self.persistent_stale_marks());
        out
    }

    /// Markers whose chosen `cards-<mark>` fix does not match the marker by the fix's `rendered_mark` (or, for
    /// an older fix without one, the marker reaching outside the stretch that was rendered). The engine's
    /// `master.stale_chosen_marks` decides the same way and refuses the 완성본 for them.
    pub fn persistent_stale_marks(&self) -> BTreeSet<String> {
        self.marks.iter().filter(|m| self.chosen_card_fix_is_stale(m)).map(|m| m.id.clone()).collect()
    }

    /// One marker of [`Self::persistent_stale_marks`].
    pub fn chosen_card_fix_is_stale(&self, m: &Mark) -> bool {
        let card = format!("cards-{}", m.id);
        if m.chosen_candidate_id.as_deref() != Some(card.as_str()) {
            return false;
        }
        let Some(c) = self.candidates.iter().find(|c| c.id == card) else { return false };
        let chain = match m.chain.as_ref().filter(|c| !c.is_empty()) {
            Some(own) => own.clone(),
            None => super::marks::default_chain(m),
        };
        let now = MarkNow { start: m.start, end: m.end, fmin: m.fmin, fmax: m.fmax, stem: m.stem.as_deref(), harmonics: m.harmonics.as_deref(), chain: &chain };
        !c.stale_reasons(&now).is_empty()
    }

    /// Made, but the choices, settings or source audio changed since (`AppModel.masterOutOfDate`).
    pub fn master_out_of_date(&self) -> bool {
        let Some(m) = &self.master else { return false };
        let fixes: Vec<(String, String, Option<String>)> = self
            .marks
            .iter()
            .filter_map(|mk| {
                let id = mk.chosen_candidate_id.as_deref().filter(|id| *id != "original")?;
                Some((mk.id.clone(), id.to_string(), self.candidate(id).map(|c| c.file.clone())))
            })
            .collect();
        // every candidate the chosen ones were built on, in the order met going down each chain
        let mut bases: Vec<(String, Option<String>)> = Vec::new();
        let mut seen: BTreeSet<String> = BTreeSet::new();
        for (_, cid, file) in &fixes {
            if file.is_none() {
                continue;
            }
            let mut c = self.candidate(cid);
            while let Some(b) = c.and_then(|c| c.base.clone()).filter(|b| !seen.contains(b)) {
                seen.insert(b.clone());
                let a = self.candidate(&b);
                bases.push((b, a.map(|a| a.file.clone())));
                c = a;
            }
        }
        let had_fixes: Vec<(String, String, Option<String>)> = m.inputs.fixes.iter().map(|f| (f.mark_id.clone(), f.candidate_id.clone(), f.file.clone())).collect();
        let had_bases: Vec<(String, Option<String>)> = m.inputs.bases.iter().flatten().map(|b| (b.id.clone(), b.file.clone())).collect();
        let settings = self.settings.master.clone().unwrap_or_default();
        let audio = self.meta.as_ref().and_then(|m| m.audio_sha256.clone());
        had_fixes != fixes
            || had_bases != bases
            || m.inputs.settings.normalized() != settings.normalized()
            || (m.inputs.audio_sha256.is_some() && audio.is_some() && m.inputs.audio_sha256 != audio)
    }

    /// The checklist of the song open. `comparison`: passages found by 유사 구간 후보 비교 (None: not run).
    pub fn release_checklist(&self, comparison: Option<usize>) -> ReleaseChecklist {
        let chosen: Vec<Option<&Candidate>> = self.chosen_fixes().into_iter().map(|(_, _, c)| c).collect();
        ReleaseChecklist::new(self.checkup.as_ref(), self.shown_findings().len(), &chosen, !self.stale_chosen_marks().is_empty(), self.master.as_ref(), self.master_out_of_date(), self.codec.as_ref(), comparison)
    }

    /// The sheet's six rows with their words.
    pub fn release_checklist_rows(&self, comparison: Option<usize>) -> Vec<ChecklistRow> {
        let s = self.release_checklist(comparison);
        let any_stale = !self.stale_chosen_marks().is_empty();
        let stale = self.master_out_of_date() || any_stale;
        let checkup_detail = match &self.checkup {
            None => Text::key("곡 전체에서 들어 볼 곳을 찾아요."),
            Some(c) => Text::with("찾은 곳 %lld개 · 남은 곳 %lld개", vec![Arg::Int(c.findings.len() as i64), Arg::Int(self.shown_findings().len() as i64)]),
        };
        let chosen = self.chosen_fixes();
        let quality_detail = if chosen.is_empty() {
            Text::key("고른 수정본이 없어요.")
        } else if any_stale {
            Text::key("바뀐 마커의 수정본을 다시 만들어 주세요.")
        } else {
            Text::with(
                "선택 %lld개 · 멜로디 변화 %lld개 · 이음새 주의 %lld곳 · 미점검 %lld개",
                vec![Arg::Int(chosen.len() as i64), Arg::Int(s.melody_warnings as i64), Arg::Int(s.seam_warnings as i64), Arg::Int(s.unchecked as i64)],
            )
        };
        let level_detail = if stale {
            Text::key("지금 고른 수정본과 설정으로 다시 만들어 주세요.")
        } else {
            match self.master.as_ref().map(|m| &m.loudness).filter(|l| l.after.i.is_some() && l.after.tp.is_some()) {
                None => Text::key("완성본을 만들면 음량과 최대치를 확인할 수 있어요."),
                Some(l) => {
                    let levels = Text::plain(format!("{:.1} LUFS · {:.2} dBTP", l.after.i.unwrap_or(0.0), l.after.tp.unwrap_or(0.0)));
                    if l.on {
                        Text::Concat(vec![levels, Text::plain(" · "), Text::with("목표 %.1f LUFS · 한도 %.1f dBTP", vec![Arg::Float(l.target), Arg::Float(l.ceiling)])])
                    } else {
                        levels
                    }
                }
            }
        };
        let mut codec_parts: Vec<Text> = Vec::new();
        for (i, (preset, label)) in [("apple", "Apple AAC 256"), ("youtube", "YouTube Opus 128"), ("spotify", "Spotify Vorbis 96")].into_iter().enumerate() {
            if i > 0 {
                codec_parts.push(Text::plain(" · "));
            }
            let v = if stale { None } else { self.codec.as_ref().and_then(|c| c.versions.iter().find(|v| v.preset == preset)) };
            codec_parts.push(match v {
                None => Text::plain(format!("{label} —")),
                Some(v) if over(v) => Text::Concat(vec![Text::plain(format!("{label} ")), Text::key("초과")]),
                Some(v) => Text::plain(match v.tp {
                    Some(tp) => format!("{label} {tp:.1} dBTP"),
                    None => format!("{label} —"),
                }),
            });
        }
        let caution = if stale { None } else { self.codec.as_ref().and_then(|c| c.versions.iter().find(|v| v.preset == "apple")).filter(|v| v.encoder.as_deref() == Some("aac")).and_then(codec_encoder_note) };
        let license_detail = match s.license {
            CheckState::Review => {
                let name = self.master.as_ref().and_then(|m| m.stem_provenance.as_ref()).and_then(|p| p.model.clone()).map_or_else(|| Text::key("스템"), Text::plain);
                if s.license_tier == Some(LicenseTier::DatasetNotice) {
                    Text::with("%@ 분리 모델은 오픈 가중치지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB 등)이 포함되어 있어요. 상업 발매 전 확인하세요.", vec![Arg::Text(name)])
                } else {
                    Text::with("%@ 분리 모델에 연구용 또는 비상업용 조건이 있어요. 사용 범위를 확인하세요.", vec![Arg::Text(name)])
                }
            }
            // what the checklist checked kept apart from what it does not check (the Mac's ReleaseChecklistSheet)
            CheckState::Checked => Text::key("확인됨: 완성본에 제한된 스템 가중치(연구·비상업 전용)를 쓴 기록이 없어요. 확인 필요: 원곡과 Suno 이용 조건(상업 이용·크레딧 표기 등)은 이 점검표가 확인하지 않으니 별도로 확인하세요."),
            CheckState::Pending => Text::key("완성본의 스템 출처와 모델 이용 조건을 확인하세요."),
        };
        vec![
            ChecklistRow { id: "checkup", title: Text::key("곡 점검"), state: s.checkup, detail: checkup_detail, caution: None },
            ChecklistRow { id: "quality", title: Text::key("선택된 수정본 품질"), state: s.quality, detail: quality_detail, caution: None },
            ChecklistRow { id: "loudness", title: Text::key("완성본 음량 · 트루 피크"), state: s.loudness, detail: level_detail, caution: None },
            ChecklistRow { id: "codec", title: Text::key("스트리밍 코덱 미리듣기"), state: s.codec, detail: Text::Concat(codec_parts), caution },
            ChecklistRow { id: "license", title: Text::key("상업 사용 라이선스 점검"), state: s.license, detail: license_detail, caution: None },
            ChecklistRow { id: "comparison", title: Text::key("유사 구간 후보 비교"), state: s.comparison, detail: Text::key("후보 구간을 귀로 확인하는 도구예요. 표절·권리 판정을 대신하지 않아요."), caution: None },
        ]
    }
}
