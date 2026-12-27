//! 쉽게 다듬기 (`AppModel+Easy.swift`, `EasyPanel.swift`): places on the waveform, naming what a place sounds
//! like, the three strengths, and 곡 점검's findings in the words of someone who hears them.
//!
//! A sound named here is written into the marker's memo (`note`), as on the Mac, in the person's language:
//! the shell gives the words for [`NOTE_KEYS`] with [`SongApp::set_note_words`] (none given: Korean). A memo
//! written in any of those languages, or in Korean, is still recognised as that sound.

use std::collections::BTreeMap;

use super::marks::{amount_factor, cards_for, default_chain, memo_title, missing_card, MarkState};
use super::undo::Step;
use super::{Deck, SongApp, StrengthBaseline};
use crate::model::text::{self, fmt, Arg, Text};
use crate::model::{CardKind, ChainCard, Finding, Mark, MarkAmount, MarkKind};

/// The least the easy side repeats at a marker (seconds): shorter places are heard with what is around them.
pub const EASY_LOOP: f64 = crate::audio::transport::EASY_LOOP;

/// What a marked place sounds like, in the words of someone who hears it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EasySound {
    Hiss,
    Click,
    Tone,
    Sibilant,
    Metallic,
    Lyrics,
    Melody,
    Unsure,
}

impl EasySound {
    pub const ALL: [EasySound; 8] = [EasySound::Hiss, EasySound::Click, EasySound::Tone, EasySound::Sibilant, EasySound::Metallic, EasySound::Lyrics, EasySound::Melody, EasySound::Unsure];

    pub fn raw(self) -> &'static str {
        match self {
            EasySound::Hiss => "hiss",
            EasySound::Click => "click",
            EasySound::Tone => "tone",
            EasySound::Sibilant => "sibilant",
            EasySound::Metallic => "metallic",
            EasySound::Lyrics => "lyrics",
            EasySound::Melody => "melody",
            EasySound::Unsure => "unsure",
        }
    }

    pub fn from_raw(s: &str) -> Option<EasySound> {
        Self::ALL.into_iter().find(|x| x.raw() == s)
    }

    pub fn label_key(self) -> &'static str {
        match self {
            EasySound::Hiss => "쉬— 하는 잡음",
            EasySound::Click => "톡, 틱 튀는 소리",
            EasySound::Tone => "삐— 하고 울리는 소리",
            EasySound::Sibilant => "ㅅ 소리가 따가워요",
            EasySound::Metallic => "차갑고 쇳소리 같아요",
            EasySound::Lyrics => "가사나 발음이 이상해요",
            EasySound::Melody => "멜로디가 마음에 안 들어요",
            EasySound::Unsure => "잘 모르겠어요",
        }
    }

    pub fn label(self) -> Text {
        Text::key(self.label_key())
    }

    /// The sound in two or three words, for the label over its place on the waveform.
    pub fn short(self) -> Option<Text> {
        Some(Text::key(match self {
            EasySound::Hiss => "쉬— 잡음",
            EasySound::Click => "튀는 소리",
            EasySound::Tone => "울리는 소리",
            EasySound::Sibilant => "ㅅ 소리",
            EasySound::Metallic => "쇳소리",
            EasySound::Lyrics => "가사",
            EasySound::Melody => "멜로디",
            EasySound::Unsure => return None,
        }))
    }

    /// The card that treats it; None for what is not treated here and for 잘 모르겠어요 (the usual cards).
    pub fn card(self) -> Option<CardKind> {
        match self {
            EasySound::Hiss => Some(CardKind::Denoise),
            EasySound::Click => Some(CardKind::Declick),
            EasySound::Tone => Some(CardKind::Tonal),
            EasySound::Sibilant => Some(CardKind::Deess),
            EasySound::Metallic => Some(CardKind::Deshimmer),
            EasySound::Lyrics | EasySound::Melody | EasySound::Unsure => None,
        }
    }

    /// Not a sound to turn down: the line has to be sung again, which only Suno can do.
    pub fn outside(self) -> bool {
        matches!(self, EasySound::Lyrics | EasySound::Melody)
    }

    /// What a fixed version made with this card did, said the way it is heard.
    pub fn made(k: CardKind) -> Text {
        Text::key(match k {
            CardKind::Denoise => "쉬— 하는 잡음을 줄여 봤어요",
            CardKind::Declick => "톡 튀는 소리를 줄여 봤어요",
            CardKind::Tonal => "삐— 하는 소리를 줄여 봤어요",
            CardKind::Deess => "따가운 ㅅ 소리를 줄여 봤어요",
            CardKind::Deshimmer | CardKind::Dyneq | CardKind::Eq => "날카로운 소리를 줄여 봤어요",
            CardKind::Attenuate => "튀는 소리를 줄여 봤어요",
            CardKind::Warmth => "차가운 소리를 덜어 봤어요",
            CardKind::Pitch => "음 높이를 맞춰 봤어요",
        })
    }
}

/// 약하게 / 알맞게 / 세게 as the cards' amount (defaultChain's numbers).
pub fn easy_factor(a: MarkAmount) -> f64 {
    amount_factor(a)
}

/// A finding in the words of someone who hears it: no dB, kHz or 치찰음. None: nothing plainer to say.
pub fn easy_text(f: &Finding) -> Option<(Text, Text)> {
    let (title, detail) = match f.check.as_str() {
        "sibilance" => ("ㅅ 소리가 따가워요", "\"스\", \"시\" 같은 발음이 귀를 찌르는 편이에요."),
        "resonance" => ("삐— 하고 울리는 소리", "같은 높이의 소리가 계속 울려요."),
        "clipping" if f.is_place() => ("소리가 찌그러져요", "너무 크게 녹음돼 깨진 곳이에요."),
        "clipping" => ("곡 전체가 많이 눌려 있어요", "여기서 되살리기는 어려워요."),
        "level" => ("이 부분만 크기가 달라요", "비슷한 다른 부분보다 크거나 작게 들려요."),
        "stereo" => ("낮은 소리가 얇게 들려요", "휴대폰 스피커로 들으면 베이스가 약해질 수 있어요."),
        "top" => ("높은 소리가 막혀 있어요", "파일 자체가 그렇게 저장돼 여기서 되살리기는 어려워요."),
        "ending" => ("끝이 뚝 끊겨요", "의도한 끝이면 그대로 두세요."),
        "pitch" => ("음이 조금 어긋나요", "한 음이 살짝 높거나 낮게 불렸어요."),
        _ => return None,
    };
    Some((Text::key(title), Text::key(detail)))
}

/// A finding's sound in two or three words; None when there is nothing shorter than its title.
pub fn easy_short(f: &Finding) -> Option<Text> {
    Some(Text::key(match f.check.as_str() {
        "sibilance" => "ㅅ 소리",
        "resonance" => "울리는 소리",
        "clipping" => "찌그러진 소리",
        "level" => "크기가 다른 곳",
        "pitch" => "어긋난 음",
        "ending" => "끊기는 끝",
        _ => return None,
    }))
}

/// Findings the easy side offers 고쳐 보기 on: a place the engine proposed cards for. The rest are told.
pub fn easy_fixable(f: &Finding) -> bool {
    f.is_place() && f.chain.as_ref().is_some_and(|c| c.iter().any(ChainCard::is_active))
}

/// The keys whose words go into marker memos (the eight sounds and the findings' easy titles).
pub fn note_keys() -> Vec<&'static str> {
    let mut keys: Vec<&'static str> = EasySound::ALL.iter().map(|s| s.label_key()).collect();
    for check in ["sibilance", "resonance", "clipping", "level", "stereo", "top", "ending", "pitch"] {
        let mut f: Finding = serde_json::from_value(serde_json::json!({"id": "", "check": check, "scope": "place", "kind": "other", "title": "", "detail": "", "start": 0.0, "end": 1.0})).expect("a finding");
        for place in [true, false] {
            if !place {
                f.scope = "song".into();
            }
            if let Some((Text::Key { key, .. }, _)) = easy_text(&f) {
                if !keys.contains(&key) {
                    keys.push(key);
                }
            }
        }
    }
    keys
}

/// A place drawn over the easy side's waveform: a marker, or a place the app found that is not a marker yet.
#[derive(Debug, Clone, PartialEq)]
pub struct EasyPlace {
    /// "m-<mark id>" or "f-<finding id>"
    pub id: String,
    pub mark_id: Option<String>,
    pub finding_id: Option<String>,
    pub start: f64,
    pub end: f64,
    /// The time and two or three words ("0:40 ㅅ 소리"); a marker's own memo is used whole.
    pub label: Text,
    /// What it is, whole (the tooltip, the screen reader).
    pub title: Text,
    /// Finished (chosen, kept as it is, or Suno's to redo): grey.
    pub done: bool,
}

/// The state line of an easy marker page (`EasyMarkPage.stateText`): (text, done, kept).
#[derive(Debug, Clone, PartialEq)]
pub struct EasyState {
    pub text: Text,
    pub done: bool,
    pub kept: bool,
}

impl SongApp {
    // MARK: the side

    pub fn set_song_easy(&mut self, easy: bool, deck: &mut dyn Deck) {
        self.song_easy = easy;
        self.push_mark_to_deck(deck);
        self.after_selection_changed();
    }

    /// The words of [`note_keys`] in the person's language (pattern by key), for the memos written here.
    pub fn set_note_words(&mut self, words: BTreeMap<String, String>) {
        self.note_words = words;
    }

    /// A text as a memo holds it: in the person's language when the shell gave the words, else Korean.
    pub(crate) fn file_words(&self, t: &Text) -> String {
        t.render(&|k| self.note_words.get(k).cloned())
    }

    /// Whether a memo says this text (in the person's language or in Korean).
    fn says(&self, note: &str, t: &Text) -> bool {
        note == self.file_words(t) || note == t.korean()
    }

    /// The sound a memo names, if it names one.
    pub fn easy_sound_of(&self, m: &Mark) -> Option<EasySound> {
        EasySound::ALL.into_iter().find(|s| self.says(&m.note, &s.label()))
    }

    // MARK: marking

    /// A stretch dragged over the easy side's waveform: the marker over it, opened and repeated on the original,
    /// with the question of what the sound is.
    pub fn mark_range(&mut self, start: f64, end: f64, deck: &mut dyn Deck) {
        let d = self.duration();
        if self.files.is_none() || !(d > 0.0) || !start.is_finite() || !end.is_finite() {
            return;
        }
        let (start, end) = (start.min(end).max(0.0), end.max(start).min(d));
        if end - start <= 0.05 {
            if end - start > 0.005 {
                self.selection = Some((start, end));
                self.selection_band = None;
                deck.set_selection(self.selection);
                self.apply_band(deck);
                deck.seek(start);
                self.session_dirty = true;
                self.say_key("50ms 이하 구간은 선택만 했어요. 마커로 만들려면 M을 누르세요");
            }
            return;
        }
        self.selection = Some((start, end));
        self.selection_band = None;
        deck.set_selection(self.selection);
        let before: Vec<String> = self.marks.iter().map(|m| m.id.clone()).collect();
        self.add_mark(deck);
        let Some(m) = self.selected_mark().cloned() else { return };
        // which kind it is comes from the sound picked next; until then it is a noise marker like any other
        if !before.contains(&m.id) && m.kind != MarkKind::Noise {
            self.update_mark(&m.id, |x| x.kind = MarkKind::Noise);
        }
        self.listen(None, Some(&m.id), Some(false), true, deck);
    }

    /// The marker's range a step earlier (`earlier`), or reaching further back (the press came late).
    pub fn easy_nudge(&mut self, mark_id: &str, earlier: bool, deck: &mut dyn Deck) {
        let Some(m) = self.mark(mark_id).cloned() else { return };
        if earlier {
            let d = m.start.min(2.0);
            if d <= 0.01 {
                return;
            }
            self.update_mark(mark_id, |x| {
                x.start -= d;
                x.end -= d;
            });
        } else {
            let d = m.start.min(3.0);
            if d <= 0.01 {
                return;
            }
            self.update_mark(mark_id, |x| x.start -= d);
        }
        self.push_mark_to_deck(deck);
        self.listen(None, Some(mark_id), Some(false), true, deck);
    }

    /// A marker said to be something this app does not change (the line sung again): which one.
    pub fn easy_outside(&self, m: &Mark) -> Option<EasySound> {
        if m.kind == MarkKind::Melody || m.kind == MarkKind::Beat {
            return Some(EasySound::Melody);
        }
        if m.kind == MarkKind::Other && self.says(&m.note, &EasySound::Lyrics.label()) {
            return Some(EasySound::Lyrics);
        }
        None
    }

    /// Computed 4-state easy card strength model.
    pub fn strength_state(&self, m: &Mark) -> EasyStrengthState {
        if let Some(out) = self.easy_outside(m) {
            return EasyStrengthState::Outside(out);
        }
        if m.chain.is_none() {
            return EasyStrengthState::None;
        }
        if self.resolved_strength_baseline(m).is_some() {
            EasyStrengthState::Preset(m.amount)
        } else {
            EasyStrengthState::Custom
        }
    }

    pub fn resolved_strength_baseline(&self, m: &Mark) -> Option<StrengthBaseline> {
        let chain = m.chain.as_ref()?;
        if let Some(b) = self.strength_baselines.get(&m.id) {
            if b.harmonics == m.harmonics
                && b.stem == m.stem
                && chains_match(&scaled_chain(&b.chain, b.base_amount, m.amount), chain)
            {
                return Some(b.clone());
            }
        }
        if m.harmonics.is_none() && m.stem.is_none() && m.kind == MarkKind::Noise {
            for s in [EasySound::Hiss, EasySound::Click, EasySound::Tone, EasySound::Sibilant, EasySound::Metallic, EasySound::Unsure] {
                let base = easy_preset_baseline(m, s);
                if is_single_non_pitch_chain(&base) && chains_match(&scaled_chain(&base, MarkAmount::Normal, m.amount), chain) {
                    return Some(StrengthBaseline {
                        base_amount: MarkAmount::Normal,
                        chain: base,
                        harmonics: None,
                        stem: None,
                    });
                }
            }
        }
        if m.harmonics.is_none() {
            if let Some(findings) = self.checkup.as_ref().map(|c| &c.findings) {
                let fixable = self.fixable_stems();
                for f in findings.iter().filter(|f| f.is_place()) {
                    let (Some(fs), Some(fe)) = (f.start, f.end) else { continue };
                    if (fs - m.start).abs() >= 0.01 || (fe - m.end).abs() >= 0.01 {
                        continue;
                    }
                    let expected_stem = if f.from_mix != Some(true) && f.pitch.is_some() {
                        f.pitch_part.as_ref().filter(|p| fixable.contains(p)).cloned()
                    } else {
                        None
                    };
                    if m.stem != expected_stem {
                        continue;
                    }
                    let proposed = f.chain.as_deref().unwrap_or(&[]);
                    let f_chain: Vec<ChainCard> = CardKind::ALL
                        .iter()
                        .map(|k| proposed.iter().find(|c| c.kind == k.raw()).cloned().unwrap_or_else(|| missing_card(*k)))
                        .collect();
                    if is_single_non_pitch_chain(&f_chain) && chains_match(&scaled_chain(&f_chain, MarkAmount::Normal, m.amount), chain) {
                        return Some(StrengthBaseline {
                            base_amount: MarkAmount::Normal,
                            chain: f_chain,
                            harmonics: m.harmonics.clone(),
                            stem: m.stem.clone(),
                        });
                    }
                }
            }
        }
        None
    }

    #[allow(clippy::too_many_arguments, clippy::type_complexity)]
    pub(crate) fn apply_easy_snapshot(
        &mut self,
        mark_id: &str,
        kind: MarkKind,
        amount: MarkAmount,
        chain: Option<Vec<ChainCard>>,
        note: String,
        baseline: Option<StrengthBaseline>,
        render: bool,
        action_name: &'static str,
        expected: Option<(MarkKind, MarkAmount, Option<Vec<ChainCard>>, String, u64)>,
    ) {
        let (cur, epoch_before) = if let Some((exp_kind, exp_amount, exp_chain, exp_note, exp_epoch)) = expected {
            self.reconcile_marks_from_disk();
            if super::marks::id_counts(&self.marks).get(mark_id) != Some(&1)
                || self.mark_external_epoch(mark_id) != exp_epoch
            {
                return;
            }
            let Some(m) = self.mark(mark_id).cloned() else { return };
            if m.kind != exp_kind || m.amount != exp_amount || m.chain != exp_chain || m.note != exp_note {
                return;
            }
            (m, exp_epoch)
        } else {
            if super::marks::id_counts(&self.marks).get(mark_id) != Some(&1) {
                return;
            }
            let Some(m) = self.mark(mark_id).cloned() else { return };
            (m, self.mark_external_epoch(mark_id))
        };
        let prev_baseline = self.strength_baselines.get(mark_id).cloned();
        if cur.kind == kind && cur.amount == amount && cur.chain == chain && cur.note == note && prev_baseline == baseline {
            return;
        }
        let next_chain = chain.clone();
        let next_note = note.clone();
        self.update_mark(mark_id, |m| {
            m.kind = kind;
            m.amount = amount;
            m.chain = next_chain.clone();
            m.note = next_note.clone();
        });
        let accepted = self.mark_external_epoch(mark_id) == epoch_before
            && super::marks::id_counts(&self.marks).get(mark_id) == Some(&1)
            && self.mark(mark_id).is_some_and(|updated| {
                updated.kind == kind
                    && updated.amount == amount
                    && updated.chain == next_chain
                    && updated.note == next_note
            });
        if !accepted {
            return;
        }
        if cur.chosen_candidate_id.as_deref() == Some(&format!("cards-{mark_id}")) {
            self.stale_chosen_marks.insert(mark_id.to_string());
        }
        if let Some(b) = baseline {
            self.strength_baselines.insert(mark_id.to_string(), b);
        } else {
            self.strength_baselines.remove(mark_id);
        }
        if self.selected_mark_id.as_deref() == Some(mark_id) {
            self.session_dirty = true;
        }
        if render {
            self.schedule_render(mark_id);
        }
        let prev_render = cur.chain.as_ref().is_some_and(|c| c.iter().any(ChainCard::is_active))
            || (self.card_candidate(mark_id).is_some() && cur.chain != chain);
        self.register_field_undo(
            action_name,
            Step::EasyMark {
                id: mark_id.to_string(),
                kind: cur.kind,
                amount: cur.amount,
                chain: cur.chain,
                note: cur.note,
                baseline: prev_baseline,
                render: prev_render,
                expected_kind: kind,
                expected_amount: amount,
                expected_chain: next_chain,
                expected_note: next_note,
                expected_epoch: epoch_before,
            },
        );
    }

    /// The sound was named: turn on its card at normal baseline and make the fixed version; or, for what
    /// is Suno's to redo, only say so on the marker. Recorded as a single undo step.
    pub fn easy_fix(&mut self, mark_id: &str, sound: EasySound) {
        let Some(m) = self.mark(mark_id).cloned() else { return };
        let rename = m.note.is_empty() || EasySound::ALL.iter().any(|s| self.says(&m.note, &s.label()));
        let label = self.file_words(&sound.label());
        let next_note = if rename {
            if sound == EasySound::Unsure { String::new() } else { label }
        } else {
            m.note.clone()
        };
        if sound.outside() {
            let kind = if sound == EasySound::Melody { MarkKind::Melody } else { MarkKind::Other };
            self.apply_easy_snapshot(mark_id, kind, m.amount, None, next_note, None, false, "소리 바꾸기", None);
            return;
        }
        let base = easy_preset_baseline(&m, sound);
        let baseline = StrengthBaseline {
            base_amount: MarkAmount::Normal,
            chain: base.clone(),
            harmonics: m.harmonics.clone(),
            stem: m.stem.clone(),
        };
        self.apply_easy_snapshot(mark_id, MarkKind::Noise, MarkAmount::Normal, Some(base), next_note, Some(baseline), true, "소리 바꾸기", None);
    }

    /// 약하게 / 알맞게 / 세게: recomputed directly from the marker's baseline chain (zero drift).
    pub fn set_easy_level(&mut self, mark_id: &str, level: MarkAmount) {
        let Some(m) = self.mark(mark_id).filter(|m| m.amount != level).cloned() else { return };
        let baseline = self.resolved_strength_baseline(&m).or_else(|| {
            (m.chain.is_none() && m.kind == MarkKind::Noise && self.easy_outside(&m).is_none()).then(|| {
                // Backward-compatible direct strength call before EasyFix sets a card chain.
                super::StrengthBaseline {
                    base_amount: MarkAmount::Normal,
                    chain: easy_preset_baseline(&m, EasySound::Unsure),
                    harmonics: m.harmonics.clone(),
                    stem: m.stem.clone(),
                }
            })
        });
        let Some(baseline) = baseline else { return };
        let chain = scaled_chain(&baseline.chain, baseline.base_amount, level);
        self.apply_easy_snapshot(mark_id, m.kind, level, Some(chain), m.note, Some(baseline), true, "강도 바꾸기", None);
    }

    /// The card a marker's own fixed version was made with (the first one on), for saying what it did.
    pub fn easy_card(&self, m: &Mark) -> Option<CardKind> {
        cards_for(m).iter().find(|c| c.is_active()).and_then(|c| CardKind::from_raw(&c.kind))
    }

    /// 고쳐 보기 on a found place: the marker with the fix the engine proposed, named in the easy side's words,
    /// repeating so it can be heard against the original.
    pub fn easy_accept(&mut self, finding_id: &str, deck: &mut dyn Deck) -> Option<String> {
        let f = self.checkup.as_ref()?.findings.iter().find(|f| f.id == finding_id)?.clone();
        let note = easy_text(&f).map(|(title, _)| self.file_words(&title));
        let id = self.accept_finding(finding_id, note.as_deref(), deck)?;
        self.easy_open(&id, deck);
        Some(id)
    }

    /// Opening a marker from its list to hear and loop it (mode-independent).
    pub fn easy_open(&mut self, id: &str, deck: &mut dyn Deck) {
        self.select_mark_internal(Some(id), true, true, true, deck);
        if self.selected_mark_id.as_deref() != Some(id) {
            return;
        }
        if !self.user_disabled_loop && !deck.looping() {
            deck.set_looping(true);
        }
        self.play_if_stopped(deck);
    }

    /// Project-load checkup entry point (once per project load, regardless of mode).
    pub fn easy_opened(&mut self) {
        if self.files.is_some()
            && self.checkup.is_none()
            && !self.checking_up
            && self.auto_checkup_tried_root.as_ref() != self.root.as_ref()
        {
            self.auto_checkup_tried_root = self.root.clone();
            self.run_checkup();
        }
    }

    /// Its own fixed version is on the way: being rendered, or its cards are on and nothing came of them yet.
    pub fn easy_making(&self, m: &Mark) -> bool {
        if self.rendering_mark_id.as_deref() == Some(m.id.as_str()) {
            return true;
        }
        self.card_candidate(&m.id).is_none() && m.chain.as_ref().is_some_and(|c| c.iter().any(ChainCard::is_active))
    }

    /// The marker page's state line.
    pub fn easy_state(&self, m: &Mark) -> EasyState {
        let (key, done, kept) = match self.state_of(m) {
            MarkState::Chosen => ("선택됨", true, false),
            MarkState::KeptOriginal => ("원본 유지", true, true),
            MarkState::Fixes(_) | MarkState::ChosenMissing => ("고를 것", false, false),
            MarkState::Requested => ("요청 대기", false, false),
            MarkState::Fresh if self.easy_outside(m).is_some() => ("Suno에서 고칠 것", true, true),
            MarkState::Fresh if self.easy_making(m) => ("만드는 중…", false, false),
            MarkState::Fresh => ("소리 고르기", false, false),
        };
        EasyState { text: Text::key(key), done, kept }
    }

    /// The places over the easy side's waveform, in song order: every marker, and each found place still listed.
    pub fn easy_places(&self) -> Vec<EasyPlace> {
        let mut out = Vec::new();
        let found: Vec<&Finding> = self.checkup.as_ref().map(|c| c.findings.iter().filter(|f| f.is_place()).collect()).unwrap_or_default();
        for m in &self.marks {
            let at = fmt::clock(m.start);
            let name = self.mark_name(m);
            let (word, done): (Option<Text>, bool) = match self.state_of(m) {
                MarkState::Chosen => (Some(Text::key("고친 곳")), true),
                MarkState::KeptOriginal => (Some(Text::key("원본 유지")), true),
                _ => {
                    let done = self.easy_outside(m).is_some();
                    let word = if let Some(sound) = self.easy_sound_of(m) {
                        sound.short()
                    } else if let Some(f) = found.iter().find(|f| easy_text(f).is_some_and(|(t, _)| self.says(&m.note, &t))) {
                        easy_short(f)
                    } else {
                        memo_title(m).map(Text::plain)
                    };
                    (word, done)
                }
            };
            out.push(EasyPlace {
                id: format!("m-{}", m.id),
                mark_id: Some(m.id.clone()),
                finding_id: None,
                start: m.start,
                end: m.end.max(m.start),
                label: place_label(&at, word),
                title: Text::with("%@쯤 %@", vec![Arg::Text(Text::plain(at.clone())), Arg::Text(name)]),
                done,
            });
        }
        for f in self.shown_findings().into_iter().filter(|f| f.is_place()) {
            let (Some(s), Some(e)) = (f.start, f.end) else { continue };
            let at = fmt::clock(s);
            let title = easy_text(f).map(|(t, _)| t).unwrap_or_else(|| text::finding_title(f));
            out.push(EasyPlace {
                id: format!("f-{}", f.id),
                mark_id: None,
                finding_id: Some(f.id.clone()),
                start: s,
                end: e.max(s),
                label: place_label(&at, easy_short(f)),
                title: Text::with("%@쯤 %@", vec![Arg::Text(Text::plain(at.clone())), Arg::Text(title)]),
                done: false,
            });
        }
        out.sort_by(|a, b| a.start.total_cmp(&b.start));
        out
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EasyStrengthState {
    None,
    Preset(MarkAmount),
    Custom,
    Outside(EasySound),
}

impl EasyStrengthState {
    pub fn raw(self) -> &'static str {
        match self {
            EasyStrengthState::None => "none",
            EasyStrengthState::Preset(_) => "preset",
            EasyStrengthState::Custom => "custom",
            EasyStrengthState::Outside(_) => "outside",
        }
    }
}

pub fn scaled_chain(base: &[ChainCard], from: MarkAmount, to: MarkAmount) -> Vec<ChainCard> {
    if to == from {
        return base.to_vec();
    }
    let ratio = easy_factor(to) / easy_factor(from);
    base.iter()
        .cloned()
        .map(|mut c| {
            if c.on && c.kind != CardKind::Pitch.raw() {
                c.amount = ((c.amount * ratio).clamp(0.05, 1.0) * 100.0).round() / 100.0;
            }
            c
        })
        .collect()
}

pub fn easy_preset_baseline(m: &Mark, sound: EasySound) -> Vec<ChainCard> {
    let mut probe = m.clone();
    probe.kind = MarkKind::Noise;
    probe.chain = None;
    probe.amount = MarkAmount::Normal;
    let mut chain = default_chain(&probe);
    if let Some(k) = sound.card() {
        for c in &mut chain {
            c.on = c.kind == k.raw();
        }
    }
    chain
}

pub fn is_single_non_pitch_chain(chain: &[ChainCard]) -> bool {
    let mut active = chain.iter().filter(|c| c.is_active());
    let Some(only) = active.next() else { return false };
    active.next().is_none()
        && only.kind != CardKind::Pitch.raw()
        && only.reference.is_none()
        && only.offset.is_none()
}

fn chains_match(a: &[ChainCard], b: &[ChainCard]) -> bool {
    a.len() == b.len()
        && a.iter().zip(b.iter()).all(|(x, y)| {
            x.kind == y.kind
                && x.on == y.on
                && (x.amount - y.amount).abs() < 1e-6
                && x.reference == y.reference
                && x.offset == y.offset
                && x.cents == y.cents
                && x.shift_ms == y.shift_ms
                && x.formant == y.formant
        })
}

fn place_label(at: &str, word: Option<Text>) -> Text {
    match word {
        Some(w) => Text::Concat(vec![Text::plain(format!("{at} ")), w]),
        None => Text::plain(at),
    }
}
