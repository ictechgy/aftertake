//! Similar-place suggestions (`suggestions.json`), donor search (`donors.json`), card reference
//! (`near` | `repeat`), harmonics (`partials` | `gaps`), and preview listening (`AppModel.swift`).

use std::collections::BTreeSet;

use super::marks::{blank_mark, cards_for, new_mark_id};
use super::{round_to, Deck, EngineRequest, SongApp};
use crate::model::text::{fmt, section_name, Arg, Text};
use crate::model::{
    iso, CardKind, ChainCard, Donor, DonorSearch, DonorsFile, Mark, SimilarSearch, Suggestion, SuggestionsFile,
};

/// Marks longer than this are not searched for similar sounds unless 고정음 제거 (`tonal`) is active.
pub const SIMILAR_MAX_LENGTH: f64 = 1.0;

/// Maximum suggestions shown per search after filtering out dismissed items and existing marks.
pub const SUGGESTION_LIMIT: usize = 12;

/// Padding (seconds) around existing marks when filtering overlapping suggestions.
pub const SUGGESTION_OVERLAP_PAD: f64 = 0.05;

/// Visible suggestions for a search: not dismissed, not overlapping any current mark (with `pad`),
/// best `SUGGESTION_LIMIT` by score, returned in time order.
pub fn visible_suggestions(list: &[Suggestion], marks: &[Mark], dismissed: &BTreeSet<String>, pad: f64) -> Vec<Suggestion> {
    let mut kept: Vec<Suggestion> = list
        .iter()
        .filter(|s| {
            !dismissed.contains(&s.id) && !marks.iter().any(|m| s.start < m.end + pad && s.end > m.start - pad)
        })
        .cloned()
        .collect();
    kept.sort_by(|a, b| b.score.total_cmp(&a.score));
    kept.truncate(SUGGESTION_LIMIT);
    kept.sort_by(|a, b| a.start.total_cmp(&b.start));
    kept
}

impl SongApp {
    pub(crate) fn reload_suggestions(&mut self) {
        self.searches = self.read::<SuggestionsFile>("suggestions.json").map(|f| f.searches).unwrap_or_default();
    }

    pub(crate) fn reload_donors(&mut self) {
        self.donor_searches = self.read::<DonorsFile>("donors.json").map(|f| f.searches).unwrap_or_default();
    }

    pub fn searches(&self) -> &[SimilarSearch] {
        &self.searches
    }

    pub fn donor_searches(&self) -> &[DonorSearch] {
        &self.donor_searches
    }

    pub fn searching_mark_id(&self) -> Option<&str> {
        self.searching_mark_id.as_deref()
    }

    pub fn searching_donors_mark_id(&self) -> Option<&str> {
        self.searching_donors_mark_id.as_deref()
    }

    pub fn last_accepted_all(&self) -> &[String] {
        &self.last_accepted_all
    }

    pub fn search_for(&self, mark_id: &str) -> Option<&SimilarSearch> {
        self.searches.iter().find(|s| s.mark_id == mark_id)
    }

    /// A marker whose 고정음 제거 card is on searches for that tone across the song.
    pub fn tone_search(&self, m: &Mark) -> bool {
        cards_for(m).iter().any(|c| c.kind == CardKind::Tonal.raw() && c.on)
    }

    /// Remaining suggestions for a mark's search, in time order.
    pub fn suggestions_for(&self, mark_id: &str) -> Vec<Suggestion> {
        if self.mark(mark_id).is_none() {
            return Vec::new();
        }
        let Some(s) = self.search_for(mark_id) else {
            return Vec::new();
        };
        visible_suggestions(&s.suggestions, &self.marks, &self.dismissed_suggestions, SUGGESTION_OVERLAP_PAD)
    }

    /// Every visible suggestion paired with its source mark id (each searched mark counted once).
    pub fn all_suggestions(&self) -> Vec<(String, Suggestion)> {
        let mut seen = BTreeSet::new();
        let mut out = Vec::new();
        for s in &self.searches {
            if seen.insert(s.mark_id.clone()) {
                for sug in self.suggestions_for(&s.mark_id) {
                    out.push((s.mark_id.clone(), sug));
                }
            }
        }
        out
    }

    /// Only the open mark's visible suggestions, for the timeline.
    pub fn shown_suggestions(&self) -> Vec<(String, Suggestion)> {
        let Some(id) = self.selected_mark_id.as_deref() else {
            return Vec::new();
        };
        self.suggestions_for(id).into_iter().map(|sug| (id.to_string(), sug)).collect()
    }

    /// The last donor search for a mark if it still matches its span, band and lyrics offset.
    pub fn donor_search_for(&self, m: &Mark) -> Option<&DonorSearch> {
        let d = self.donor_searches.iter().find(|d| d.mark_id == m.id)?;
        if let Some(span) = &d.mark {
            if span.len() == 2 && ((span[0] - m.start).abs() > 0.04 || (span[1] - m.end).abs() > 0.04) {
                return None;
            }
        }
        let band = m.band();
        match (&d.band, band) {
            (Some(b), Some((lo, hi))) => {
                if b.len() < 2 || (b[0] - lo).abs() > 1.0 || (b[1] - hi).abs() > 1.0 {
                    return None;
                }
            }
            (Some(_), None) | (None, Some(_)) => return None,
            (None, None) => {}
        }
        if let Some(off) = d.lyrics_offset {
            if (off - self.lyrics_offset).abs() > 0.005 {
                return None;
            }
        }
        Some(d)
    }

    /// Active repetition offset for a mark's attenuate card: its explicit pick, else what the last render used.
    pub fn donor_offset_for(&self, m: &Mark) -> Option<f64> {
        let cards = cards_for(m);
        let att = cards.iter().find(|c| c.kind == CardKind::Attenuate.raw())?;
        if let Some(o) = att.offset {
            return Some(o);
        }
        if att.reference.as_deref() != Some("repeat") {
            return None;
        }
        self.card_candidate(&m.id).and_then(|c| c.donor.as_ref()).map(|d| d.offset)
    }

    /// Human-readable repetition label (`후렴 · 1:48` or `같은 가사 · 1:48`).
    pub fn donor_label(&self, d: &Donor) -> Text {
        let sec = d.section.as_deref().map(section_name).unwrap_or_else(|| Text::key("같은 가사"));
        Text::Concat(vec![sec, Text::plain(format!(" · {}", fmt::clock(d.start)))])
    }

    /// Partials/gaps limiting needs a picked note pitch, or vocal contour pitch over at least 30% of the mark.
    pub fn partials_available(&self, m: &Mark) -> bool {
        if m.pitch.is_some() && m.pitch_part.is_some() {
            return true;
        }
        let Some(mel) = &self.melody else {
            return false;
        };
        let Some(track) = mel.track("vocals") else {
            return false;
        };
        let Some(c) = track.contour.as_ref().filter(|v| !v.is_empty()) else {
            return false;
        };
        if !(mel.hop > 0.0) {
            return false;
        }
        let a = ((m.start / mel.hop).round() as isize).max(0) as usize;
        let b_raw = (m.end / mel.hop).round() as isize;
        if b_raw < 0 {
            return false;
        }
        let b = (b_raw as usize).min(c.len() - 1);
        if b < a {
            return false;
        }
        let slice = &c[a..=b];
        let voiced = slice.iter().filter(|v| v.is_some()).count();
        (voiced as f64) >= 0.3 * (slice.len() as f64)
    }

    /// Auditions an arbitrary span around `[start, end]` on the original slot with looping.
    pub fn listen_at(&mut self, start: f64, end: f64, padding: f64, deck: &mut dyn Deck) {
        let pad = if padding.is_finite() && padding >= 0.0 { padding } else { 0.2 };
        let lo = (start - pad).max(0.0);
        let hi = (end + pad).max(lo);
        self.selection = Some((lo, hi));
        self.selection_band = None;
        self.mark_focused = false;
        deck.set_selection(Some((lo, hi)));
        deck.seek(lo);
        self.set_active(0, deck);
        self.apply_band(deck);
        if !self.user_disabled_loop && !deck.looping() {
            deck.set_looping(true);
        }
        self.play_if_stopped(deck);
        self.session_dirty = true;
    }

    /// Whether playback is currently looping the default 0.2 s preview around `[start, end]`.
    pub fn is_hearing(&self, start: f64, end: f64) -> bool {
        if self.active_slot != 0 {
            return false;
        }
        let Some((lo, hi)) = self.selection else {
            return false;
        };
        (lo - (start - 0.2).max(0.0)).abs() < 0.001 && (hi - (end + 0.2)).abs() < 0.001
    }

    /// Starts the engine's `similar` search for one mark (at most one search at a time).
    pub fn find_similar(&mut self, mark_id: &str) -> bool {
        if self.searching_mark_id.is_some() {
            return false;
        }
        let Some(m) = self.mark(mark_id).cloned() else {
            return false;
        };
        if m.end - m.start > SIMILAR_MAX_LENGTH && !self.tone_search(&m) {
            self.say_key("1초보다 긴 마커는 비슷한 곳 찾기를 할 수 없어요");
            return false;
        }
        if !self.marks_written() {
            return false;
        }
        let Some(root) = self.root.clone() else {
            return false;
        };
        self.searching_mark_id = Some(mark_id.to_string());
        self.say_key("비슷한 곳 찾는 중…");
        self.engine_requests.push(EngineRequest::Similar {
            mark_id: mark_id.to_string(),
            args: vec!["similar".into(), root.to_string_lossy().into_owned(), mark_id.to_string()],
        });
        true
    }

    /// Called when the engine finishes `similar`.
    pub fn similar_finished(&mut self, mark_id: &str, ok: bool, cancelled: bool, _output: &str) {
        self.searching_mark_id = None;
        self.reload_suggestions();
        if cancelled {
            self.say_key("비슷한 곳 찾기를 취소했어요");
        } else if ok {
            let n = self.suggestions_for(mark_id).len() as i64;
            if n > 0 {
                self.say(Text::with(
                    "비슷한 곳 %lld개를 찾았어요. 들어 보고 같은 소리면 마커 추가를 누르세요",
                    vec![Arg::Int(n)],
                ));
            } else {
                self.say_key("비슷한 곳이 없어요");
            }
        } else {
            self.say_key("비슷한 곳을 찾지 못했어요");
        }
    }

    /// Starts the engine's `donors` search for one mark (at most one donor search at a time).
    pub fn find_donors(&mut self, mark_id: &str) -> bool {
        if self.searching_donors_mark_id.is_some() || self.mark(mark_id).is_none() {
            return false;
        }
        if !self.marks_written() {
            return false;
        }
        let Some(root) = self.root.clone() else {
            return false;
        };
        self.searching_donors_mark_id = Some(mark_id.to_string());
        self.say_key("다른 반복 찾는 중…");
        self.engine_requests.push(EngineRequest::Donors {
            mark_id: mark_id.to_string(),
            args: vec!["donors".into(), root.to_string_lossy().into_owned(), mark_id.to_string()],
        });
        true
    }

    /// Called when the engine finishes `donors`.
    pub fn donors_finished(&mut self, _mark_id: &str, ok: bool, cancelled: bool, _output: &str) {
        self.searching_donors_mark_id = None;
        self.reload_donors();
        if cancelled {
            self.say_key("다른 반복 찾기를 취소했어요");
        } else if !ok {
            self.say_key("다른 반복을 찾지 못했어요");
        }
    }

    /// Switches 기준만큼 줄이기 between `"near"` and `"repeat"`, clearing any prior picked repetition offset.
    pub fn set_card_reference(&mut self, mark_id: &str, reference: &str) {
        if reference != "near" && reference != "repeat" {
            return;
        }
        let Some(m) = self.mark(mark_id).cloned() else {
            return;
        };
        let mut chain = cards_for(&m);
        let Some(i) = chain.iter().position(|c| c.kind == CardKind::Attenuate.raw()) else {
            return;
        };
        if chain[i].reference.as_deref().unwrap_or("near") == reference {
            return;
        }
        chain[i].reference = Some(reference.to_string());
        chain[i].offset = None;
        let card_on = chain[i].on;
        if m.chosen_candidate_id.as_deref() == Some(&format!("cards-{mark_id}")) {
            self.stale_chosen_marks.insert(mark_id.to_string());
        }
        self.strength_baselines.remove(mark_id);
        self.update_mark(mark_id, |mark| mark.chain = Some(chain));
        if self.selected_mark_id.as_deref() == Some(mark_id) {
            self.session_dirty = true;
        }
        if reference == "repeat" && self.donor_search_for(&m).is_none() {
            self.find_donors(mark_id);
        }
        if card_on {
            self.schedule_render(mark_id);
        }
    }

    /// Picks a specific lyric repetition (`Donor`) as the reference for 기준만큼 줄이기 and triggers a render.
    pub fn use_donor(&mut self, mark_id: &str, donor: &Donor) {
        let Some(m) = self.mark(mark_id).cloned() else {
            return;
        };
        let mut chain = cards_for(&m);
        let Some(i) = chain.iter().position(|c| c.kind == CardKind::Attenuate.raw()) else {
            return;
        };
        chain[i].reference = Some("repeat".to_string());
        chain[i].offset = Some(donor.offset);
        chain[i].on = true;
        if m.chosen_candidate_id.as_deref() == Some(&format!("cards-{mark_id}")) {
            self.stale_chosen_marks.insert(mark_id.to_string());
        }
        self.strength_baselines.remove(mark_id);
        self.update_mark(mark_id, |mark| mark.chain = Some(chain));
        if self.selected_mark_id.as_deref() == Some(mark_id) {
            self.session_dirty = true;
        }
        self.schedule_render(mark_id);
        let label = self.donor_label(donor);
        self.say(Text::with("기준을 바꿨어요: %@", vec![Arg::Text(label)]));
    }

    /// Resolves a donor by id from the mark's current donor search and applies it.
    pub fn use_donor_by_id(&mut self, mark_id: &str, donor_id: &str) -> bool {
        let Some(m) = self.mark(mark_id).cloned() else {
            return false;
        };
        let Some(donor) = self
            .donor_search_for(&m)
            .and_then(|s| s.donors.iter().find(|d| d.id == donor_id).cloned())
        else {
            return false;
        };
        self.use_donor(mark_id, &donor);
        true
    }

    /// Sets 배음 제한 (`"partials"`, `"gaps"`, or `None`) and re-renders active cards.
    pub fn set_harmonics(&mut self, mark_id: &str, mode: Option<&str>) {
        if let Some(v) = mode {
            if v != "partials" && v != "gaps" {
                return;
            }
        }
        let Some(m) = self.mark(mark_id).cloned() else {
            return;
        };
        if m.harmonics.as_deref() == mode {
            return;
        }
        if m.chosen_candidate_id.as_deref() == Some(&format!("cards-{mark_id}")) {
            self.stale_chosen_marks.insert(mark_id.to_string());
        }
        self.strength_baselines.remove(mark_id);
        let owned = mode.map(str::to_string);
        self.update_mark(mark_id, |mark| mark.harmonics = owned);
        if cards_for(&m).iter().any(ChainCard::is_active) {
            self.schedule_render(mark_id);
        }
    }

    fn mark_from_suggestion(&self, s: &Suggestion, src: &Mark, search: Option<&SimilarSearch>, now: &str) -> Mark {
        let mut m = blank_mark(&new_mark_id(), round_to(s.start, 4), round_to(s.end, 4), src.kind);
        m.note = src.note.clone();
        m.amount = src.amount;
        m.keep = src.keep.clone();
        m.anchor = self.anchor_for(s.start);
        m.created = now.to_string();
        m.updated = now.to_string();
        m.fmin = src.fmin;
        m.fmax = src.fmax;

        if m.band().is_none() {
            if let Some(search) = search.filter(|sr| sr.is_tone()) {
                if let Some(hz) = search.tone_hz {
                    let half = (hz * 0.03).clamp(10.0, 20.0);
                    let nyquist = self.meta.as_ref().map_or(48000.0, |meta| meta.sample_rate as f64) / 2.0;
                    let fmin = (hz - half).round().max(20.0);
                    let fmax = nyquist.min((hz + half).round().max(fmin + 10.0));
                    m.fmin = Some(fmin);
                    m.fmax = Some(fmax);
                }
            }
        }

        if src.chain.is_some() || self.card_candidate(&src.id).is_some() {
            let has_band = m.band().is_some();
            let copied: Vec<ChainCard> = cards_for(src)
                .into_iter()
                .map(|mut c| {
                    c.offset = None;
                    if c.kind == CardKind::Attenuate.raw() && c.reference.as_deref() == Some("repeat") && has_band {
                        c.reference = Some("near".to_string());
                    }
                    if c.kind == CardKind::Pitch.raw() {
                        c.cents = Some(0.0);
                        c.shift_ms = Some(0.0);
                    }
                    c
                })
                .collect();
            m.chain = Some(copied);
        }

        if let Some(p) = &src.stem {
            if self.fixable_stems().iter().any(|x| x == p) {
                m.stem = Some(p.clone());
            }
        }

        let vocal_pitch = src.pitch_part.is_none() || src.pitch_part.as_deref() == Some("vocals");
        if vocal_pitch {
            match src.harmonics.as_deref() {
                Some("gaps") => m.harmonics = Some("gaps".to_string()),
                Some("partials") if self.partials_available(&m) => m.harmonics = Some("partials".to_string()),
                _ => {}
            }
        }
        m
    }

    /// Accepts one visible suggestion from `from_mark_id`, turning it into a mark and rendering active cards.
    pub fn accept_suggestion(&mut self, suggestion_id: &str, from_mark_id: &str) -> Option<String> {
        let src = self.mark(from_mark_id).cloned()?;
        let suggestions = self.suggestions_for(from_mark_id);
        let sug = suggestions.into_iter().find(|s| s.id == suggestion_id)?;
        let search = self.search_for(from_mark_id).cloned();
        let m = self.mark_from_suggestion(&sug, &src, search.as_ref(), &iso::now());
        let id = m.id.clone();
        let render = m.chain.as_ref().is_some_and(|ch| ch.iter().any(ChainCard::is_active));
        let desc = self.describe(&m);
        self.marks.push(m);
        self.marks.sort_by(|a, b| a.start.total_cmp(&b.start));
        self.last_accepted_all.clear();
        self.save_marks();
        self.after_marks_changed();
        self.say(Text::with("마커 추가됨: %@", vec![Arg::Text(desc)]));
        if render {
            self.schedule_render(&id);
        }
        Some(id)
    }

    /// Accepts all remaining visible suggestions from `from_mark_id` (deferring renders until opened).
    pub fn accept_all_suggestions(&mut self, from_mark_id: &str) -> Vec<String> {
        let Some(src) = self.mark(from_mark_id).cloned() else {
            return Vec::new();
        };
        let suggestions = self.suggestions_for(from_mark_id);
        if suggestions.is_empty() {
            return Vec::new();
        }
        let search = self.search_for(from_mark_id).cloned();
        let now = iso::now();
        let made: Vec<Mark> = suggestions.iter().map(|s| self.mark_from_suggestion(s, &src, search.as_ref(), &now)).collect();
        let ids: Vec<String> = made.iter().map(|m| m.id.clone()).collect();
        self.marks.extend(made);
        self.marks.sort_by(|a, b| a.start.total_cmp(&b.start));
        self.last_accepted_all = ids.clone();
        self.save_marks();
        self.after_marks_changed();
        self.say(Text::with("마커 %lld개 추가됨", vec![Arg::Int(ids.len() as i64)]));
        ids
    }

    /// Undoes the last `accept_all_suggestions` batch in one step.
    pub fn undo_accept_all(&mut self, deck: &mut dyn Deck) -> bool {
        if self.last_accepted_all.is_empty() {
            return false;
        }
        let ids: BTreeSet<String> = self.last_accepted_all.drain(..).collect();
        self.marks.retain(|m| !ids.contains(&m.id));
        if self.selected_mark_id.as_ref().is_some_and(|s| ids.contains(s)) {
            self.selected_mark_id = None;
            self.mark_focused = false;
            self.push_mark_to_deck(deck);
        }
        self.save_marks();
        self.after_marks_changed();
        self.say_key("모두 마커 추가를 되돌렸어요");
        true
    }

    /// Dismisses a suggestion (`app.json`), stopping playback preview if auditioning its span.
    pub fn try_dismiss_suggestion(&mut self, suggestion_id: &str, deck: &mut dyn Deck) -> crate::error::Result<bool> {
        let span = self
            .searches
            .iter()
            .flat_map(|sr| sr.suggestions.iter())
            .find(|s| s.id == suggestion_id)
            .map(|s| (s.start, s.end));
        let Some((start, end)) = span else {
            return Ok(false);
        };
        let mut changed = false;
        let wrote = self.mutate_settings(|disk| {
            changed = false;
            let list = disk.dismissed_suggestions.get_or_insert_with(Vec::new);
            if !list.iter().any(|x| x == suggestion_id) {
                list.push(suggestion_id.to_string());
                changed = true;
            }
            changed
        })?;
        if !wrote {
            return Ok(false);
        }
        if self.is_hearing(start, end) {
            self.set_selection(None, deck);
        }
        self.say_key("목록에서 제외함");
        Ok(true)
    }

    pub fn dismiss_suggestion(&mut self, suggestion_id: &str, deck: &mut dyn Deck) -> bool {
        self.try_dismiss_suggestion(suggestion_id, deck).unwrap_or(false)
    }
}
