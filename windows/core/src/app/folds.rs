//! The timeline's groups that fold (`AppModel.swift`, `// MARK: folding the timeline's groups`, 2026-12-13),
//! the spectrogram's two preferences, 음표, and the fixed versions' lane names (`TimelineView.swift`).

use super::{PickedNote, SongApp};
use crate::audio::STEM_COUNT;
use crate::layout::{Rect, TimelineLayout};
use crate::model::text::{self, Text};
use crate::model::{Candidate, MelodyTrack};

/// A marker with this many fixed versions opens with them folded.
pub const TAKE_FOLD_AT: usize = 4;

/// The name a fixed version's lane shows, and its strength under it (the 2nd row on of one recipe shows only
/// its strength: the method's name is not said again).
#[derive(Debug, Clone, PartialEq)]
pub struct TakeLabel {
    pub name: Text,
    pub sub: Option<Text>,
}

/// `TimelineContainer.takeLabel`: `title` is each lane's whole title ("방법 · 세기").
pub fn take_label(i: usize, takes: &[Candidate], title: &dyn Fn(&Candidate) -> Text) -> TakeLabel {
    let split = |t: &Text| -> Option<(Text, Text)> {
        match t {
            Text::Concat(parts) if parts.len() == 3 && parts[1] == Text::plain(" · ") => Some((parts[0].clone(), parts[2].clone())),
            Text::Plain(s) => s.split_once(" · ").map(|(a, b)| (Text::plain(a), Text::plain(b))),
            _ => None,
        }
    };
    let full = title(&takes[i]);
    let Some((name, strength)) = split(&full) else { return TakeLabel { name: full, sub: None } };
    if i > 0 {
        if let Some(g) = &takes[i].group {
            if takes[i - 1].group.as_ref() == Some(g) && split(&title(&takes[i - 1])).is_some_and(|(n, _)| n == name) {
                return TakeLabel { name: strength, sub: None };
            }
        }
    }
    TakeLabel { name, sub: Some(strength) }
}

impl SongApp {
    // MARK: 수정본 줄

    pub fn takes_folded(&self) -> bool {
        self.takes_folded
    }

    pub fn take_fold_choice(&self, mark_id: &str) -> Option<bool> {
        self.take_fold_choice.get(mark_id).copied()
    }

    /// A marker with one fixed version has nothing to fold; the easy side has no lanes for them.
    pub fn can_fold_takes(&self) -> bool {
        if self.song_easy {
            return false;
        }
        let Some(id) = self.selected_mark().map(|m| m.id.clone()) else { return false };
        self.shown_candidates(Some(&id)).len() >= 2
    }

    pub fn toggle_takes_fold(&mut self) {
        self.set_takes_folded(!self.takes_folded);
    }

    /// The menu's switch and the fold row say which state they want.
    pub fn set_takes_folded(&mut self, folded: bool) {
        if !self.can_fold_takes() {
            return;
        }
        let Some(id) = self.selected_mark_id.clone() else { return };
        self.take_fold_choice.insert(id, folded);
        self.takes_folded = folded;
    }

    /// Another marker opened, or this one's fixed versions were read for the first time: what the person chose
    /// for it, else folded from four. A fixed version arriving while the marker is open never folds the lanes.
    pub(crate) fn sync_take_fold(&mut self) {
        let id = self.selected_mark().map(|m| m.id.clone());
        let count = id.as_deref().map_or(0, |i| self.shown_candidates(Some(i)).len());
        let mut want = self.takes_folded;
        if id != self.take_fold_mark || (self.take_fold_count == 0 && count > 0) {
            want = id.as_ref().and_then(|i| self.take_fold_choice.get(i).copied()).unwrap_or(count >= TAKE_FOLD_AT);
        }
        if count < 2 {
            want = false;
        }
        self.takes_folded = want;
        self.take_fold_mark = id;
        self.take_fold_count = count;
    }

    /// Another project, or none: the folds chosen by hand and the part last shown belonged to the song left.
    pub(crate) fn reset_folds(&mut self) {
        self.take_fold_choice.clear();
        self.take_fold_mark = None;
        self.take_fold_count = 0;
        self.takes_folded = false;
        self.last_note_part = None;
        self.sync_spectrum_preference();
    }

    /// The open marker's fixed versions in lane order (by number); none on the easy side.
    pub fn all_takes(&self) -> Vec<Candidate> {
        if self.song_easy {
            return Vec::new();
        }
        let Some(m) = self.selected_mark() else { return Vec::new() };
        let mut out: Vec<Candidate> = self.shown_candidates(Some(&m.id)).into_iter().cloned().collect();
        out.sort_by_key(|c| self.number_of(c).unwrap_or(i64::MAX));
        out
    }

    /// The ones that have a lane: each of them, or, folded, only the one the original is compared with.
    pub fn take_lanes(&self) -> Vec<Candidate> {
        let all = self.all_takes();
        if !self.takes_folded || all.len() < 2 {
            return all;
        }
        let compared = self.compare_fix().and_then(|c| all.iter().find(|x| x.id == c.id).cloned());
        vec![compared.unwrap_or_else(|| all[0].clone())]
    }

    /// Each lane's name and strength.
    pub fn take_labels(&self) -> Vec<TakeLabel> {
        let lanes = self.take_lanes();
        let title = |c: &Candidate| self.title_of(c);
        (0..lanes.len()).map(|i| take_label(i, &lanes, &title)).collect()
    }

    // MARK: the spectrogram

    pub fn show_spectrum(&self) -> bool {
        self.show_spectrum
    }

    /// The switch: sets the preference of the place it is used in (a marker with fixed versions, or the rest).
    pub fn set_show_spectrum(&mut self, on: bool) {
        self.show_spectrum = on;
        if self.spectrum_at_marker {
            self.spectrum_pref_marker = on;
        } else {
            self.spectrum_pref_rest = on;
        }
    }

    /// The preferences saved between runs (the shell keeps them): (rest, at a marker).
    pub fn set_spectrum_preferences(&mut self, rest: bool, marker: bool) {
        self.spectrum_pref_rest = rest;
        self.spectrum_pref_marker = marker;
        self.show_spectrum = if self.spectrum_at_marker { marker } else { rest };
    }

    pub fn spectrum_preferences(&self) -> (bool, bool) {
        (self.spectrum_pref_rest, self.spectrum_pref_marker)
    }

    /// Opening a marker with fixed versions, or leaving it: the spectrogram follows that place's preference.
    pub(crate) fn sync_spectrum_preference(&mut self) {
        let at_marker = self.selected_mark().is_some_and(|m| !self.shown_candidates(Some(&m.id)).is_empty());
        if at_marker == self.spectrum_at_marker {
            return;
        }
        self.spectrum_at_marker = at_marker;
        self.show_spectrum = if at_marker { self.spectrum_pref_marker } else { self.spectrum_pref_rest };
    }

    // MARK: 스템 and 음표

    pub fn show_stems(&self) -> bool {
        self.show_stems
    }

    pub fn set_show_stems(&mut self, on: bool) {
        self.show_stems = on;
    }

    pub fn has_stems(&self) -> bool {
        self.stems.as_ref().is_some_and(|s| !s.present().is_empty())
    }

    /// 음표: the lane is there while melody.json has notes; with no part shown it is folded to its header row.
    pub fn has_notes(&self) -> bool {
        self.melody.as_ref().is_some_and(|m| !m.tracks.is_empty())
    }

    pub fn note_part(&self) -> Option<&str> {
        self.note_part.as_deref()
    }

    pub fn last_note_part(&self) -> Option<&str> {
        self.last_note_part.as_deref()
    }

    pub fn picked_note(&self) -> Option<&PickedNote> {
        self.picked_note.as_ref()
    }

    /// The picked note, while the selection is still its span.
    pub fn active_picked_note(&self) -> Option<PickedNote> {
        self.picked_note.clone().filter(|n| Some(n.span) == self.selection)
    }

    pub fn note_track(&self) -> Option<&MelodyTrack> {
        self.melody.as_ref()?.track(self.note_part.as_deref()?)
    }

    pub fn notes_shown(&self) -> bool {
        self.note_track().is_some()
    }

    /// The part the 음표 lane shows: a part shown is remembered; none (folded) lets the picked note go.
    pub fn set_note_part(&mut self, part: Option<&str>) {
        if self.note_part.as_deref() == part {
            return;
        }
        self.note_part = part.map(str::to_string);
        match part {
            Some(p) => self.last_note_part = Some(p.to_string()),
            None => self.picked_note = None,
        }
    }

    pub fn toggle_notes_lane(&mut self) {
        let shown = self.notes_shown();
        self.set_notes_shown(!shown);
    }

    /// Unfolding shows the part shown last, else the vocal, else the first part.
    pub fn set_notes_shown(&mut self, shown: bool) {
        if shown == self.notes_shown() {
            return;
        }
        if !shown {
            self.set_note_part(None);
            return;
        }
        let Some(m) = &self.melody else { return };
        let pick = [self.last_note_part.clone(), Some("vocals".to_string())].into_iter().flatten().find(|p| m.track(p).is_some()).or_else(|| m.tracks.first().map(|t| t.part.clone()));
        self.set_note_part(pick.as_deref());
    }

    /// 음표: show this part's notes, or hide the lane when it is already shown.
    pub fn toggle_notes(&mut self, part: &str) {
        let next = if self.note_part.as_deref() == Some(part) { None } else { Some(part.to_string()) };
        self.set_note_part(next.as_deref());
    }

    /// Shows a part's notes (or hides the lane). A picked note of another part is let go.
    pub fn select_note_track(&mut self, part: Option<&str>) {
        if let Some(p) = part {
            if self.melody.as_ref().is_none_or(|m| m.track(p).is_none()) {
                return;
            }
        }
        if self.note_part.as_deref() == part {
            return;
        }
        self.set_note_part(part);
        if self.picked_note.as_ref().is_some_and(|pk| Some(pk.part.as_str()) != part) {
            self.picked_note = None;
        }
    }

    /// A note in the 음표 lane: select its time (a little after the note too) and move there; `mark` makes it a
    /// mark at once.
    pub fn pick_note(&mut self, part: &str, pitch: i64, s: f64, e: f64, mark: bool, deck: &mut dyn super::Deck) {
        let start = super::round_to((s - 0.01).max(0.0), 4);
        let mut end = e + 0.04;
        let d = self.duration();
        if d > 0.0 {
            end = end.min(d);
        }
        let span = (start, start.max(super::round_to(end, 4)));
        self.selected_mark_id = None;
        self.mark_focused = false;
        self.push_mark_to_deck(deck);
        self.selection = Some(span);
        self.selection_band = None;
        self.picked_note = Some(PickedNote { part: part.to_string(), pitch, span });
        deck.set_selection(Some(span));
        deck.seek(span.0);
        self.apply_band(deck);
        self.after_selection_changed();
        if mark {
            self.add_mark(deck);
        }
    }

    /// melody.json again: first notes, or the shown part lost its notes, show the vocal (or the first part). A
    /// lane the person hid stays hidden; a picked note the new notes no longer have is let go.
    pub(crate) fn melody_changed(&mut self, had: bool) {
        let mut lost = false;
        if let Some(p) = self.note_part.clone() {
            if self.melody.as_ref().is_none_or(|m| m.track(&p).is_none()) {
                self.set_note_part(None);
                lost = true;
            }
        }
        if self.note_part.is_none() && (!had || lost) {
            let first = self.melody.as_ref().and_then(|m| m.track("vocals").or(m.tracks.first())).map(|t| t.part.clone());
            if let Some(p) = first {
                self.set_note_part(Some(&p));
            }
        }
        if let Some(pk) = self.picked_note.clone() {
            let kept = self.melody.as_ref().and_then(|m| m.track(&pk.part)).is_some_and(|t| t.notes.iter().any(|n| n.pitch == pk.pitch && pk.span.0 <= n.s + 0.01 && n.s + 0.01 <= pk.span.1));
            if !kept {
                self.picked_note = None;
            }
        }
    }

    // MARK: the pinned lanes

    /// The song has section names: without them 구간 takes no room (the easy side draws its own stage).
    pub fn has_sections(&self) -> bool {
        self.song_easy || self.line_spans.iter().any(|l| l.section.is_some())
    }

    pub fn has_lyrics(&self) -> bool {
        self.song_easy || !self.words.is_empty()
    }

    /// The timeline's lanes as the Mac timeline lays them out (`TimelineContentView.layout`) for a view of
    /// `bounds` scrolled to `scroll_y`, with `gutter` the header column's width.
    pub fn timeline_layout(&self, bounds: Rect, gutter: f64, scroll_y: f64) -> TimelineLayout {
        let takes = self.take_lanes().len();
        let spectrum = self.show_spectrum;
        let easy = self.song_easy;
        let stems = if easy { 0 } else { self.stems.as_ref().map_or(0, |s| s.present().len()).min(STEM_COUNT) };
        let note_rows = if easy {
            0
        } else {
            self.note_track().map_or(0, |t| {
                let (lo, hi) = t.range();
                (hi - lo + 1).max(0) as usize
            })
        };
        let mut l = TimelineLayout::new(bounds, spectrum);
        l.stem_count = if self.show_stems { stems } else { 0 };
        l.gutter = gutter;
        l.note_rows = note_rows;
        l.scroll_y = scroll_y;
        l.take_count = takes;
        l.paired_spectrum = spectrum && takes > 0 && self.compare_fix().is_some();
        l.easy = easy;
        l.notes_folded = !easy && note_rows == 0 && self.has_notes();
        l.stems_folded = stems > 0 && !self.show_stems;
        l.has_sections = self.has_sections();
        l.has_lyrics = self.has_lyrics();
        l
    }

    /// A group's name as its header says it.
    pub fn takes_group_title(&self) -> Text {
        let n = self.selected_mark().map_or(0, |m| self.number_of_mark(m)) as i64;
        Text::with("마커 %lld의 수정본 %lld개", vec![text::Arg::Int(n), text::Arg::Int(self.all_takes().len() as i64)])
    }
}
