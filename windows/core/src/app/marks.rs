//! The marker list (`AppModel.swift`: `// MARK: marks`, `asking Claude`, `처리 카드`, `곡 전체 점검`):
//! adding, moving, deleting and bringing back a marker, choosing among its fixes, its effect cards and band,
//! 곡 점검's places, and the undo steps all of these make.

use std::collections::{BTreeMap, BTreeSet};

use super::undo::{DeletedMark, Mode, Step};
use super::{round_to, Deck, EngineRequest, SongApp};
use crate::model::text::{self, fmt, Arg, Text};
use crate::model::{iso, Candidate, CardKind, ChainCard, Finding, Mark, MarkAmount, MarkKind, MelodyTrack};

/// What a marker is waiting for (the list on the right).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MarkState {
    Fresh,
    Requested,
    /// fixes to choose from (three strengths of one recipe count once; put away ones not)
    Fixes(usize),
    Chosen,
    KeptOriginal,
    /// the chosen fix was removed (by an AI, or by hand): it needs a choice again
    ChosenMissing,
}

impl MarkState {
    pub fn raw(self) -> &'static str {
        match self {
            MarkState::Fresh => "fresh",
            MarkState::Requested => "requested",
            MarkState::Fixes(_) => "fixes",
            MarkState::Chosen => "chosen",
            MarkState::KeptOriginal => "kept_original",
            MarkState::ChosenMissing => "chosen_missing",
        }
    }

    /// The list heading's group: 고를 것 (to choose), 요청 대기 (waiting), 끝남 (done), or none.
    pub fn group(self) -> Option<&'static str> {
        match self {
            MarkState::Fixes(_) | MarkState::ChosenMissing => Some("to_choose"),
            MarkState::Requested => Some("waiting"),
            MarkState::Chosen | MarkState::KeptOriginal => Some("done"),
            MarkState::Fresh => None,
        }
    }
}

/// The list heading's counts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct MarkCounts {
    pub to_choose: usize,
    pub waiting: usize,
    pub done: usize,
}

/// The listen list: fixed versions in order, one recipe at several strengths folded into one row.
#[derive(Debug, Clone, PartialEq)]
pub enum ListenItem {
    Single(Box<Candidate>),
    /// soft, normal, hard order; one per strength
    Strengths(Vec<Candidate>),
}

impl ListenItem {
    pub fn id(&self) -> String {
        match self {
            ListenItem::Single(c) => c.id.clone(),
            ListenItem::Strengths(cs) => format!("g:{}", cs.iter().map(|c| c.id.as_str()).collect::<Vec<_>>().join(",")),
        }
    }

    pub fn members(&self) -> Vec<&Candidate> {
        match self {
            ListenItem::Single(c) => vec![c.as_ref()],
            ListenItem::Strengths(cs) => cs.iter().collect(),
        }
    }
}

/// Groups by (mark, group). Within a group the newest candidate of each strength wins; an older one of the
/// same strength stays as its own row, and a group left with one strength is a plain row.
pub fn listen_items(cs: &[Candidate]) -> Vec<ListenItem> {
    let key = |c: &Candidate| -> Option<String> {
        let g = c.group.as_ref()?;
        let s = c.strength_level()?;
        Some(format!("{}|{}|{}", c.mark_id.as_deref().unwrap_or(""), g, s.raw()))
    };
    let mut newest: std::collections::BTreeMap<String, &Candidate> = std::collections::BTreeMap::new();
    for c in cs {
        if let Some(k) = key(c) {
            newest.insert(k, c);
        }
    }
    let group_key = |c: &Candidate| format!("{}|{}", c.mark_id.as_deref().unwrap_or(""), c.group.as_deref().unwrap_or(""));
    let mut groups: std::collections::BTreeMap<String, Vec<&Candidate>> = std::collections::BTreeMap::new();
    for c in cs {
        if key(c).is_some_and(|k| newest.get(&k).is_some_and(|n| n.id == c.id)) {
            groups.entry(group_key(c)).or_default().push(c);
        }
    }
    let order = |c: &Candidate| MarkAmount::ALL.iter().position(|a| Some(*a) == c.strength_level()).unwrap_or(0);
    let mut out = Vec::new();
    let mut placed: BTreeSet<String> = BTreeSet::new();
    for c in cs {
        let gk = group_key(c);
        match groups.get(&gk) {
            Some(members) if c.group.is_some() && c.strength_level().is_some() && members.iter().any(|m| m.id == c.id) && members.len() > 1 => {
                if placed.insert(gk) {
                    let mut sorted: Vec<Candidate> = members.iter().map(|m| (*m).clone()).collect();
                    sorted.sort_by_key(order);
                    out.push(ListenItem::Strengths(sorted));
                }
            }
            _ => out.push(ListenItem::Single(Box::new(c.clone()))),
        }
    }
    out
}

/// M's rule for one spot marked twice: start and end each within 10 ms, the same band and the same note.
pub fn is_same_spot(a: &Mark, b: &Mark) -> bool {
    (a.start - b.start).abs() < 0.01 && (a.end - b.end).abs() < 0.01 && a.fmin == b.fmin && a.fmax == b.fmax && a.pitch == b.pitch && a.pitch_part == b.pitch_part
}

/// The user's own words for a marker: the first line of its memo, if there is one.
pub fn memo_title(m: &Mark) -> Option<String> {
    let first = m.note.split(['\n', '\r', '\u{2028}', '\u{2029}', '\u{85}', '\u{0B}', '\u{0C}']).find(|l| !l.is_empty()).unwrap_or("");
    let first = first.trim_matches([' ', '\t']);
    (!first.is_empty()).then(|| first.to_string())
}

/// A row of 비교 듣기: whether it holds the marker's choice and whether the sound it shows is the choice.
/// `shown` is the member shown, None for the original row.
pub fn row_choice(members: &[&str], shown: Option<&str>, chosen: Option<&str>) -> (bool, bool) {
    let Some(shown) = shown else {
        let kept = chosen == Some("original");
        return (kept, kept);
    };
    (chosen.is_some_and(|c| members.contains(&c)), Some(shown) == chosen)
}

/// "m" and six hex digits, as the Mac app names a new marker.
pub fn new_mark_id() -> String {
    format!("m{}", &crate::files::atomic::token()[..6])
}

/// 약하게 / 보통 / 세게 as the cards' amount (`defaultChain`, `easyFactor`).
pub fn amount_factor(a: MarkAmount) -> f64 {
    match a {
        MarkAmount::Soft => 0.3,
        MarkAmount::Normal => 0.5,
        MarkAmount::Hard => 0.8,
    }
}

/// The broad cards start gentler (the engine's START).
fn start_factor(k: CardKind) -> f64 {
    match k {
        CardKind::Declick | CardKind::Attenuate | CardKind::Deess => 1.0,
        CardKind::Tonal | CardKind::Warmth => 0.5,
        CardKind::Denoise | CardKind::Deshimmer | CardKind::Eq | CardKind::Dyneq => 0.6,
        CardKind::Pitch => 0.75,
    }
}

/// The cards a mark starts with (the engine's default_chain): its kind, length and band decide which are on,
/// its 고칠 세기 how strong.
pub fn default_chain(m: &Mark) -> Vec<ChainCard> {
    let amt = amount_factor(m.amount);
    let mut on: Vec<CardKind> = Vec::new();
    if m.kind == MarkKind::Noise {
        if m.is_point() || m.end - m.start < 0.3 {
            on = vec![CardKind::Declick];
        } else if m.band().is_some() {
            on = vec![CardKind::Deshimmer, CardKind::Eq];
        } else {
            on = vec![CardKind::Denoise];
        }
    }
    CardKind::ALL
        .iter()
        .map(|k| {
            let mut c = ChainCard::new(k.raw(), on.contains(k), (amt * start_factor(*k) * 100.0).round() / 100.0);
            if *k == CardKind::Pitch {
                c.cents = Some(0.0);
                c.shift_ms = Some(0.0);
            }
            c
        })
        .collect()
}

/// A card a stored chain does not have (an older file, or a card added since): off, at its usual strength.
pub fn missing_card(k: CardKind) -> ChainCard {
    if k == CardKind::Pitch {
        let mut c = ChainCard::new(k.raw(), false, 0.75);
        c.cents = Some(0.0);
        c.shift_ms = Some(0.0);
        c
    } else {
        ChainCard::new(k.raw(), false, 0.5)
    }
}

/// Every card, in the engine's order (음정/박자 last).
pub fn cards_for(m: &Mark) -> Vec<ChainCard> {
    let mine = m.chain.clone().unwrap_or_else(|| default_chain(m));
    CardKind::ALL.iter().map(|k| mine.iter().find(|c| c.kind == k.raw()).cloned().unwrap_or_else(|| missing_card(*k))).collect()
}

/// Canonical content hash covering every field of a mark for optimistic delete confirmation.
pub fn mark_revision(m: &Mark) -> String {
    let bytes = serde_json::to_vec(m).unwrap_or_default();
    crate::link::crypto::hex(&crate::link::crypto::sha256(&bytes))
}

pub(crate) fn same_mark_content(a: &Mark, b: &Mark) -> bool {
    if a.id != b.id {
        return false;
    }
    let mut lhs = a.clone();
    let mut rhs = b.clone();
    lhs.updated.clear();
    rhs.updated.clear();
    lhs == rhs
}

pub(crate) fn same_render_input(a: &Mark, b: &Mark) -> bool {
    a.id == b.id
        && a.created == b.created
        && a.kind == b.kind
        && a.amount == b.amount
        && a.keep == b.keep
        && (a.start - b.start).abs() <= 1e-9
        && (a.end - b.end).abs() <= 1e-9
        && a.fmin == b.fmin
        && a.fmax == b.fmax
        && a.chain == b.chain
        && a.harmonics == b.harmonics
        && a.stem == b.stem
        && a.pitch == b.pitch
        && a.pitch_part == b.pitch_part
}

pub(crate) fn render_expectation_json(m: &Mark) -> String {
    serde_json::json!({
        "id": m.id,
        "created": m.created,
        "start": m.start,
        "end": m.end,
        "kind": m.kind,
        "amount": m.amount,
        "keep": m.keep,
        "fmin": m.fmin,
        "fmax": m.fmax,
        "chain": m.chain,
        "harmonics": m.harmonics,
        "stem": m.stem,
        "pitch": m.pitch,
        "pitch_part": m.pitch_part,
    })
    .to_string()
}

pub(crate) fn id_counts(marks: &[Mark]) -> std::collections::HashMap<&str, usize> {
    let mut counts = std::collections::HashMap::with_capacity(marks.len());
    for m in marks {
        *counts.entry(m.id.as_str()).or_insert(0) += 1;
    }
    counts
}

/// One card changed (`AppModel.setCard`); `None` leaves that part as it is.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct CardChange {
    pub on: Option<bool>,
    pub amount: Option<f64>,
    pub cents: Option<f64>,
    pub shift_ms: Option<f64>,
    pub formant: Option<bool>,
}

pub(crate) struct PreparedLinkArchive {
    pub(crate) rejections: BTreeMap<String, &'static str>,
    pub(crate) write_bytes: Option<super::file_tx::WriteBytes>,
    pub(crate) settings: Option<crate::model::AppSettingsFile>,
    pub(crate) added: Vec<String>,
    pub(crate) issued_tokens: BTreeMap<String, Option<String>>,
    pub(crate) accepted_cids: Vec<String>,
    pub(crate) skipped_chosen: bool,
    pub(crate) pre_tokens: BTreeMap<String, Option<String>>,
    pub(crate) post_tokens: BTreeMap<String, Option<String>>,
}

impl SongApp {
    // MARK: reading the list

    /// A marker's number (1-based, its place in the list).
    pub fn number_of_mark(&self, m: &Mark) -> usize {
        self.marks.iter().position(|x| x.id == m.id).unwrap_or(0) + 1
    }

    pub fn mark(&self, id: &str) -> Option<&Mark> {
        self.marks.iter().find(|m| m.id == id)
    }

    /// Fixed versions made for a mark; `None` gives the ones not tied to any mark.
    pub fn candidates_for(&self, mark_id: Option<&str>) -> Vec<&Candidate> {
        self.candidates
            .iter()
            .filter(|c| match mark_id {
                Some(id) => c.mark_id.as_deref() == Some(id),
                None => c.mark_id.as_ref().is_none_or(|id| !self.marks.iter().any(|m| &m.id == id)),
            })
            .collect()
    }

    /// The fixed versions listed for a mark, without the ones put away.
    pub fn shown_candidates(&self, mark_id: Option<&str>) -> Vec<&Candidate> {
        self.candidates_for(mark_id).into_iter().filter(|c| !self.archived.contains(&c.id)).collect()
    }

    /// The ones put away (보관), folded under the list.
    pub fn archived_candidates(&self, mark_id: Option<&str>) -> Vec<&Candidate> {
        self.candidates_for(mark_id).into_iter().filter(|c| self.archived.contains(&c.id)).collect()
    }

    pub fn candidate(&self, id: &str) -> Option<&Candidate> {
        self.candidates.iter().find(|c| c.id == id)
    }

    /// The user's own card render for a mark, if made.
    pub fn card_candidate(&self, mark_id: &str) -> Option<&Candidate> {
        let id = format!("cards-{mark_id}");
        self.candidates.iter().find(|c| c.id == id)
    }

    /// A fix's number: counted from 1 within its marker, never changed. The stored one, else the backfill's.
    pub fn number_of(&self, c: &Candidate) -> Option<i64> {
        c.stored_number().or_else(|| self.numbers.get(&c.id).copied())
    }

    /// The digit that plays a fix: its number, when it belongs to the open marker and is 1-9.
    pub fn key_of(&self, c: &Candidate) -> Option<i64> {
        let open = self.selected_mark_id.as_deref()?;
        let n = self.number_of(c)?;
        (c.mark_id.as_deref() == Some(open) && (1..=9).contains(&n)).then_some(n)
    }

    /// The open marker's fix with this number.
    pub fn fix_number(&self, n: i64, mark_id: &str) -> Option<&Candidate> {
        self.candidates.iter().find(|c| c.mark_id.as_deref() == Some(mark_id) && self.number_of(c) == Some(n))
    }

    /// A fixed version's name with its strength: "칙 소리 줄임 · 세게".
    pub fn title_of(&self, c: &Candidate) -> Text {
        match c.strength_level() {
            Some(s) if c.group.is_some() && !c.label.ends_with(&text::mark_amount_label(s).korean()) => {
                Text::Concat(vec![text::candidate_label(c), Text::plain(" · "), text::mark_amount_label(s)])
            }
            _ => text::candidate_label(c),
        }
    }

    /// Fixed versions for a mark created at or after the latest request (zero means no answer yet).
    pub fn answers_to(&self, m: &Mark) -> usize {
        let Some(asked) = m.requested.as_deref().and_then(iso::parse) else { return 0 };
        self.shown_candidates(Some(&m.id))
            .into_iter()
            .filter(|c| c.created.as_deref().and_then(iso::parse).is_some_and(|t| t >= asked))
            .count()
    }

    /// What a marker is waiting for (the list on the right).
    pub fn state_of(&self, m: &Mark) -> MarkState {
        if m.status == "resolved" {
            if m.chosen_candidate_id.as_deref() == Some("original") {
                return MarkState::KeptOriginal;
            }
            let there = m.chosen_candidate_id.as_deref().is_some_and(|id| self.candidates.iter().any(|c| c.id == id));
            return if there { MarkState::Chosen } else { MarkState::ChosenMissing };
        }
        let shown: Vec<Candidate> = self.shown_candidates(Some(&m.id)).into_iter().cloned().collect();
        let n = listen_items(&shown).len();
        if n > 0 {
            return MarkState::Fixes(n);
        }
        if m.requested.is_none() {
            MarkState::Fresh
        } else {
            MarkState::Requested
        }
    }

    pub fn mark_counts(&self) -> MarkCounts {
        let mut n = MarkCounts::default();
        for m in &self.marks {
            match self.state_of(m).group() {
                Some("to_choose") => n.to_choose += 1,
                Some("waiting") => n.waiting += 1,
                Some("done") => n.done += 1,
                _ => {}
            }
        }
        n
    }

    /// The next marker after `id` (wrapping around) whose fixes wait for a choice.
    pub fn next_to_choose(&self, after: Option<&str>) -> Option<&Mark> {
        let len = self.marks.len();
        let start = after.and_then(|i| self.marks.iter().position(|m| m.id == i)).map_or(0, |p| p + 1).min(len);
        self.marks[start..]
            .iter()
            .chain(self.marks[..start].iter())
            .find(|m| Some(m.id.as_str()) != after && matches!(self.state_of(m), MarkState::Fixes(_) | MarkState::ChosenMissing))
    }

    /// 고를 것 (the list heading) and 다음 고를 곳 (the marker page).
    pub fn open_next_to_choose(&mut self, deck: &mut dyn Deck) {
        let after = self.selected_mark_id.clone();
        if let Some(id) = self.next_to_choose(after.as_deref()).map(|m| m.id.clone()) {
            self.select_mark(Some(&id), deck);
        }
    }

    /// Finished: a fix chosen (and still there) or the original kept.
    pub fn is_finished(&self, m: &Mark) -> bool {
        matches!(self.state_of(m), MarkState::Chosen | MarkState::KeptOriginal)
    }

    /// ↑ / ↓: the previous or next marker in the list. With none open, ↓ opens the nearest one at or after the
    /// playhead and ↑ the nearest one before it.
    pub fn open_adjacent_mark(&mut self, dir: i32, deck: &mut dyn Deck) {
        if self.marks.is_empty() {
            return;
        }
        let target = match self.selected_mark_id.as_deref().and_then(|id| self.marks.iter().position(|m| m.id == id)) {
            Some(i) => {
                let j = i as i64 + i64::from(dir);
                (0..self.marks.len() as i64).contains(&j).then(|| self.marks[j as usize].id.clone())
            }
            None => {
                let t = deck.cursor() - 0.001;
                let pick = if dir > 0 {
                    self.marks.iter().filter(|m| m.start >= t).min_by(|a, b| a.start.total_cmp(&b.start))
                } else {
                    self.marks.iter().filter(|m| m.start < t).max_by(|a, b| a.start.total_cmp(&b.start))
                };
                pick.map(|m| m.id.clone())
            }
        };
        if let Some(id) = target {
            self.select_mark(Some(&id), deck);
        }
    }

    /// Where a mark is, in words: "「어느새」 바로 앞", "「어느새」 0.4초 뒤", "「어느새」에서"; with its note.
    pub fn describe(&self, m: &Mark) -> Text {
        let place = self.describe_place(m);
        match m.pitch {
            Some(p) => Text::Concat(vec![place, Text::plain(format!(" · {}", MelodyTrack::note_name(p)))]),
            None => place,
        }
    }

    fn describe_place(&self, m: &Mark) -> Text {
        let Some(a) = &m.anchor else { return Text::plain(fmt::clock(m.start)) };
        let word = || Arg::Text(Text::plain(a.text.clone()));
        let off = a.offset;
        if !m.is_point() && m.end >= a.word_start && m.start <= a.word_start + 0.05 {
            return Text::with("「%@」에서", vec![word()]);
        }
        if off.abs() < 0.15 {
            return Text::with(if off < 0.0 { "「%@」 바로 앞" } else { "「%@」 시작" }, vec![word()]);
        }
        if off > 0.0 && self.words.iter().find(|w| w.line == a.line && w.index == a.word).is_some_and(|w| m.start < w.e) {
            return Text::with("「%@」 중간", vec![word()]);
        }
        Text::with("「%@」 %.1f초 %@", vec![word(), Arg::Float(off.abs()), Arg::Text(Text::key(if off < 0.0 { "앞" } else { "뒤" }))])
    }

    /// Where a time or range is, in words, as for a mark.
    pub fn describe_range(&self, start: f64, end: f64) -> Text {
        let mut m = blank_mark("", start, end, MarkKind::Other);
        m.anchor = self.anchor_for(start);
        self.describe(&m)
    }

    /// What a marker is called in the list and on its page: its memo, else where it is.
    pub fn mark_name(&self, m: &Mark) -> Text {
        memo_title(m).map(Text::plain).unwrap_or_else(|| self.describe(m))
    }

    /// The marker the person works on with the keys (Delete, the arrows): the open one while it has the focus.
    pub fn focused_mark(&self) -> Option<&Mark> {
        self.selected_mark().filter(|_| self.mark_focused)
    }

    // MARK: adding and opening

    /// M: a range mark from the selection, else a point mark at the cursor.
    pub fn add_mark(&mut self, deck: &mut dyn Deck) {
        let (a, b) = match self.selection {
            Some((a, b)) if b - a > 0.005 => (a, b),
            _ => (deck.cursor(), deck.cursor()),
        };
        let mut m = blank_mark(&new_mark_id(), round_to(a, 4), round_to(b, 4), self.last_kind);
        m.anchor = self.anchor_for(a);
        if let Some((lo, hi)) = self.selection_band {
            if b > a {
                m.fmin = Some(lo.round());
                m.fmax = Some(hi.round());
            }
        }
        if let Some(n) = self.active_picked_note() {
            // one note of one instrument: fix it on that instrument when its sound lines up with the song
            m.pitch = Some(n.pitch);
            m.pitch_part = Some(n.part.clone());
            if self.fixable_stems().contains(&n.part) {
                m.stem = Some(n.part);
            }
        }
        self.picked_note = None;
        // the same spot marked again (same range, band and note) opens the marker already there
        if let Some(same) = self.marks.iter().find(|x| is_same_spot(x, &m)).map(|x| x.id.clone()) {
            self.selection = None;
            self.selection_band = None;
            deck.set_selection(None);
            self.select_mark_with(Some(&same), false, true, deck);
            self.say_key("같은 곳에 이미 마커가 있어서 열었어요");
            return;
        }
        self.marks.push(m.clone());
        self.sort_marks_stable();
        self.select_mark_with(Some(&m.id), false, true, deck);
        // the box went into the marker: the selection and its band end
        self.selection = None;
        self.selection_band = None;
        deck.set_selection(None);
        self.apply_band(deck);
        self.save_marks();
        let d = self.describe(&m);
        self.say(Text::with("마커 추가됨: %@", vec![Arg::Text(d)]));
    }

    /// Instruments a fix can be made on (stems.json `fix`).
    pub fn fixable_stems(&self) -> Vec<String> {
        self.stems.as_ref().map(|s| s.present().into_iter().filter(|p| p.fix == Some(true)).map(|p| p.part.clone()).collect()).unwrap_or_default()
    }

    fn sort_marks_stable(&mut self) {
        // a stable sort: marks sharing a start keep their order (numbers, ↑/↓)
        self.marks.sort_by(|a, b| a.start.total_cmp(&b.start));
    }

    /// Open a marker (None: none), seeking to it and hearing its choice.
    pub fn select_mark(&mut self, id: Option<&str>, deck: &mut dyn Deck) {
        self.select_mark_with(id, true, true, deck);
    }

    /// `seek` false keeps the playhead where it is; `hear_choice` false for a caller that switches the sound itself.
    pub fn select_mark_with(&mut self, id: Option<&str>, seek: bool, hear_choice: bool, deck: &mut dyn Deck) {
        self.select_mark_internal(id, seek, hear_choice, false, deck);
    }

    pub(crate) fn select_mark_internal(&mut self, id: Option<&str>, seek: bool, hear_choice: bool, auto_loop: bool, deck: &mut dyn Deck) {
        let id = id.filter(|i| self.marks.iter().any(|m| m.id == *i));
        let changed = id != self.selected_mark_id.as_deref();
        // a fix still loading for the marker that was open must not play, and reopen that marker, once it is in
        if changed && self.spare_listen.as_ref().is_some_and(|w| w.mark_id.as_deref() != id) {
            self.spare_listen = None;
        }
        self.selected_mark_id = id.map(str::to_string);
        self.mark_focused = id.is_some();
        self.push_mark_to_deck(deck);
        self.apply_band(deck);
        let Some(m) = self.selected_mark().cloned() else {
            self.after_selection_changed();
            self.session_dirty = true;
            return;
        };
        self.selection = None;
        if self.selection_band.take().is_some() {
            self.apply_band(deck);
        }
        deck.set_selection(None);
        if auto_loop && !self.user_disabled_loop && !deck.looping() {
            deck.set_looping(true);
        }
        if seek {
            let t = if deck.looping() || auto_loop {
                self.loop_range().map_or(m.start, |r| r.0)
            } else if m.is_point() {
                (m.start - 0.2).max(0.0)
            } else {
                m.start
            };
            deck.seek(t);
        }
        if changed {
            self.follow_mark(&m, hear_choice, deck);
        }
        self.after_selection_changed();
        self.session_dirty = true;
    }

    /// The fold and spectrogram preference follow the open marker.
    pub(crate) fn after_selection_changed(&mut self) {
        self.sync_spectrum_preference();
        self.sync_take_fold();
    }

    /// ‹ 마커 목록 and Esc: back to the list; the selection and the loop that went with the marker end too.
    pub fn close_mark(&mut self, deck: &mut dyn Deck) {
        self.select_mark(None, deck);
        self.selection = None;
        if self.selection_band.take().is_some() {
            self.apply_band(deck);
        }
        deck.set_selection(None);
        deck.set_looping(false);
    }

    // MARK: changing a marker

    pub(crate) fn note_non_drag_mark_mutation(&mut self, id: &str) {
        if let Some(drag) = self.mark_drag_start.get_mut(id) {
            drag.non_drag_mutated = true;
        }
    }

    /// Validates an active drag for `id`.
    /// - `None`: no active drag for `id`.
    /// - `Some(true)`: active drag is valid and may write.
    /// - `Some(false)`: active drag was invalidated (external edit, duplicate ID, unreadable marks.json,
    ///   or concurrent timing mutation) and must ignore all writes until `end_mark_drag`.
    fn active_drag_state(&mut self, id: &str) -> Option<bool> {
        let drag = self.mark_drag_start.get(id)?.clone();
        if drag.invalidated {
            return Some(false);
        }
        self.reconcile_marks_from_disk();
        let valid = !self.marks_unreadable
            && id_counts(&self.marks).get(id) == Some(&1)
            && self.mark_external_epoch(id) == drag.epoch_before
            && self.mark(id).is_some();
        if !valid {
            if let Some(entry) = self.mark_drag_start.get_mut(id) {
                entry.invalidated = true;
            }
            return Some(false);
        }
        Some(true)
    }

    /// Changes a marker: start and end kept in order and inside the song, the word it sits on found again, the
    /// list kept in time order. A chosen card fix whose spot moved no longer matches its marker.
    pub fn update_mark(&mut self, id: &str, body: impl FnOnce(&mut Mark)) {
        self.update_mark_inner(id, false, body);
    }

    fn update_mark_inner(&mut self, id: &str, from_drag: bool, body: impl FnOnce(&mut Mark)) {
        let Some(i) = self.marks.iter().position(|m| m.id == id) else { return };
        let old = self.marks[i].clone();
        let mut m = old.clone();
        body(&mut m);
        if m.end < m.start {
            std::mem::swap(&mut m.start, &mut m.end);
        }
        m.start = m.start.max(0.0);
        m.end = m.end.max(m.start);
        if !from_drag {
            if let Some(drag) = self.mark_drag_start.get_mut(id) {
                drag.non_drag_mutated = true;
                if (m.start - old.start).abs() > 1e-6 || (m.end - old.end).abs() > 1e-6 {
                    drag.invalidated = true;
                }
            }
        }
        m.anchor = self.anchor_for(m.start);
        m.updated = iso::now();
        let spot_changed = (m.start - old.start).abs() > 1e-6 || (m.end - old.end).abs() > 1e-6 || m.fmin != old.fmin || m.fmax != old.fmax;
        let chain_changed = m.chain != old.chain || m.harmonics != old.harmonics || m.stem != old.stem;
        if spot_changed || chain_changed {
            let gen = self.render_generation.entry(m.id.clone()).or_insert(0);
            *gen = gen.wrapping_add(1);
        }
        if spot_changed && m.chosen_candidate_id.as_deref() == Some(&format!("cards-{}", m.id)) {
            self.stale_chosen_marks.insert(m.id.clone());
        }
        let moved = m.start != old.start;
        self.marks[i] = m;
        if moved && !self.marks.windows(2).all(|w| w[0].start <= w[1].start) {
            self.sort_marks_stable();
        }
        self.save_marks();
        self.after_marks_changed();
    }

    /// Drag on the timeline: moves a marker, keeping its length, inside the song.
    pub fn move_mark(&mut self, id: &str, raw_start: f64, deck: &mut dyn Deck) {
        if !raw_start.is_finite() {
            return;
        }
        let dragging = match self.active_drag_state(id) {
            Some(false) => {
                self.push_mark_to_deck(deck);
                self.apply_band(deck);
                return;
            }
            Some(true) => true,
            None => {
                let epoch_before = self.mark_external_epoch(id);
                self.reconcile_marks_from_disk();
                if self.marks_unreadable
                    || id_counts(&self.marks).get(id) != Some(&1)
                    || self.mark_external_epoch(id) != epoch_before
                {
                    self.push_mark_to_deck(deck);
                    self.apply_band(deck);
                    return;
                }
                false
            }
        };
        let d = self.duration();
        self.update_mark_inner(id, dragging, |m| {
            let len = (m.end - m.start).max(0.0);
            let max_start = if d > 0.0 { (d - len).max(0.0) } else { raw_start.max(0.0) };
            let s = raw_start.max(0.0).min(max_start);
            m.start = s;
            m.end = s + len;
        });
        self.push_mark_to_deck(deck);
        self.apply_band(deck);
    }

    /// A drag on the timeline begins: the marker's place, epoch, and stale state are kept, so the whole drag is one undo step.
    pub fn begin_mark_drag(&mut self, id: &str) -> bool {
        self.begin_mark_drag_checked(id, None)
    }

    /// Starts a drag only when `marks.json` is readable, `id` is unique, and (if provided) the current timing matches the UI baseline.
    pub fn begin_mark_drag_checked(&mut self, id: &str, expected: Option<(f64, f64)>) -> bool {
        if self.mark_drag_start.contains_key(id) {
            return false;
        }
        self.reconcile_marks_from_disk();
        if self.marks_unreadable || id_counts(&self.marks).get(id) != Some(&1) {
            return false;
        }
        let Some(m) = self.mark(id).cloned() else { return false };
        if let Some((exp_s, exp_e)) = expected {
            if !exp_s.is_finite()
                || !exp_e.is_finite()
                || (m.start - exp_s).abs() > 1e-6
                || (m.end - exp_e).abs() > 1e-6
            {
                return false;
            }
        }
        let drag = super::ActiveMarkDrag {
            start: m.start,
            end: m.end,
            epoch_before: self.mark_external_epoch(id),
            was_stale: self.stale_chosen_marks.contains(id),
            orig_chosen: m.chosen_candidate_id,
            orig_fmin: m.fmin,
            orig_fmax: m.fmax,
            orig_chain: m.chain,
            orig_harmonics: m.harmonics,
            orig_stem: m.stem,
            non_drag_mutated: false,
            invalidated: false,
        };
        self.mark_drag_start.insert(id.to_string(), drag);
        true
    }

    /// Cancels an active drag using the core's approved baseline snapshot (never writes if invalidated by an external/concurrent edit).
    pub fn cancel_mark_drag(&mut self, id: &str, deck: &mut dyn Deck) {
        if self.active_drag_state(id) == Some(true) {
            if let Some(drag) = self.mark_drag_start.get(id).cloned() {
                self.update_mark_inner(id, true, |m| {
                    m.start = drag.start;
                    m.end = drag.end;
                });
                self.push_mark_to_deck(deck);
                self.apply_band(deck);
            }
        }
        self.end_mark_drag(id);
    }

    /// The drag ended: one "마커 이동" step back to where it began (none if it did not move, was cancelled, or changed externally).
    pub fn end_mark_drag(&mut self, id: &str) {
        let Some(drag) = self.mark_drag_start.remove(id) else { return };
        self.reconcile_marks_from_disk();
        if drag.invalidated
            || self.marks_unreadable
            || id_counts(&self.marks).get(id) != Some(&1)
            || self.mark_external_epoch(id) != drag.epoch_before
        {
            return;
        }
        let Some(cur) = self.mark(id).cloned() else { return };
        if (cur.start - drag.start).abs() <= 1e-6 && (cur.end - drag.end).abs() <= 1e-6 {
            if !drag.was_stale
                && !drag.non_drag_mutated
                && cur.chosen_candidate_id == drag.orig_chosen
                && cur.fmin == drag.orig_fmin
                && cur.fmax == drag.orig_fmax
                && cur.chain == drag.orig_chain
                && cur.harmonics == drag.orig_harmonics
                && cur.stem == drag.orig_stem
                && self.stale_chosen_marks.remove(id)
            {
                self.after_marks_changed();
            }
            return;
        }
        self.register_field_undo(
            "마커 이동",
            Step::Timing {
                id: id.to_string(),
                start: drag.start,
                end: drag.end,
                expected_start: cur.start,
                expected_end: cur.end,
                expected_epoch: drag.epoch_before,
            },
        );
    }

    /// Sets a marker's start and end as one undo step ("마커 이동").
    pub fn set_mark_timing(&mut self, id: &str, start: f64, end: f64, deck: &mut dyn Deck) {
        self.set_mark_timing_named(id, start, end, "마커 이동", None, deck);
    }

    fn can_replay_mark(&mut self, id: &str, expected_epoch: u64) -> Option<Mark> {
        self.reconcile_marks_from_disk();
        if id_counts(&self.marks).get(id) != Some(&1) {
            return None;
        }
        if self.mark_external_epoch(id) != expected_epoch {
            return None;
        }
        self.mark(id).cloned()
    }

    fn set_mark_timing_named(
        &mut self,
        id: &str,
        start: f64,
        end: f64,
        name: &'static str,
        expected: Option<(f64, f64, u64)>,
        deck: &mut dyn Deck,
    ) {
        if !start.is_finite() || !end.is_finite() {
            return;
        }
        let mut dragging = false;
        let (cur, epoch_before) = if let Some((exp_s, exp_e, exp_epoch)) = expected {
            let Some(m) = self.can_replay_mark(id, exp_epoch) else {
                self.push_mark_to_deck(deck);
                self.apply_band(deck);
                return;
            };
            if (m.start - exp_s).abs() > 1e-6 || (m.end - exp_e).abs() > 1e-6 {
                self.push_mark_to_deck(deck);
                self.apply_band(deck);
                return;
            }
            (m, exp_epoch)
        } else {
            dragging = match self.active_drag_state(id) {
                Some(false) => {
                    self.push_mark_to_deck(deck);
                    self.apply_band(deck);
                    return;
                }
                Some(true) => true,
                None => {
                    let epoch_before = self.mark_external_epoch(id);
                    self.reconcile_marks_from_disk();
                    if self.marks_unreadable || self.mark_external_epoch(id) != epoch_before {
                        self.push_mark_to_deck(deck);
                        self.apply_band(deck);
                        return;
                    }
                    false
                }
            };
            if id_counts(&self.marks).get(id) != Some(&1) {
                self.push_mark_to_deck(deck);
                self.apply_band(deck);
                return;
            }
            let Some(m) = self.mark(id).cloned() else {
                self.push_mark_to_deck(deck);
                self.apply_band(deck);
                return;
            };
            (m, self.mark_external_epoch(id))
        };
        let (mut target_start, mut target_end) = (start, end);
        if target_end < target_start {
            std::mem::swap(&mut target_start, &mut target_end);
        }
        let d = self.duration();
        if dragging && d > 0.0 {
            target_start = target_start.clamp(0.0, d);
            target_end = target_end.clamp(target_start, d);
        } else {
            target_start = target_start.max(0.0);
            target_end = target_end.max(target_start);
        }
        self.update_mark_inner(id, dragging, |m| {
            m.start = target_start;
            m.end = target_end;
        });
        self.push_mark_to_deck(deck);
        self.apply_band(deck);
        if dragging {
            // Inside BeginMarkDrag..EndMarkDrag, EndMarkDrag records one undo step for the whole drag.
            return;
        }
        if self.mark_external_epoch(id) != epoch_before || id_counts(&self.marks).get(id) != Some(&1) {
            return;
        }
        let Some(updated) = self.mark(id).cloned() else { return };
        if (updated.start - target_start).abs() > 1e-6 || (updated.end - target_end).abs() > 1e-6 {
            return;
        }
        if (updated.start - cur.start).abs() <= 1e-6 && (updated.end - cur.end).abs() <= 1e-6 {
            return;
        }
        self.register_field_undo(
            name,
            Step::Timing {
                id: id.to_string(),
                start: cur.start,
                end: cur.end,
                expected_start: updated.start,
                expected_end: updated.end,
                expected_epoch: epoch_before,
            },
        );
    }

    /// Arrow keys: move the selected mark by `delta` seconds (both edges), or one edge of a range.
    pub fn nudge_selected_mark(&mut self, delta: f64, deck: &mut dyn Deck) {
        let Some(m) = self.selected_mark().cloned() else { return };
        let d = self.duration();
        let len = (m.end - m.start).max(0.0);
        let max_start = if d > 0.0 { (d - len).max(0.0) } else { (m.start + delta).max(0.0) };
        let s = (m.start + delta).max(0.0).min(max_start);
        self.set_mark_timing(&m.id, s, s + len, deck);
        if let Some(u) = self.selected_mark().cloned() {
            let t = self.describe(&u);
            self.say(t);
        }
    }

    /// Shift+arrow: one edge of a range marker (`start` true moves the start). A point marker moves whole.
    pub fn nudge_selected_edge(&mut self, delta: f64, start: bool, deck: &mut dyn Deck) {
        let Some(m) = self.selected_mark().cloned() else { return };
        if m.is_point() {
            self.nudge_selected_mark(delta, deck);
            return;
        }
        let d = self.duration();
        let top = if d > 0.0 { d } else { f64::INFINITY };
        let (s, e) = if start { ((m.start + delta).clamp(0.0, m.end), m.end) } else { (m.start, (m.end + delta).clamp(m.start, top)) };
        self.set_mark_timing(&m.id, s, e, deck);
    }

    pub fn set_kind(&mut self, id: &str, kind: MarkKind) {
        self.last_kind = kind;
        self.restore_kind(id, kind, "마커 유형 변경", None);
    }

    fn restore_kind(&mut self, id: &str, kind: MarkKind, name: &'static str, expected: Option<(MarkKind, u64)>) {
        let (cur, epoch_before) = if let Some((exp_kind, exp_epoch)) = expected {
            let Some(m) = self.can_replay_mark(id, exp_epoch) else { return };
            if m.kind != exp_kind || m.kind == kind {
                return;
            }
            (m, exp_epoch)
        } else {
            if id_counts(&self.marks).get(id) != Some(&1) {
                return;
            }
            let Some(m) = self.mark(id).filter(|m| m.kind != kind).cloned() else { return };
            (m, self.mark_external_epoch(id))
        };
        self.last_kind = kind;
        self.update_mark(id, |m| m.kind = kind);
        let accepted = self.mark_external_epoch(id) == epoch_before
            && id_counts(&self.marks).get(id) == Some(&1)
            && self.mark(id).is_some_and(|updated| updated.kind == kind);
        if !accepted {
            return;
        }
        self.register_field_undo(
            name,
            Step::Kind {
                id: id.to_string(),
                kind: cur.kind,
                expected_kind: kind,
                expected_epoch: epoch_before,
            },
        );
    }

    pub fn set_amount(&mut self, id: &str, amount: MarkAmount) {
        self.update_mark(id, |m| m.amount = amount);
    }

    pub fn set_note(&mut self, id: &str, note: &str) {
        let note = note.to_string();
        self.update_mark(id, |m| m.note = note);
    }

    /// What a fix must keep (melody, timing).
    pub fn set_keep(&mut self, id: &str, keep: Vec<String>) {
        self.update_mark(id, |m| m.keep = keep);
    }

    // MARK: delete and bring back

    fn same_mark_content(a: &Mark, b: &Mark) -> bool {
        same_mark_content(a, b)
    }

    fn id_counts(marks: &[Mark]) -> std::collections::HashMap<&str, usize> {
        id_counts(marks)
    }

    pub(crate) fn cleanup_deleted_playback(&mut self, removed_ids: &BTreeSet<String>, was_open_id: Option<&str>, deck: &mut dyn Deck) {
        if let Some(oid) = was_open_id {
            if self.selected_mark_id.is_none() || self.selected_mark_id.as_deref() == Some(oid) {
                self.selected_mark_id = None;
                self.mark_focused = false;
                if deck.looping() && self.selection.is_none() {
                    deck.set_looping(false);
                }
            }
        }
        if self.active_slot != 0
            && self
                .candidate_in(self.active_slot)
                .and_then(|c| c.mark_id.as_deref())
                .is_some_and(|mid| removed_ids.contains(mid))
        {
            self.set_active(0, deck);
        }
        if self
            .auto_listen
            .as_ref()
            .and_then(|a| a.mark_id.as_deref())
            .is_some_and(|mid| removed_ids.contains(mid))
        {
            self.auto_listen = None;
        }
        let spare_hits_removed = self
            .spare_listen
            .as_ref()
            .and_then(|w| w.mark_id.as_deref())
            .is_some_and(|mid| removed_ids.contains(mid))
            || self
                .spare_loading_id
                .as_deref()
                .or_else(|| self.spare_candidate_id().as_deref().map(|_| ""))
                .and_then(|id| {
                    let cid = if id.is_empty() { self.spare_candidate_id()? } else { id.to_string() };
                    self.candidate(&cid)?.mark_id.as_deref().map(str::to_string)
                })
                .is_some_and(|mid| removed_ids.contains(&mid));
        if spare_hits_removed {
            self.spare_listen = None;
            self.spare_loading_id = None;
            if self.loading.contains_key(&super::SPARE) || self.active_slot == super::SPARE {
                self.clear_slot(super::SPARE, deck);
            }
        }
        for id in removed_ids {
            let gen = self.render_generation.entry(id.clone()).or_insert(0);
            *gen = gen.wrapping_add(1);
            self.render_again.retain(|x| x != id);
            self.scheduled_renders.retain(|x| x != id);
            self.render_after_stop.remove(id);
            if !self.marks_unreadable && !self.marks_on_disk.iter().any(|d| d.id == *id) {
                self.committed_renders.remove(id);
                self.requested_renders.remove(id);
                self.queued_archive_tokens.remove(id);
                self.undispatched_link_renders.remove(id);
            }
        }
        self.push_mark_to_deck(deck);
        self.apply_band(deck);
    }

    pub(crate) fn finish_deleted_marks(
        &mut self,
        actual: Vec<(usize, Mark)>,
        was_open_id: Option<String>,
        deck: &mut dyn Deck,
    ) -> Option<DeletedMark> {
        if actual.is_empty() {
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return None;
        }
        let actual_ids: BTreeSet<String> = actual.iter().map(|(_, m)| m.id.clone()).collect();
        for id in &actual_ids {
            self.pending_vanished_marks.remove(id);
        }
        let pending_renders: BTreeSet<String> = actual_ids
            .iter()
            .filter(|id| {
                self.rendering_mark_id.as_deref() == Some(id.as_str())
                    || self.render_again.iter().any(|x| x == *id)
                    || self.scheduled_renders.iter().any(|x| x == *id)
                    || self.render_after_stop.contains(*id)
            })
            .cloned()
            .collect();
        let actual_open_id = was_open_id.filter(|id| actual_ids.contains(id));
        self.cleanup_deleted_playback(&actual_ids, actual_open_id.as_deref(), deck);

        self.status_serial += 1;
        let token = self.status_serial;
        let (first_num, first_mark) = actual[0].clone();
        let title = self.mark_name(&first_mark);
        if actual.len() == 1 {
            let d = DeletedMark {
                mark: first_mark,
                number: first_num,
                title,
                was_open: actual_open_id.is_some(),
                open_id: actual_open_id,
                token,
                command_z: true,
                batch: Vec::new(),
                pending_renders,
            };
            self.deleted_mark = Some(d.clone());
            self.undo.register("마커 삭제", Step::Restore(Box::new(d.clone())));
            return Some(d);
        }
        let d = DeletedMark {
            mark: first_mark,
            number: first_num,
            title,
            was_open: actual_open_id.is_some(),
            open_id: actual_open_id.clone(),
            token,
            command_z: true,
            batch: actual.clone(),
            pending_renders: pending_renders.clone(),
        };
        self.deleted_mark = Some(d.clone());
        self.undo.register(
            "마커 삭제",
            Step::RestoreBatch {
                items: actual,
                was_open_id: actual_open_id,
                token,
                pending_renders,
            },
        );
        Some(d)
    }

    fn delete_marks_internal(
        &mut self,
        ids: &[String],
        expected: Option<&[(Mark, u64)]>,
        deck: &mut dyn Deck,
    ) -> Option<DeletedMark> {
        let intended: Vec<(Mark, Option<u64>)> = if let Some(snaps) = expected {
            snaps.iter().map(|(m, ep)| (m.clone(), Some(*ep))).collect()
        } else {
            let seen: BTreeSet<&str> = ids.iter().map(String::as_str).collect();
            let pre_counts = Self::id_counts(&self.marks);
            self.marks
                .iter()
                .filter(|m| seen.contains(m.id.as_str()) && pre_counts.get(m.id.as_str()) == Some(&1))
                .map(|m| (m.clone(), None))
                .collect()
        };
        if intended.is_empty() {
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return None;
        }
        // Always reconcile first while matching against the intended pre-reconcile snapshots:
        // external edits fail content/epoch equality, external deletes drop out, and duplicate IDs become ambiguous and untouched.
        self.reconcile_marks_from_disk();
        let counts = Self::id_counts(&self.marks);
        let attempted: Vec<(usize, Mark)> = self
            .marks
            .iter()
            .enumerate()
            .filter(|(_, m)| {
                counts.get(m.id.as_str()) == Some(&1)
                    && intended.iter().any(|(snap, exp_epoch)| {
                        exp_epoch.is_none_or(|ep| self.mark_external_epoch(&m.id) == ep)
                            && Self::same_mark_content(snap, m)
                    })
            })
            .map(|(i, m)| (i + 1, m.clone()))
            .collect();
        if attempted.is_empty() {
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return None;
        }
        let attempted_ids: BTreeSet<String> = attempted.iter().map(|(_, m)| m.id.clone()).collect();
        let was_open_id = self.selected_mark_id.clone().filter(|id| attempted_ids.contains(id));
        self.marks.retain(|m| !attempted_ids.contains(&m.id));
        self.save_marks();
        self.after_marks_changed();

        let actual: Vec<(usize, Mark)> = attempted
            .into_iter()
            .filter(|(_, m)| !self.marks.iter().any(|cur| cur.id == m.id))
            .collect();
        let out = self.finish_deleted_marks(actual, was_open_id, deck);
        self.sync_deck_if_needed(deck);
        out
    }

    /// Delete a marker. It can come back (Ctrl+Z, or 되돌리기 on the panel) with everything it had: the memo,
    /// band, effect cards, request and choice. Its fixes never left candidates.json, so they rejoin it by its id.
    pub fn delete_mark(&mut self, id: &str, deck: &mut dyn Deck) -> Option<DeletedMark> {
        self.delete_marks_internal(&[id.to_string()], None, deck)
    }

    /// Delete one or more markers atomically as a single undo step and single save.
    pub fn delete_marks(&mut self, ids: &[String], deck: &mut dyn Deck) -> Option<DeletedMark> {
        self.delete_marks_internal(ids, None, deck)
    }

    /// Deletes markers only after verifying full canonical revisions under the project write lock,
    /// rejecting the entire batch with zero partial writes if any target or disk byte changed.
    pub fn delete_marks_checked(
        &mut self,
        ids: &[String],
        expected_revisions: Option<&BTreeMap<String, String>>,
        deck: &mut dyn Deck,
    ) -> std::result::Result<Option<DeletedMark>, &'static str> {
        let Some(revs) = expected_revisions else {
            return Ok(self.delete_marks(ids, deck));
        };
        let unique_ids: BTreeSet<&str> = ids.iter().map(String::as_str).filter(|s| !s.is_empty()).collect();
        if unique_ids.is_empty() || revs.len() != unique_ids.len() || unique_ids.iter().any(|id| !revs.contains_key(*id)) {
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return Err("marks_changed");
        }
        let Some(root) = self.root.clone() else {
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return Err("marks_changed");
        };
        if self.files.is_none() {
            let counts = Self::id_counts(&self.marks);
            for (id, expected_rev) in revs {
                if counts.get(id.as_str()) != Some(&1)
                    || self.mark(id).is_none_or(|cur| mark_revision(cur) != *expected_rev)
                {
                    self.push_mark_to_deck(deck);
                    self.apply_band(deck);
                    return Err("marks_changed");
                }
            }
            let actual: Vec<(usize, Mark)> = self
                .marks
                .iter()
                .enumerate()
                .filter(|(_, m)| unique_ids.contains(m.id.as_str()))
                .map(|(i, m)| (i + 1, m.clone()))
                .collect();
            let was_open_id = self.selected_mark_id.clone().filter(|id| unique_ids.contains(id.as_str()));
            self.marks.retain(|m| !unique_ids.contains(m.id.as_str()));
            self.after_marks_changed();
            return Ok(self.finish_deleted_marks(actual, was_open_id, deck));
        }
        if self.marks_unreadable {
            self.reload_marks();
            self.sync_deck(deck);
            return Err("marks_changed");
        }
        let marks_path = self.files.as_ref().expect("checked").path("marks.json");
        let base_marks = self.marks_on_disk.clone();
        let mem_marks = self.marks.clone();
        let has_unsaved = self.has_unsaved_marks();
        let base_taken = self.taken_ai_marks_on_disk.clone();
        let self_taken = self.taken_ai_marks.clone();
        enum DeleteTx {
            Published {
                disk_marks: Vec<Mark>,
                merged_marks: Vec<Mark>,
                new_marks: Vec<Mark>,
                deleted: Vec<(usize, Mark)>,
                merged_taken: BTreeMap<String, String>,
            },
            Conflict,
            Unreadable,
            WriteFailed,
        }
        let tx = super::file_tx::with_project_write_lock(&root, || {
            let before = match super::file_tx::read_raw_optional(&marks_path) {
                Ok(b) => b,
                Err(_) => return Ok(DeleteTx::Unreadable),
            };
            let disk = match before.as_deref() {
                None => {
                    if !has_unsaved || !base_marks.is_empty() {
                        return Ok(DeleteTx::Conflict);
                    }
                    crate::model::MarksFile::new(Vec::new())
                }
                Some(bytes) => {
                    if super::file_tx::check_schema_version_bytes("marks.json", bytes).is_err() {
                        return Ok(DeleteTx::WriteFailed);
                    }
                    match serde_json::from_slice::<crate::model::MarksFile>(bytes) {
                        Ok(d) => d,
                        Err(_) => return Ok(DeleteTx::Unreadable),
                    }
                }
            };
            let disk_counts = Self::id_counts(&disk.marks);
            let merged = if has_unsaved {
                super::merge_after_stop(&base_marks, &mem_marks, &disk.marks)
            } else {
                disk.marks.clone()
            };
            let counts = Self::id_counts(&merged);
            for (id, expected_rev) in revs {
                if counts.get(id.as_str()) != Some(&1) || disk_counts.get(id.as_str()).copied().unwrap_or(0) > 1 {
                    return Ok(DeleteTx::Conflict);
                }
                let Some(cur) = merged.iter().find(|m| m.id == *id) else {
                    return Ok(DeleteTx::Conflict);
                };
                if mark_revision(cur) != *expected_rev {
                    return Ok(DeleteTx::Conflict);
                }
            }
            let deleted: Vec<(usize, Mark)> = merged
                .iter()
                .enumerate()
                .filter(|(_, m)| unique_ids.contains(m.id.as_str()))
                .map(|(i, m)| (i + 1, m.clone()))
                .collect();
            if deleted.len() != unique_ids.len() {
                return Ok(DeleteTx::Conflict);
            }
            let new_marks: Vec<Mark> = merged
                .iter()
                .filter(|m| !unique_ids.contains(m.id.as_str()))
                .cloned()
                .collect();
            let disk_taken = disk.taken_ai_marks.unwrap_or_default();
            let merged_taken = super::merge_taken_ai_marks(&base_taken, &self_taken, &disk_taken);
            let mut next_file = crate::model::MarksFile::new(new_marks.clone());
            next_file.taken_ai_marks = (!merged_taken.is_empty()).then(|| merged_taken.clone());
            next_file.extra = disk.extra;
            match super::file_tx::publish_json_if_unchanged(&marks_path, "marks.json", before.as_deref(), &next_file) {
                Ok(super::file_tx::PublishOutcome::Published) => Ok(DeleteTx::Published {
                    disk_marks: disk.marks,
                    merged_marks: merged,
                    new_marks,
                    deleted,
                    merged_taken,
                }),
                Ok(super::file_tx::PublishOutcome::Conflict) => Ok(DeleteTx::Conflict),
                Err(_) => Ok(DeleteTx::WriteFailed),
            }
        });
        match tx {
            Ok(DeleteTx::Published { disk_marks, merged_marks, new_marks, deleted, merged_taken }) => {
                if has_unsaved {
                    self.record_merge_conflicts(
                        &base_marks,
                        &mem_marks,
                        &disk_marks,
                        &merged_marks,
                        &base_taken,
                        &self_taken,
                        &merged_taken,
                    );
                }
                let before_marks = std::mem::take(&mut self.marks);
                let was_open_any = self.selected_mark_id.clone();
                let deleted_ids: BTreeSet<String> = deleted.iter().map(|(_, m)| m.id.clone()).collect();
                let was_open_deleted = was_open_any.clone().filter(|id| deleted_ids.contains(id));
                if disk_marks != self.marks_on_disk {
                    self.note_external_mark_changes(&disk_marks);
                    self.marks = new_marks;
                    self.marks_on_disk = disk_marks;
                    self.prune_externally_changed_renders(&deleted_ids);
                    self.marks_on_disk = self.marks.clone();
                } else {
                    self.marks = new_marks;
                    self.marks_on_disk = self.marks.clone();
                }
                self.taken_ai_marks = merged_taken.clone();
                self.taken_ai_marks_on_disk = merged_taken;
                self.marks_dirty = false;
                self.marks_write_failed = false;
                self.session_dirty = true;
                self.link_revision += 1;
                if let Some(f) = self.files.as_mut() {
                    f.mark_seen("marks.json");
                }
                let mut vanished_non_deleted: BTreeSet<String> = before_marks
                    .into_iter()
                    .map(|m| m.id)
                    .filter(|id| !deleted_ids.contains(id) && !self.marks.iter().any(|cur| cur.id == *id))
                    .collect();
                let pending_vanished = std::mem::take(&mut self.pending_vanished_marks);
                let pending_open = std::mem::take(&mut self.pending_vanished_open_id);
                for id in pending_vanished {
                    if !deleted_ids.contains(&id) && !self.marks.iter().any(|cur| cur.id == id) {
                        vanished_non_deleted.insert(id);
                    }
                }
                let was_open_external = was_open_any
                    .filter(|id| vanished_non_deleted.contains(id))
                    .or_else(|| pending_open.filter(|id| vanished_non_deleted.contains(id)));
                self.after_marks_changed();
                let out = self.finish_deleted_marks(deleted, was_open_deleted, deck);
                if !vanished_non_deleted.is_empty() {
                    self.cleanup_deleted_playback(&vanished_non_deleted, was_open_external.as_deref(), deck);
                }
                self.deck_needs_sync = false;
                self.record_committed_pending_renders();
                self.render_waiting();
                Ok(out)
            }
            Ok(DeleteTx::Conflict) => {
                self.reconcile_marks_from_disk();
                self.sync_deck(deck);
                Err("marks_changed")
            }
            Ok(DeleteTx::Unreadable) => {
                self.reload_marks();
                self.sync_deck(deck);
                Err("marks_changed")
            }
            Ok(DeleteTx::WriteFailed) | Err(_) => {
                self.sync_deck(deck);
                Err("marks_write_failed")
            }
        }
    }

    /// Put a batch of deleted markers back where they were, skipping IDs already present and recording
    /// only exact post-merge snapshots so redo never deletes an externally modified marker.
    pub fn restore_batch(
        &mut self,
        items: &[(usize, Mark)],
        was_open_id: Option<&str>,
        token: u64,
        pending_renders: &BTreeSet<String>,
        deck: &mut dyn Deck,
    ) {
        if !self.undo.is_replaying() {
            self.undo.retire_restore_token(token);
        }
        self.reconcile_marks_from_disk();
        let mut sorted: Vec<(usize, Mark)> = items.to_vec();
        sorted.sort_by_key(|(num, _)| *num);
        let mut attempted: Vec<Mark> = Vec::new();
        for (num, mark) in sorted {
            if self.marks.iter().any(|m| m.id == mark.id) {
                continue;
            }
            let at = num.saturating_sub(1).min(self.marks.len());
            attempted.push(mark.clone());
            self.marks.insert(at, mark);
        }
        if !attempted.is_empty() {
            if !self.marks.windows(2).all(|w| w[0].start <= w[1].start) {
                self.sort_marks_stable();
            }
            self.save_marks();
            self.after_marks_changed();
        }
        self.push_mark_to_deck(deck);
        self.apply_band(deck);
        let post_counts = Self::id_counts(&self.marks);
        let actually_restored: Vec<Mark> = attempted
            .into_iter()
            .filter(|m| {
                post_counts.get(m.id.as_str()) == Some(&1)
                    && self.marks.iter().any(|cur| Self::same_mark_content(cur, m))
            })
            .collect();
        for m in &actually_restored {
            if pending_renders.contains(&m.id)
                || (self.card_candidate(&m.id).is_none()
                    && m.chain.as_ref().is_some_and(|c| c.iter().any(ChainCard::is_active)))
            {
                self.schedule_render(&m.id);
            }
        }
        if self.deleted_mark.as_ref().is_some_and(|x| x.token == token) {
            self.deleted_mark = None;
        }
        if self.undo.is_replaying() && !actually_restored.is_empty() {
            let snapshots: Vec<(Mark, u64)> = actually_restored
                .iter()
                .map(|m| (m.clone(), self.mark_external_epoch(&m.id)))
                .collect();
            self.undo.register("마커 삭제", Step::DeleteBatch { snapshots });
        }
        if let Some(open_id) = was_open_id {
            if actually_restored.iter().any(|m| m.id == open_id) {
                self.select_mark(Some(open_id), deck);
            }
        }
        if !actually_restored.is_empty() {
            self.say_key("마커를 되돌렸어요");
        }
    }

    /// Put a deleted marker back where it was (in time order), and reopen it if it was open.
    pub fn restore_mark(&mut self, d: &DeletedMark, deck: &mut dyn Deck) {
        if !self.undo.is_replaying() {
            self.undo.retire_restore_token(d.token);
        }
        self.reconcile_marks_from_disk();
        if self.marks.iter().any(|m| m.id == d.mark.id) {
            if self.deleted_mark.as_ref().is_some_and(|x| x.batch.is_empty() && x.token == d.token) {
                self.deleted_mark = None;
            }
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return;
        }
        // back at its number: a marker sharing its start must not swap places with it
        let at = (d.number.saturating_sub(1)).min(self.marks.len());
        self.marks.insert(at, d.mark.clone());
        if !self.marks.windows(2).all(|w| w[0].start <= w[1].start) {
            self.sort_marks_stable();
        }
        self.save_marks();
        self.after_marks_changed();
        self.push_mark_to_deck(deck);
        self.apply_band(deck);
        let restored = Self::id_counts(&self.marks).get(d.mark.id.as_str()) == Some(&1)
            && self.marks.iter().any(|cur| Self::same_mark_content(cur, &d.mark));
        if self.deleted_mark.as_ref().is_some_and(|x| x.batch.is_empty() && x.token == d.token) {
            self.deleted_mark = None;
        }
        if !restored {
            return;
        }
        if d.pending_renders.contains(&d.mark.id)
            || (self.card_candidate(&d.mark.id).is_none()
                && d.mark.chain.as_ref().is_some_and(|c| c.iter().any(ChainCard::is_active)))
        {
            self.schedule_render(&d.mark.id);
        }
        // only as Ctrl+Z's step: its redo deletes again. Put back from the panel, nothing is left to undo.
        if self.undo.is_replaying() {
            let expected_epoch = self.mark_external_epoch(&d.mark.id);
            self.undo.register("마커 삭제", Step::Delete { snapshot: d.mark.clone(), expected_epoch });
        }
        if d.was_open {
            self.select_mark(Some(&d.mark.id), deck);
        }
        self.say_key("마커를 되돌렸어요");
    }

    /// 되돌리기 on the panel: Ctrl+Z when this delete token is still on top of the undo stack,
    /// otherwise restore directly and retire only this token while keeping unrelated history.
    pub fn undo_delete(&mut self, deck: &mut dyn Deck) {
        let Some(d) = self.deleted_mark.clone() else { return };
        if self.undo.top_is_restore_token(d.token) {
            self.undo_step(deck);
            return;
        }
        if d.command_z && self.undo.undo_name() != Some("AI 마커 추가") {
            self.undo.clear();
        }
        if !d.batch.is_empty() {
            self.restore_batch(&d.batch, d.open_id.as_deref(), d.token, &d.pending_renders, deck);
        } else {
            self.restore_mark(&d, deck);
        }
    }

    /// The delete panel went away (its time ran out, or it was closed).
    pub fn dismiss_deleted(&mut self, token: u64) {
        if self.deleted_mark.as_ref().is_some_and(|d| d.token == token) {
            self.deleted_mark = None;
        }
    }

    // MARK: choosing

    /// Record the choice for a mark: a fixed version (its id), or `None` to keep the original there. The mark is
    /// the one given, else the fix's, else the open one.
    pub fn choose(&mut self, candidate_id: Option<&str>, mark_id: Option<&str>) {
        let c = candidate_id.and_then(|id| self.candidate(id)).cloned();
        if candidate_id.is_some() && c.is_none() {
            self.say_key("수정본이 없어요");
            return;
        }
        let id = mark_id.map(str::to_string).or_else(|| c.as_ref().and_then(|c| c.mark_id.clone())).or_else(|| self.selected_mark_id.clone());
        let Some(id) = id else {
            self.say_key("마커를 먼저 선택하세요");
            return;
        };
        let target = c.as_ref().map_or_else(|| "original".to_string(), |c| c.id.clone());
        let (name, toast) = match &c {
            Some(c) => ("수정본 선택", Text::with("선택됨: %@", vec![Arg::Text(text::candidate_label(c))])),
            None => ("원본 유지", Text::key("원본 유지로 선택함")),
        };
        self.set_mark_choice(&id, "resolved", Some(target), name, Some(toast.clone()), None);
        self.say(toast);
    }

    /// 원본 유지.
    pub fn keep_original(&mut self, mark_id: Option<&str>) {
        self.choose(None, mark_id);
    }

    /// 선택 취소: the marker waits for a choice again.
    pub fn clear_choice(&mut self, id: &str) {
        self.set_mark_choice(id, "open", None, "선택 취소", Some(Text::key("선택 취소됨")), None);
        self.say_key("선택 취소됨");
    }

    fn set_mark_choice(
        &mut self,
        id: &str,
        status: &str,
        chosen: Option<String>,
        name: &'static str,
        toast: Option<Text>,
        expected: Option<(&str, Option<&str>, u64)>,
    ) {
        let (cur, epoch_before) = if let Some((exp_status, exp_chosen, exp_epoch)) = expected {
            let Some(m) = self.can_replay_mark(id, exp_epoch) else { return };
            if m.status != exp_status || m.chosen_candidate_id.as_deref() != exp_chosen {
                return;
            }
            (m, exp_epoch)
        } else {
            if id_counts(&self.marks).get(id) != Some(&1) {
                return;
            }
            let Some(m) = self.mark(id).cloned() else { return };
            (m, self.mark_external_epoch(id))
        };
        if cur.status == status && cur.chosen_candidate_id == chosen {
            // choosing its own card fix again does not clear stale; any other choice clears it
            if chosen.as_deref() != Some(format!("cards-{id}").as_str()) {
                self.stale_chosen_marks.remove(id);
                self.note_non_drag_mark_mutation(id);
            }
            return;
        }
        let new_status = status.to_string();
        let new_chosen = chosen.clone();
        self.update_mark(id, |m| {
            m.status = new_status.clone();
            m.chosen_candidate_id = chosen;
        });
        let accepted = self.mark_external_epoch(id) == epoch_before
            && id_counts(&self.marks).get(id) == Some(&1)
            && self.mark(id).is_some_and(|updated| {
                updated.status == new_status && updated.chosen_candidate_id == new_chosen
            });
        if !accepted {
            return;
        }
        // choosing its own card fix again does not make an old render fit the marker's new place or settings:
        // only a new render (or another choice) clears it (Mac `setMarkChoice`)
        if new_chosen.as_deref() != Some(format!("cards-{id}").as_str()) {
            self.stale_chosen_marks.remove(id);
        }
        self.note_non_drag_mark_mutation(id);
        if let Some(t) = toast {
            self.say(t);
        }
        let revert_toast = (cur.status == "open").then(|| Text::key("선택 취소됨"));
        self.register_field_undo(
            name,
            Step::Choice {
                id: id.to_string(),
                status: cur.status,
                chosen: cur.chosen_candidate_id,
                toast: revert_toast,
                expected_status: new_status,
                expected_chosen: new_chosen,
                expected_epoch: epoch_before,
            },
        );
    }

    /// 고쳐 달라고 하기: the mark is flagged in marks.json; an AI finds it with get_requests.
    pub fn request(&mut self, id: &str) {
        self.update_mark(id, |m| m.requested = Some(iso::now()));
        self.say_key("요청 목록에 추가함");
    }

    pub fn cancel_request(&mut self, id: &str) {
        self.update_mark(id, |m| m.requested = None);
        self.say_key("요청 목록에서 뺌");
    }

    // MARK: 보관

    /// 보관: put tried fixes away. They fold under the list, keep their numbers (and number keys) and still play
    /// from their rows. A chosen one is never put away.
    pub(crate) fn try_archive(&mut self, ids: &[String]) -> crate::error::Result<bool> {
        self.try_archive_checked(ids, None)
    }

    pub(crate) fn try_archive_checked(
        &mut self,
        ids: &[String],
        expected_tokens: Option<&BTreeMap<String, Option<String>>>,
    ) -> crate::error::Result<bool> {
        let has_files = self.files.is_some();
        if has_files {
            self.reconcile_marks_from_disk();
            if self.marks_unreadable {
                return Err(crate::error::CoreError::Decode {
                    file: "marks.json".to_string(),
                    message: "marks.json is unreadable".to_string(),
                });
            }
        }
        let candidates: Vec<String> = ids
            .iter()
            .filter(|id| !self.marks.iter().any(|m| m.chosen_candidate_id.as_deref() == Some(id.as_str())))
            .cloned()
            .collect();
        if candidates.is_empty() {
            return Ok(false);
        }
        let retired: Vec<(String, Option<String>)> = candidates
            .iter()
            .filter_map(|id| self.pending_unarchive.remove_entry(id.as_str()))
            .collect();
        let root_for_check = has_files.then(|| self.root.clone()).flatten();
        let mut added: Vec<String> = Vec::new();
        let mut to_bump: Vec<String> = Vec::new();
        let mut issued_tokens: BTreeMap<String, Option<String>> = BTreeMap::new();
        let mut skipped_chosen = false;
        let wrote = match self.mutate_settings_checked(|disk| {
            added.clear();
            to_bump.clear();
            issued_tokens.clear();
            skipped_chosen = false;
            let disk_marks = match root_for_check.as_deref() {
                Some(root) => super::file_tx::read_marks_file_under_lock(root)?,
                None => None,
            };
            let eligible: Vec<String> = candidates
                .iter()
                .filter(|id| match expected_tokens {
                    None => true,
                    Some(expected) => expected
                        .get(*id)
                        .is_some_and(|exp_tok| super::file_tx::archive_token_of(disk, id) == *exp_tok),
                })
                .cloned()
                .collect();
            let list = disk.archived_candidates.get_or_insert_with(Vec::new);
            for id in &eligible {
                if disk_marks
                    .as_ref()
                    .is_some_and(|mf| mf.marks.iter().any(|m| m.chosen_candidate_id.as_deref() == Some(id.as_str())))
                {
                    skipped_chosen = true;
                    continue;
                }
                if !list.contains(id) {
                    list.push(id.clone());
                    added.push(id.clone());
                }
                to_bump.push(id.clone());
            }
            if list.is_empty() {
                disk.archived_candidates = None;
            }
            let mut token_bumped = false;
            for id in &to_bump {
                let tok = super::file_tx::set_archive_token(disk, id);
                issued_tokens.insert(id.clone(), Some(tok));
                token_bumped = true;
            }
            Ok(!added.is_empty() || token_bumped)
        }) {
            Ok(w) => w,
            Err(e) => {
                for (id, tok) in retired {
                    self.pending_unarchive.insert(id, tok);
                }
                return Err(e);
            }
        };
        for (id, tok) in retired {
            if !to_bump.iter().any(|x| x == &id) {
                self.pending_unarchive.insert(id, tok);
            }
        }
        if skipped_chosen {
            self.reconcile_marks_from_disk();
        }
        if wrote && !added.is_empty() {
            let step_tokens: BTreeMap<String, Option<String>> = added
                .iter()
                .map(|id| (id.clone(), issued_tokens.get(id).cloned().flatten()))
                .collect();
            self.say_key("보관함으로 옮겼어요");
            self.register_field_undo(
                "보관",
                Step::Archive {
                    ids: added,
                    archive: false,
                    expected_tokens: step_tokens,
                },
            );
            self.after_selection_changed();
            return Ok(true);
        }
        Ok(false)
    }

    pub fn archive(&mut self, ids: &[String]) {
        let _ = self.try_archive(ids);
    }

    /// Prepares staged Link archive ops while the caller already holds `.app-write.lock`,
    /// without publishing `app.json` or mutating `self` until commit succeeds.
    pub(crate) fn prepare_archive_link_batch_under_lock(
        &self,
        dir: &std::path::Path,
        candidate_ids: &[String],
        render_mark_ids: &[String],
        marks_already_checked: bool,
    ) -> std::result::Result<PreparedLinkArchive, &'static str> {
        let mut unique: Vec<String> = Vec::new();
        for cid in candidate_ids {
            if !unique.iter().any(|x| x == cid) {
                unique.push(cid.clone());
            }
        }
        let app_path = dir.join("app.json");
        let app_before = match super::file_tx::read_raw_optional(&app_path) {
            Ok(b) => b,
            Err(_) if !unique.is_empty() => return Err("settings_write_failed"),
            Err(_) => None,
        };
        let mut disk = match app_before.as_deref() {
            None => crate::model::AppSettingsFile::default(),
            Some(bytes) => {
                if super::file_tx::check_schema_version_bytes("app.json", bytes).is_err() {
                    if !unique.is_empty() {
                        return Err("settings_write_failed");
                    }
                    self.settings.clone()
                } else {
                    match serde_json::from_slice::<crate::model::AppSettingsFile>(bytes) {
                        Ok(d) => d,
                        Err(_) if !unique.is_empty() => return Err("settings_write_failed"),
                        Err(_) => self.settings.clone(),
                    }
                }
            }
        };
        let mut pre_tokens: BTreeMap<String, Option<String>> = BTreeMap::new();
        for mid in render_mark_ids {
            let cid = format!("cards-{mid}");
            pre_tokens.insert(mid.clone(), super::file_tx::archive_token_of(&disk, &cid));
        }
        let mut rejections: BTreeMap<String, &'static str> = BTreeMap::new();
        let mut added: Vec<String> = Vec::new();
        let mut accepted_cids: Vec<String> = Vec::new();
        let mut issued_tokens: BTreeMap<String, Option<String>> = BTreeMap::new();
        let mut skipped_chosen = false;
        let mut write_bytes: Option<super::file_tx::WriteBytes> = None;
        let mut settings: Option<crate::model::AppSettingsFile> = None;
        if !unique.is_empty() {
            let disk_marks = if !marks_already_checked && self.files.is_some() {
                match super::file_tx::read_marks_file_under_lock(dir) {
                    Ok(dm) => dm,
                    Err(crate::error::CoreError::Decode { ref file, .. }
                        | crate::error::CoreError::UnsupportedSchemaVersion { ref file, .. })
                        if file == "marks.json" =>
                    {
                        return Err("marks_unreadable");
                    }
                    Err(_) => return Err("settings_write_failed"),
                }
            } else {
                None
            };
            let list = disk.archived_candidates.get_or_insert_with(Vec::new);
            for cid in &unique {
                let chosen_on_disk = disk_marks
                    .as_ref()
                    .is_some_and(|mf| mf.marks.iter().any(|m| m.chosen_candidate_id.as_deref() == Some(cid.as_str())));
                let chosen_in_mem = self
                    .marks
                    .iter()
                    .any(|m| m.chosen_candidate_id.as_deref() == Some(cid.as_str()));
                if chosen_on_disk || chosen_in_mem {
                    if chosen_on_disk {
                        skipped_chosen = true;
                    }
                    rejections.insert(cid.clone(), "candidate_chosen");
                    continue;
                }
                if !list.contains(cid) {
                    list.push(cid.clone());
                    added.push(cid.clone());
                }
                accepted_cids.push(cid.clone());
            }
            if list.is_empty() {
                disk.archived_candidates = None;
            }
            for cid in &accepted_cids {
                let tok = super::file_tx::set_archive_token(&mut disk, cid);
                issued_tokens.insert(cid.clone(), Some(tok));
            }
            if !accepted_cids.is_empty() {
                let text = crate::files::atomic::to_json_text("app.json", &disk)
                    .map_err(|_| "settings_write_failed")?;
                write_bytes = Some(super::file_tx::WriteBytes {
                    before: app_before,
                    published: text.into_bytes(),
                });
                settings = Some(disk.clone());
            }
        }
        let mut post_tokens: BTreeMap<String, Option<String>> = BTreeMap::new();
        for mid in render_mark_ids {
            let cid = format!("cards-{mid}");
            post_tokens.insert(mid.clone(), super::file_tx::archive_token_of(&disk, &cid));
        }
        Ok(PreparedLinkArchive {
            rejections,
            write_bytes,
            settings,
            added,
            issued_tokens,
            accepted_cids,
            skipped_chosen,
            pre_tokens,
            post_tokens,
        })
    }

    pub(crate) fn finish_prepared_link_archive(&mut self, prepared: PreparedLinkArchive) {
        for cid in &prepared.accepted_cids {
            self.pending_unarchive.remove(cid);
        }
        if let Some(disk) = prepared.settings {
            if let Some(files_mut) = self.files.as_mut() {
                files_mut.mark_seen("app.json");
            }
            self.apply_loaded_settings(disk, false);
        }
        if !prepared.added.is_empty() {
            let step_tokens: BTreeMap<String, Option<String>> = prepared
                .added
                .iter()
                .map(|id| (id.clone(), prepared.issued_tokens.get(id).cloned().flatten()))
                .collect();
            self.say_key("보관함으로 옮겼어요");
            self.register_field_undo(
                "보관",
                Step::Archive {
                    ids: prepared.added,
                    archive: false,
                    expected_tokens: step_tokens,
                },
            );
            self.after_selection_changed();
        }
    }

    pub fn try_unarchive(&mut self, ids: &[String]) -> crate::error::Result<bool> {
        self.try_unarchive_checked(ids, None)
    }

    pub(crate) fn try_unarchive_checked(
        &mut self,
        ids: &[String],
        expected_tokens: Option<&BTreeMap<String, Option<String>>>,
    ) -> crate::error::Result<bool> {
        if ids.is_empty() {
            return Ok(false);
        }
        let candidates: Vec<String> = ids.to_vec();
        let retired: Vec<(String, Option<String>)> = candidates
            .iter()
            .filter_map(|id| self.pending_unarchive.remove_entry(id.as_str()))
            .collect();
        let mut removed: Vec<String> = Vec::new();
        let mut issued_tokens: BTreeMap<String, Option<String>> = BTreeMap::new();
        let wrote = match self.mutate_settings(|disk| {
            removed.clear();
            issued_tokens.clear();
            let eligible: Vec<String> = candidates
                .iter()
                .filter(|id| match expected_tokens {
                    None => true,
                    Some(expected) => expected
                        .get(*id)
                        .is_some_and(|exp_tok| super::file_tx::archive_token_of(disk, id) == *exp_tok),
                })
                .cloned()
                .collect();
            let Some(list) = disk.archived_candidates.as_mut() else {
                return false;
            };
            for id in &eligible {
                if list.contains(id) {
                    list.retain(|x| x != id);
                    removed.push(id.clone());
                }
            }
            if list.is_empty() {
                disk.archived_candidates = None;
            }
            for id in &removed {
                let tok = super::file_tx::set_archive_token(disk, id);
                issued_tokens.insert(id.clone(), Some(tok));
            }
            !removed.is_empty()
        }) {
            Ok(w) => w,
            Err(e) => {
                for (id, tok) in retired {
                    self.pending_unarchive.insert(id, tok);
                }
                return Err(e);
            }
        };
        for (id, tok) in retired {
            if !removed.iter().any(|x| x == &id) {
                self.pending_unarchive.insert(id, tok);
            }
        }
        if wrote && !removed.is_empty() {
            let step_tokens: BTreeMap<String, Option<String>> = removed
                .iter()
                .map(|id| (id.clone(), issued_tokens.get(id).cloned().flatten()))
                .collect();
            self.say_key("보관함에서 꺼냈어요");
            self.register_field_undo(
                "보관",
                Step::Archive {
                    ids: removed,
                    archive: true,
                    expected_tokens: step_tokens,
                },
            );
            self.after_selection_changed();
            return Ok(true);
        }
        Ok(false)
    }

    pub fn unarchive(&mut self, ids: &[String]) {
        let _ = self.try_unarchive(ids);
    }

    // MARK: 처리 카드

    /// Every card of a marker, in the engine's order.
    pub fn cards(&self, m: &Mark) -> Vec<ChainCard> {
        cards_for(m)
    }

    /// Change one card. `render` false while a slider is being dragged. 음정/박자's move is kept in the engine's
    /// range: `cents` ±200, `shift_ms` ±120 (to 0.1).
    pub fn set_card(&mut self, mark_id: &str, kind: CardKind, change: &CardChange, render: bool) {
        if id_counts(&self.marks).get(mark_id) != Some(&1) {
            return;
        }
        let Some(m) = self.mark(mark_id).cloned() else { return };
        let epoch_before = self.mark_external_epoch(mark_id);
        let mut chain = cards_for(&m);
        let Some(i) = chain.iter().position(|c| c.kind == kind.raw()) else { return };
        if let Some(on) = change.on {
            chain[i].on = on;
        }
        if let Some(a) = change.amount.filter(|a| a.is_finite()) {
            chain[i].amount = (a.clamp(0.0, 1.0) * 100.0).round() / 100.0;
        }
        if let Some(c) = change.cents.filter(|c| c.is_finite()) {
            chain[i].cents = Some((c.clamp(-200.0, 200.0) * 10.0).round() / 10.0);
        }
        if let Some(s) = change.shift_ms.filter(|s| s.is_finite()) {
            chain[i].shift_ms = Some((s.clamp(-120.0, 120.0) * 10.0).round() / 10.0);
        }
        if let Some(f) = change.formant {
            chain[i].formant = Some(f);
        }
        let next_chain = chain.clone();
        self.update_mark(mark_id, |m| m.chain = Some(chain));
        let accepted = self.mark_external_epoch(mark_id) == epoch_before
            && id_counts(&self.marks).get(mark_id) == Some(&1)
            && self.mark(mark_id).is_some_and(|updated| updated.chain.as_deref() == Some(next_chain.as_slice()));
        if !accepted {
            return;
        }
        if m.chosen_candidate_id.as_deref() == Some(&format!("cards-{mark_id}")) {
            self.stale_chosen_marks.insert(mark_id.to_string());
        }
        self.strength_baselines.remove(mark_id);
        if render {
            self.schedule_render(mark_id);
        }
    }

    /// 처음대로: back to the defaults for this spot.
    pub fn reset_cards(&mut self, mark_id: &str) {
        self.set_mark_chain(mark_id, None, "이펙트 초기화");
    }

    pub(crate) fn set_mark_chain(&mut self, mark_id: &str, chain: Option<Vec<ChainCard>>, name: &'static str) {
        self.set_mark_chain_checked(mark_id, chain, name, None);
    }

    fn set_mark_chain_checked(
        &mut self,
        mark_id: &str,
        chain: Option<Vec<ChainCard>>,
        name: &'static str,
        expected: Option<(Option<&[ChainCard]>, u64)>,
    ) {
        let (cur, epoch_before) = if let Some((exp_chain, exp_epoch)) = expected {
            let Some(m) = self.can_replay_mark(mark_id, exp_epoch) else { return };
            if m.chain.as_deref() != exp_chain {
                return;
            }
            (m, exp_epoch)
        } else {
            if id_counts(&self.marks).get(mark_id) != Some(&1) {
                return;
            }
            let Some(m) = self.mark(mark_id).cloned() else { return };
            (m, self.mark_external_epoch(mark_id))
        };
        if cur.chain == chain {
            return;
        }
        let next_chain = chain.clone();
        self.update_mark(mark_id, |m| m.chain = chain);
        let accepted = self.mark_external_epoch(mark_id) == epoch_before
            && id_counts(&self.marks).get(mark_id) == Some(&1)
            && self.mark(mark_id).is_some_and(|updated| updated.chain == next_chain);
        if !accepted {
            return;
        }
        if cur.chosen_candidate_id.as_deref() == Some(&format!("cards-{mark_id}")) {
            self.stale_chosen_marks.insert(mark_id.to_string());
        }
        self.strength_baselines.remove(mark_id);
        self.schedule_render(mark_id);
        self.register_field_undo(
            name,
            Step::Chain {
                id: mark_id.to_string(),
                chain: cur.chain,
                expected_chain: next_chain,
                expected_epoch: epoch_before,
            },
        );
    }

    /// 대역 지우기 (a band comes onto a marker only with it: a box on the spectrogram, then M).
    pub fn clear_band(&mut self, id: &str, deck: &mut dyn Deck) {
        self.set_mark_band(id, None, None, "대역 지우기", Some(Text::key("대역 지움")), None);
        self.apply_band(deck);
    }

    fn set_mark_band(
        &mut self,
        id: &str,
        fmin: Option<f64>,
        fmax: Option<f64>,
        name: &'static str,
        toast: Option<Text>,
        expected: Option<(Option<f64>, Option<f64>, u64)>,
    ) {
        let (cur, epoch_before) = if let Some((exp_fmin, exp_fmax, exp_epoch)) = expected {
            let Some(m) = self.can_replay_mark(id, exp_epoch) else { return };
            if m.fmin != exp_fmin || m.fmax != exp_fmax {
                return;
            }
            (m, exp_epoch)
        } else {
            if id_counts(&self.marks).get(id) != Some(&1) {
                return;
            }
            let Some(m) = self.mark(id).cloned() else { return };
            (m, self.mark_external_epoch(id))
        };
        if cur.fmin == fmin && cur.fmax == fmax {
            return;
        }
        self.update_mark(id, |m| {
            m.fmin = fmin;
            m.fmax = fmax;
        });
        let accepted = self.mark_external_epoch(id) == epoch_before
            && id_counts(&self.marks).get(id) == Some(&1)
            && self.mark(id).is_some_and(|updated| updated.fmin == fmin && updated.fmax == fmax);
        if !accepted {
            return;
        }
        if let Some(t) = toast {
            self.say(t);
        }
        // the effects fix was made for the band: make it again for the whole range
        if let Some(m) = self.mark(id).cloned() {
            if (self.card_candidate(id).is_some() || m.chain.is_some()) && cards_for(&m).iter().any(ChainCard::is_active) {
                self.schedule_render(id);
            }
        }
        let back = if cur.fmin.is_some() { Text::key("대역 복원됨") } else { Text::key("대역 지움") };
        self.register_field_undo(
            name,
            Step::Band {
                id: id.to_string(),
                fmin: cur.fmin,
                fmax: cur.fmax,
                toast: Some(back),
                expected_fmin: fmin,
                expected_fmax: fmax,
                expected_epoch: epoch_before,
            },
        );
    }

    // MARK: rendering a marker's cards

    /// A card render is asked for (the Mac app waits 0.3 s for more changes; here the caller takes it with
    /// `take_engine_requests`, which starts what is waiting).
    pub fn schedule_render(&mut self, mark_id: &str) {
        self.schedule_render_inner(mark_id, true);
    }

    pub(crate) fn schedule_render_with_archive_token(&mut self, mark_id: &str, archive_token: Option<String>) {
        if !self.scheduled_renders.iter().any(|m| m == mark_id) {
            self.scheduled_renders.push(mark_id.to_string());
        }
        self.requested_renders.insert(mark_id.to_string(), self.mark(mark_id).cloned());
        self.queued_archive_tokens.insert(mark_id.to_string(), archive_token.clone());
        if !self.marks_unreadable && id_counts(&self.marks_on_disk).get(mark_id) == Some(&1) {
            if let (Some(m), Some(d)) = (
                self.mark(mark_id),
                self.marks_on_disk.iter().find(|d| d.id == mark_id),
            ) {
                if same_render_input(d, m) {
                    self.committed_renders.insert(mark_id.to_string(), (Some(d.clone()), archive_token));
                }
            }
        }
    }

    fn schedule_render_inner(&mut self, mark_id: &str, capture_fresh: bool) {
        if !self.scheduled_renders.iter().any(|m| m == mark_id) {
            self.scheduled_renders.push(mark_id.to_string());
        }
        if capture_fresh || !self.requested_renders.contains_key(mark_id) {
            self.requested_renders.insert(mark_id.to_string(), self.mark(mark_id).cloned());
        }
        let tok = if capture_fresh || !self.queued_archive_tokens.contains_key(mark_id) {
            let t = self.current_archive_token(&format!("cards-{mark_id}"));
            self.queued_archive_tokens.insert(mark_id.to_string(), t.clone());
            t
        } else {
            self.queued_archive_tokens.get(mark_id).cloned().flatten()
        };
        if !self.marks_unreadable && id_counts(&self.marks_on_disk).get(mark_id) == Some(&1) {
            if let (Some(m), Some(d)) = (
                self.mark(mark_id),
                self.marks_on_disk.iter().find(|d| d.id == mark_id),
            ) {
                if same_render_input(d, m) {
                    self.committed_renders.insert(mark_id.to_string(), (Some(d.clone()), tok));
                }
            }
        }
    }

    /// Starts every render asked for that can start (one at a time) and returns the engine commands to run:
    /// `render <project> <mark> --expect-mark <json>` and `checkup <project>`.
    pub fn take_engine_requests(&mut self) -> Vec<EngineRequest> {
        while !self.scheduled_renders.is_empty() {
            let id = self.scheduled_renders.remove(0);
            self.start_render(&id);
        }
        std::mem::take(&mut self.engine_requests)
    }

    fn drop_render_tracking(&mut self, mark_id: &str) {
        self.committed_renders.remove(mark_id);
        self.requested_renders.remove(mark_id);
        self.queued_archive_tokens.remove(mark_id);
        self.undispatched_link_renders.remove(mark_id);
    }

    fn start_render(&mut self, mark_id: &str) {
        let Some(m) = self.mark(mark_id).cloned() else {
            self.drop_render_tracking(mark_id);
            return;
        };
        if self.rendering_mark_id.is_some() {
            if !self.render_again.iter().any(|x| x == mark_id) {
                self.render_again.push(mark_id.to_string());
            }
            return;
        }
        let expected_snap = self
            .requested_renders
            .get(mark_id)
            .cloned()
            .flatten()
            .or_else(|| self.committed_renders.get(mark_id).and_then(|(m, _)| m.clone()));
        if id_counts(&self.marks).get(mark_id) != Some(&1) {
            self.drop_render_tracking(mark_id);
            return;
        }
        if !self.has_unsaved_marks()
            && expected_snap.as_ref().is_some_and(|exp| !same_render_input(&m, exp))
        {
            self.drop_render_tracking(mark_id);
            return;
        }
        // with every card off the engine removes the card sound (nothing to make)
        if !cards_for(&m).iter().any(ChainCard::is_active) && self.card_candidate(mark_id).is_none() {
            if !self.marks_unreadable
                && self
                    .marks_on_disk
                    .iter()
                    .find(|d| d.id == mark_id)
                    .is_none_or(|d| same_render_input(d, &m))
            {
                self.drop_render_tracking(mark_id);
            }
            self.say_key("켜진 이펙트가 없어요");
            return;
        }
        // the engine reads the cards from marks.json: with saving stopped, made once it saves again
        let captured_tok = self
            .queued_archive_tokens
            .get(mark_id)
            .cloned()
            .or_else(|| self.committed_renders.get(mark_id).map(|(_, t)| t.clone()))
            .unwrap_or_else(|| self.current_archive_token(&format!("cards-{mark_id}")));
        self.starting_render_id = Some(mark_id.to_string());
        self.queued_archive_tokens.insert(mark_id.to_string(), captured_tok.clone());
        let written = self.marks_written();
        self.starting_render_id = None;
        if !written {
            self.queued_archive_tokens.entry(mark_id.to_string()).or_insert(captured_tok);
            self.render_after_stop.insert(mark_id.to_string());
            return;
        }
        let Some(m_now) = self.mark(mark_id).cloned() else {
            self.drop_render_tracking(mark_id);
            return;
        };
        if id_counts(&self.marks).get(mark_id) != Some(&1) || !same_render_input(&m_now, &m) {
            self.drop_render_tracking(mark_id);
            return;
        }
        if !cards_for(&m_now).iter().any(ChainCard::is_active) && self.card_candidate(mark_id).is_none() {
            self.drop_render_tracking(mark_id);
            self.say_key("켜진 이펙트가 없어요");
            return;
        }
        let Some(root) = self.root.clone() else { return };
        self.committed_renders.remove(mark_id);
        self.requested_renders.remove(mark_id);
        self.queued_archive_tokens.remove(mark_id);
        self.undispatched_link_renders.remove(mark_id);
        self.rendering_archive_token = Some(captured_tok);
        self.rendering_mark_id = Some(mark_id.to_string());
        self.rendering_generation = Some(self.render_generation.get(mark_id).copied().unwrap_or(0));
        self.say_key("이펙트 수정본 만드는 중…");
        self.engine_requests.push(EngineRequest::Render {
            mark_id: mark_id.to_string(),
            args: vec![
                "render".into(),
                root.to_string_lossy().into_owned(),
                mark_id.to_string(),
                "--expect-mark".into(),
                render_expectation_json(&m_now),
            ],
        });
    }

    /// Renders that waited for marks.json to save again.
    pub(crate) fn render_waiting(&mut self) {
        for id in std::mem::take(&mut self.render_after_stop) {
            self.schedule_render_inner(&id, false);
        }
    }

    /// The marker a card render is being made for.
    pub fn rendering_mark_id(&self) -> Option<&str> {
        self.rendering_mark_id.as_deref()
    }

    pub fn has_pending_renders(&self) -> bool {
        self.rendering_mark_id.is_some()
            || !self.render_again.is_empty()
            || !self.scheduled_renders.is_empty()
            || !self.render_after_stop.is_empty()
            || self.engine_requests.iter().any(|r| matches!(r, EngineRequest::Render { .. }))
    }

    pub(crate) fn record_committed_pending_renders(&mut self) {
        let mut live: BTreeSet<String> = BTreeSet::new();
        for id in self
            .render_again
            .iter()
            .map(String::as_str)
            .chain(self.scheduled_renders.iter().map(String::as_str))
            .chain(self.render_after_stop.iter().map(String::as_str))
            .chain(self.starting_render_id.as_deref())
        {
            live.insert(id.to_string());
        }
        if !self.marks_unreadable {
            let disk_counts = id_counts(&self.marks_on_disk);
            for id in &live {
                if disk_counts.get(id.as_str()) != Some(&1) {
                    continue;
                }
                if let (Some(m), Some(d)) = (
                    self.mark(id),
                    self.marks_on_disk.iter().find(|d| d.id == *id),
                ) {
                    let matches_req = self
                        .requested_renders
                        .get(id)
                        .and_then(Option::as_ref)
                        .is_none_or(|req| same_render_input(d, req));
                    if same_render_input(d, m) && matches_req {
                        let tok = self
                            .queued_archive_tokens
                            .get(id)
                            .cloned()
                            .or_else(|| self.committed_renders.get(id).map(|(_, t)| t.clone()))
                            .unwrap_or_else(|| self.current_archive_token(&format!("cards-{id}")));
                        self.committed_renders.insert(id.clone(), (Some(d.clone()), tok));
                    }
                }
            }
        }
        self.committed_renders.retain(|id, _| live.contains(id));
        self.requested_renders.retain(|id, _| live.contains(id));
        self.queued_archive_tokens.retain(|id, _| live.contains(id));
    }

    pub(crate) fn queued_render_count(&self) -> usize {
        let mut live = BTreeSet::new();
        for id in self
            .engine_requests
            .iter()
            .filter_map(|r| match r {
                EngineRequest::Render { mark_id, .. } => Some(mark_id.as_str()),
                _ => None,
            })
            .chain(self.render_again.iter().map(String::as_str))
            .chain(self.scheduled_renders.iter().map(String::as_str))
            .chain(self.render_after_stop.iter().map(String::as_str))
        {
            if self.marks_unreadable || self.marks.iter().any(|m| m.id == id) {
                live.insert(id);
            }
        }
        live.len()
    }

    fn drain_queued_render_ids(&mut self) -> Vec<String> {
        let mut out = Vec::new();
        let mut kept_requests = Vec::new();
        let mut unreserved = Vec::new();
        for req in std::mem::take(&mut self.engine_requests) {
            match req {
                EngineRequest::Render { mark_id, .. } => {
                    if let Some(tok) = self.rendering_archive_token.take() {
                        self.queued_archive_tokens.entry(mark_id.clone()).or_insert(tok);
                    }
                    unreserved.push(mark_id);
                }
                other => kept_requests.push(other),
            }
        }
        self.engine_requests = kept_requests;
        for id in unreserved
            .into_iter()
            .chain(std::mem::take(&mut self.render_again))
            .chain(std::mem::take(&mut self.scheduled_renders))
            .chain(std::mem::take(&mut self.render_after_stop))
        {
            if (self.marks_unreadable || self.marks.iter().any(|m| m.id == id)) && !out.iter().any(|x| x == &id) {
                out.push(id);
            }
        }
        out
    }

    /// Takes queued/scheduled/deferred render mark IDs still present in memory (or unresolved while corrupt), deduplicated in order.
    pub(crate) fn take_pending_render_queue(&mut self) -> Vec<(String, Option<Mark>, Option<String>)> {
        let ids = self.drain_queued_render_ids();
        let committed = std::mem::take(&mut self.committed_renders);
        let requested = std::mem::take(&mut self.requested_renders);
        let mut tokens = std::mem::take(&mut self.queued_archive_tokens);
        ids.into_iter()
            .map(|id| {
                let snap = committed
                    .get(&id)
                    .and_then(|(m, _)| m.clone())
                    .or_else(|| requested.get(&id).cloned().flatten())
                    .or_else(|| self.marks_on_disk.iter().find(|d| d.id == id).cloned());
                let tok = tokens
                    .remove(&id)
                    .or_else(|| committed.get(&id).map(|(_, t)| t.clone()))
                    .unwrap_or_else(|| self.current_archive_token(&format!("cards-{id}")));
                (id, snap, tok)
            })
            .collect()
    }

    /// Takes queued/scheduled/deferred renders that have an already-committed disk snapshot (or remain unresolved while corrupt),
    /// using only each committed snapshot's paired archive token so discarded drafts never transfer tokens.
    pub(crate) fn take_committed_pending_render_queue(&mut self) -> Vec<(String, Option<Mark>, Option<String>)> {
        let ids = self.drain_queued_render_ids();
        let mut committed = std::mem::take(&mut self.committed_renders);
        self.requested_renders.clear();
        self.queued_archive_tokens.clear();
        let is_committed = |id: &str, snap: &Option<Mark>| match snap {
            None => self.marks_unreadable,
            Some(s) => self
                .marks_on_disk
                .iter()
                .any(|d| d.id == id && same_render_input(d, s)),
        };
        let mut out: Vec<(String, Option<Mark>, Option<String>)> = Vec::new();
        for id in ids {
            if let Some((snap, tok)) = committed.remove(&id) {
                if is_committed(&id, &snap) && !out.iter().any(|(x, _, _)| x == &id) {
                    out.push((id, snap, tok));
                }
            }
        }
        for (id, (snap, tok)) in committed {
            if is_committed(&id, &snap) && !out.iter().any(|(x, _, _)| x == &id) {
                out.push((id, snap, tok));
            }
        }
        out
    }

    /// Re-adopts detached render state when the same project is reopened before its queue drains.
    pub(crate) fn adopt_detached_renders(
        &mut self,
        active_mark: Option<String>,
        pending: Vec<(String, Option<Mark>, Option<String>)>,
    ) {
        if let Some(id) = active_mark {
            self.rendering_generation = Some(self.render_generation.get(&id).copied().unwrap_or(0));
            self.rendering_mark_id = Some(id);
        }
        for (id, expected_snap, tok) in pending {
            if self.marks_unreadable {
                let snap = expected_snap.or_else(|| self.marks_on_disk.iter().find(|d| d.id == id).cloned());
                self.requested_renders.insert(id.clone(), snap.clone());
                self.committed_renders.insert(id.clone(), (snap, tok.clone()));
                self.queued_archive_tokens.insert(id.clone(), tok);
                self.render_after_stop.insert(id);
                continue;
            }
            if id_counts(&self.marks).get(id.as_str()) != Some(&1) {
                continue;
            }
            let Some(cur) = self.mark(&id).cloned() else {
                continue;
            };
            if expected_snap.as_ref().is_some_and(|exp| !same_render_input(&cur, exp)) {
                continue;
            }
            self.requested_renders.insert(id.clone(), Some(cur.clone()));
            self.queued_archive_tokens.insert(id.clone(), tok.clone());
            if let Some(d) = self.marks_on_disk.iter().find(|d| d.id == id) {
                if same_render_input(d, &cur) {
                    self.committed_renders.insert(id.clone(), (Some(d.clone()), tok));
                }
            }
            if self.rendering_mark_id.is_some() {
                if !self.render_again.iter().any(|x| x == &id) {
                    self.render_again.push(id);
                }
            } else if !self.scheduled_renders.iter().any(|x| x == &id) {
                self.scheduled_renders.push(id);
            }
        }
    }

    /// A card render is over: what came of it, the new sound when the original is heard at that marker, then
    /// the next render waiting. `output` is what the engine wrote.
    pub fn render_finished(&mut self, mark_id: &str, ok: bool, output: &str, deck: &mut dyn Deck) {
        let expected_gen = self.rendering_generation.take();
        self.rendering_mark_id = None;
        if self.files.is_none() && ok {
            self.archived.remove(&format!("cards-{mark_id}"));
        }
        if expected_gen.is_some_and(|g| g != self.render_generation.get(mark_id).copied().unwrap_or(0)) {
            while self.rendering_mark_id.is_none() && !self.render_again.is_empty() {
                let next = self.render_again.remove(0);
                self.start_render(&next);
            }
            return;
        }
        if ok && output.contains("모두 꺼서") {
            self.stale_chosen_marks.remove(mark_id);
            self.note_non_drag_mark_mutation(mark_id);
            self.reload("candidates.json", deck);
            self.retry_pending_unarchives();
            self.say_key("이펙트를 모두 꺼서 이펙트 수정본을 지웠어요");
        } else if ok {
            self.stale_chosen_marks.remove(mark_id);
            self.note_non_drag_mark_mutation(mark_id);
            self.reload("candidates.json", deck);
            self.retry_pending_unarchives();
            if let Some(c) = self.card_candidate(mark_id).cloned() {
                let here = self.selected_mark_id.as_deref() == Some(mark_id);
                let marker = self.mark(mark_id).cloned();
                if let (false, Some(m), Some(n)) = (here, marker, self.number_of(&c)) {
                    let k = self.number_of_mark(&m) as i64;
                    self.say(Text::with("마커 %lld의 이펙트 수정본 완성 (%lld번)", vec![Arg::Int(k), Arg::Int(n)]));
                } else if let Some(k) = self.key_of(&c) {
                    self.say(Text::with("이펙트 수정본 완성 (%lld번)", vec![Arg::Int(k)]));
                    // hearing the original at this spot: switch to the new sound
                    if self.active_slot == 0 {
                        if let Some(s) = self.play_slot_of(&c) {
                            if self.loaded.contains(&s) {
                                self.set_active(s, deck);
                            } else {
                                self.auto_listen = Some(super::AutoListen { slot: s, mark_id: Some(mark_id.to_string()), candidate_id: c.id.clone(), removed: false, autoplay: false });
                            }
                        }
                    }
                } else if let (true, Some(n)) = (here, self.number_of(&c)) {
                    self.say(Text::with("이펙트 수정본 완성 (%lld번, 숫자 키 없음: 줄을 눌러 들어요)", vec![Arg::Int(n)]));
                } else {
                    self.say_key("이펙트 수정본 완성 (숫자 키 없음: 줄을 눌러 들어요)");
                }
            }
        } else {
            let last = output.lines().rev().map(str::trim).find(|l| !l.is_empty()).unwrap_or("").to_string();
            self.say(Text::Concat(vec![Text::key("만들지 못했어요: "), Text::plain(last)]));
        }
        // the next one waiting; one that cannot start does not hold up the rest
        while self.rendering_mark_id.is_none() && !self.render_again.is_empty() {
            let next = self.render_again.remove(0);
            self.start_render(&next);
        }
    }

    // MARK: 곡 전체 점검

    /// Findings still to look at: not dismissed, and (for short places) not already marked.
    pub fn shown_findings(&self) -> Vec<&Finding> {
        let Some(c) = &self.checkup else { return Vec::new() };
        c.findings
            .iter()
            .filter(|f| {
                if self.dismissed_findings.contains(&f.id) {
                    return false;
                }
                match (f.is_place(), f.start, f.end) {
                    (true, Some(s), Some(e)) if e - s < 5.0 => !self.marks.iter().any(|m| m.start - 0.05 <= e && s <= m.end + 0.05),
                    _ => true,
                }
            })
            .collect()
    }

    pub fn checking_up(&self) -> bool {
        self.checking_up
    }

    /// 곡 점검: asks for the engine's `checkup`.
    pub fn run_checkup(&mut self) {
        if self.checking_up {
            return;
        }
        let Some(root) = self.root.clone() else { return };
        self.checking_up = true;
        self.say_key("곡 전체 점검 중…");
        self.engine_requests.push(EngineRequest::Checkup { args: vec!["checkup".into(), root.to_string_lossy().into_owned()] });
    }

    /// The checkup ended (`cancelled` when the person stopped it).
    pub fn checkup_finished(&mut self, ok: bool, cancelled: bool, output: &str, deck: &mut dyn Deck) {
        self.checking_up = false;
        self.reload("checkup.json", deck);
        if cancelled {
            self.say_key("곡 점검을 취소했어요");
        } else if ok {
            let n = self.shown_findings().len();
            if n > 0 {
                self.say(Text::with("확인할 곳 %lld개를 찾았어요. 들어 보고 정하세요", vec![Arg::Int(n as i64)]));
            } else {
                self.say_key("찾은 문제가 없어요");
            }
        } else {
            let last = output.lines().rev().map(str::trim).find(|l| !l.is_empty()).unwrap_or("");
            self.say(if last.is_empty() { Text::key("점검 실패") } else { Text::plain(last) });
        }
    }

    pub fn analyzing_beats(&self) -> bool {
        self.analyzing_beats
    }

    /// 박자·마디 분석: asks for the engine's `beats` command (`tempo.json`).
    pub fn analyze_beats(&mut self, force: bool) -> bool {
        if self.analyzing_beats {
            return false;
        }
        let Some(root) = self.root.clone() else { return false };
        self.analyzing_beats = true;
        self.say_key("박자·마디 분석 중…");
        let mut args = vec!["beats".into(), root.to_string_lossy().into_owned()];
        if force {
            args.push("--force".into());
        }
        self.engine_requests.push(EngineRequest::Beats { args });
        true
    }

    /// Beat/bar analysis ended (`cancelled` when the person stopped it).
    pub fn beats_finished(&mut self, ok: bool, cancelled: bool, output: &str, deck: &mut dyn Deck) {
        self.analyzing_beats = false;
        self.reload("tempo.json", deck);
        if cancelled {
            self.say_key("박자 분석을 취소했어요");
        } else if ok {
            if let Some(bpm) = self.tempo.as_ref().and_then(|t| t.bpm) {
                let bars = self.tempo.as_ref().and_then(|t| t.bars.as_ref()).map_or(0, Vec::len);
                self.say(Text::with(
                    "박자 분석: %.0f BPM, 마디 %d개",
                    vec![Arg::Float(bpm), Arg::Int(bars as i64)],
                ));
            } else {
                self.say_key("박자를 찾지 못했어요");
            }
        } else {
            let last = output.lines().rev().map(str::trim).find(|l| !l.is_empty()).unwrap_or("");
            self.say(if last.is_empty() { Text::key("박자를 분석하지 못했어요") } else { Text::plain(last) });
        }
    }

    /// Accept a finding: it becomes an ordinary mark with the finding's band and cards, opened, and its cards are
    /// rendered. A finding that proposes no cards starts with all of them off. `note` is the memo (the shell
    /// passes the finding's title in its language; none: the title in Korean).
    pub fn accept_finding(&mut self, finding_id: &str, note: Option<&str>, deck: &mut dyn Deck) -> Option<String> {
        let f = self.checkup.as_ref()?.findings.iter().find(|f| f.id == finding_id)?.clone();
        if !f.is_place() {
            return None;
        }
        let (s, e) = (f.start?, f.end?);
        let keep = f.keep.clone().filter(|k| !k.is_empty()).unwrap_or_else(|| vec!["melody".into(), "timing".into()]);
        let mut m = blank_mark(&new_mark_id(), round_to(s, 4), round_to(s.max(e), 4), f.kind);
        m.note = note.map(str::to_string).unwrap_or_else(|| self.file_words(&text::finding_title(&f)));
        m.keep = keep;
        m.anchor = self.anchor_for(s);
        if let (Some(lo), Some(hi)) = (f.fmin, f.fmax) {
            if hi > lo {
                m.fmin = Some(lo);
                m.fmax = Some(hi);
            }
        }
        if let (Some(p), Some(part)) = (f.pitch, f.pitch_part.clone()) {
            m.pitch = Some(p);
            // a guess from the mix has no stem to fix on (and no card): it stays a whole-song mark
            if f.from_mix != Some(true) && self.fixable_stems().contains(&part) {
                m.stem = Some(part.clone());
            }
            m.pitch_part = Some(part);
        }
        let proposed = f.chain.clone().unwrap_or_default();
        let chain: Vec<ChainCard> = CardKind::ALL
            .iter()
            .map(|k| proposed.iter().find(|c| c.kind == k.raw()).cloned().unwrap_or_else(|| missing_card(*k)))
            .collect();
        if super::easy::is_single_non_pitch_chain(&chain) {
            self.strength_baselines.insert(
                m.id.clone(),
                super::StrengthBaseline {
                    base_amount: MarkAmount::Normal,
                    chain: chain.clone(),
                    harmonics: m.harmonics.clone(),
                    stem: m.stem.clone(),
                },
            );
        }
        m.chain = Some(chain);
        self.marks.push(m.clone());
        self.sort_marks_stable();
        self.save_marks();
        self.select_mark(Some(&m.id), deck);
        if m.chain.as_ref().is_some_and(|c| c.iter().any(ChainCard::is_active)) {
            self.schedule_render(&m.id);
        }
        let d = self.describe(&m);
        self.say(Text::with("마커 추가됨: %@", vec![Arg::Text(d)]));
        Some(m.id)
    }

    pub fn try_dismiss_finding(&mut self, id: &str) -> crate::error::Result<bool> {
        self.set_finding_dismissed(id, true, "점검 항목 제외")
    }

    pub fn dismiss_finding(&mut self, id: &str) {
        let _ = self.try_dismiss_finding(id);
    }

    pub fn try_show_finding_again(&mut self, id: &str) -> crate::error::Result<bool> {
        self.set_finding_dismissed(id, false, "점검 항목 제외")
    }

    pub fn show_finding_again(&mut self, id: &str) {
        let _ = self.try_show_finding_again(id);
    }

    fn set_finding_dismissed(&mut self, id: &str, dismissed: bool, name: &'static str) -> crate::error::Result<bool> {
        let mut changed = false;
        let wrote = self.mutate_settings(|disk| {
            changed = false;
            if dismissed {
                let list = disk.dismissed_findings.get_or_insert_with(Vec::new);
                if !list.iter().any(|x| x == id) {
                    list.push(id.to_string());
                    changed = true;
                }
            } else if let Some(list) = disk.dismissed_findings.as_mut() {
                let before = list.len();
                list.retain(|x| x != id);
                changed = list.len() != before;
                if list.is_empty() {
                    disk.dismissed_findings = None;
                }
            }
            changed
        })?;
        if !wrote || !changed {
            return Ok(false);
        }
        self.say_key(if dismissed { "목록에서 제외함" } else { "점검 항목을 다시 표시해요" });
        self.register_field_undo(name, Step::FindingDismissed { id: id.to_string(), dismissed: !dismissed });
        Ok(true)
    }

    pub fn try_reset_dismissed_findings(&mut self) -> crate::error::Result<bool> {
        let to_clear = self.dismissed_findings.clone();
        let mut actually_removed = BTreeSet::new();
        let wrote = self.mutate_settings(|disk| {
            actually_removed.clear();
            let Some(list) = disk.dismissed_findings.as_mut() else {
                return false;
            };
            if to_clear.is_empty() {
                return false;
            }
            let before: BTreeSet<String> = list.iter().cloned().collect();
            list.retain(|x| !to_clear.contains(x));
            for id in before {
                if !list.contains(&id) {
                    actually_removed.insert(id);
                }
            }
            if list.is_empty() {
                disk.dismissed_findings = None;
            }
            !actually_removed.is_empty()
        })?;
        if !wrote || actually_removed.is_empty() {
            return Ok(false);
        }
        self.say_key("제외했던 점검 항목을 다시 보여줘요");
        self.register_field_undo("제외한 항목 다시 보기", Step::FindingsDelta { ids: actually_removed, dismissed: true });
        Ok(true)
    }

    pub fn reset_dismissed_findings(&mut self) {
        let _ = self.try_reset_dismissed_findings();
    }

    fn apply_dismissed_findings_delta(&mut self, ids: BTreeSet<String>, dismissed: bool, name: &'static str) -> crate::error::Result<bool> {
        if ids.is_empty() {
            return Ok(false);
        }
        let mut changed = BTreeSet::new();
        let wrote = self.mutate_settings(|disk| {
            changed.clear();
            if dismissed {
                let list = disk.dismissed_findings.get_or_insert_with(Vec::new);
                for id in &ids {
                    if !list.iter().any(|x| x == id) {
                        list.push(id.clone());
                        changed.insert(id.clone());
                    }
                }
            } else if let Some(list) = disk.dismissed_findings.as_mut() {
                for id in &ids {
                    let before = list.len();
                    list.retain(|x| x != id);
                    if list.len() != before {
                        changed.insert(id.clone());
                    }
                }
                if list.is_empty() {
                    disk.dismissed_findings = None;
                }
            }
            !changed.is_empty()
        })?;
        if !wrote || changed.is_empty() {
            return Ok(false);
        }
        if ids.len() == 1 {
            self.say_key(if dismissed { "목록에서 제외함" } else { "점검 항목을 다시 표시해요" });
        } else if !dismissed {
            self.say_key("제외했던 점검 항목을 다시 보여줘요");
        }
        self.register_field_undo(name, Step::FindingsDelta { ids: changed, dismissed: !dismissed });
        Ok(true)
    }

    // MARK: undo and redo

    /// A step that changes a field of a marker (or a setting): Ctrl+Z after it no longer brings a deleted
    /// marker back first.
    pub(crate) fn register_field_undo(&mut self, name: &'static str, step: Step) {
        self.undo.register(name, step);
        if let Some(d) = self.deleted_mark.as_mut() {
            d.command_z = false;
        }
    }

    pub fn can_undo(&self) -> bool {
        self.undo.can_undo()
    }

    pub fn can_redo(&self) -> bool {
        self.undo.can_redo()
    }

    /// Ctrl+Z (propagating disk errors without consuming the entry).
    pub fn try_undo_step(&mut self, deck: &mut dyn Deck) -> crate::error::Result<bool> {
        let Some(e) = self.undo.pop_undo() else { return Ok(false) };
        let saved = e.clone();
        self.undo.mode = Mode::Undoing;
        let res = self.apply_step(e.name, e.step, deck);
        self.undo.mode = Mode::Normal;
        if let Err(err) = res {
            self.undo.restore_popped_undo(saved);
            return Err(err);
        }
        Ok(true)
    }

    pub fn undo_step(&mut self, deck: &mut dyn Deck) -> bool {
        self.try_undo_step(deck).unwrap_or(false)
    }

    /// Ctrl+Y / Ctrl+Shift+Z (propagating disk errors without consuming the entry).
    pub fn try_redo_step(&mut self, deck: &mut dyn Deck) -> crate::error::Result<bool> {
        let Some(e) = self.undo.pop_redo() else { return Ok(false) };
        let saved = e.clone();
        self.undo.mode = Mode::Redoing;
        let res = self.apply_step(e.name, e.step, deck);
        self.undo.mode = Mode::Normal;
        if let Err(err) = res {
            self.undo.restore_popped_redo(saved);
            return Err(err);
        }
        Ok(true)
    }

    pub fn redo_step(&mut self, deck: &mut dyn Deck) -> bool {
        self.try_redo_step(deck).unwrap_or(false)
    }

    pub fn undo_name(&self) -> Option<&'static str> {
        self.undo.undo_name()
    }

    pub fn redo_name(&self) -> Option<&'static str> {
        self.undo.redo_name()
    }

    fn apply_step(&mut self, name: &'static str, step: Step, deck: &mut dyn Deck) -> crate::error::Result<()> {
        match step {
            Step::Timing { id, start, end, expected_start, expected_end, expected_epoch } => {
                self.set_mark_timing_named(&id, start, end, name, Some((expected_start, expected_end, expected_epoch)), deck);
            }
            Step::Kind { id, kind, expected_kind, expected_epoch } => {
                self.restore_kind(&id, kind, name, Some((expected_kind, expected_epoch)));
            }
            Step::Choice { id, status, chosen, toast, expected_status, expected_chosen, expected_epoch } => {
                self.set_mark_choice(&id, &status, chosen, name, toast, Some((&expected_status, expected_chosen.as_deref(), expected_epoch)));
            }
            Step::Band { id, fmin, fmax, toast, expected_fmin, expected_fmax, expected_epoch } => {
                self.set_mark_band(&id, fmin, fmax, name, toast, Some((expected_fmin, expected_fmax, expected_epoch)));
                self.apply_band(deck);
            }
            Step::Chain { id, chain, expected_chain, expected_epoch } => {
                self.set_mark_chain_checked(&id, chain, name, Some((expected_chain.as_deref(), expected_epoch)));
            }
            Step::FindingDismissed { id, dismissed } => {
                self.set_finding_dismissed(&id, dismissed, name)?;
            }
            Step::FindingsDelta { ids, dismissed } => {
                self.apply_dismissed_findings_delta(ids, dismissed, name)?;
            }
            Step::Restore(d) => self.restore_mark(&d, deck),
            Step::RestoreBatch { items, was_open_id, token, pending_renders } => {
                self.restore_batch(&items, was_open_id.as_deref(), token, &pending_renders, deck);
            }
            Step::Delete { snapshot, expected_epoch } => {
                let id = snapshot.id.clone();
                self.delete_marks_internal(&[id], Some(&[(snapshot, expected_epoch)]), deck);
            }
            Step::DeleteBatch { snapshots } => {
                let ids: Vec<String> = snapshots.iter().map(|(m, _)| m.id.clone()).collect();
                self.delete_marks_internal(&ids, Some(&snapshots), deck);
            }
            Step::RemoveAIMarks { snapshots } => self.remove_ai_marks_checked(&snapshots, deck),
            Step::PutBackAIMarks { marks } => self.put_back_ai_marks(marks, deck),
            Step::Archive { ids, archive, expected_tokens } => {
                if archive {
                    self.try_archive_checked(&ids, Some(&expected_tokens))?;
                } else {
                    self.try_unarchive_checked(&ids, Some(&expected_tokens))?;
                }
            }
            Step::EasyMark {
                id,
                kind,
                amount,
                chain,
                note,
                baseline,
                render,
                expected_kind,
                expected_amount,
                expected_chain,
                expected_note,
                expected_epoch,
            } => {
                self.apply_easy_snapshot(
                    &id,
                    kind,
                    amount,
                    chain,
                    note,
                    baseline,
                    render,
                    name,
                    Some((expected_kind, expected_amount, expected_chain, expected_note, expected_epoch)),
                );
            }
        }
        self.sync_deck_if_needed(deck);
        Ok(())
    }
}

/// A new open mark with the defaults of M: 보통, keep melody and timing.
pub(crate) fn blank_mark(id: &str, start: f64, end: f64, kind: MarkKind) -> Mark {
    let now = iso::now();
    Mark {
        id: id.to_string(),
        start,
        end,
        kind,
        note: String::new(),
        amount: MarkAmount::Normal,
        keep: vec!["melody".into(), "timing".into()],
        anchor: None,
        status: "open".into(),
        chosen_candidate_id: None,
        created: now.clone(),
        updated: now,
        requested: None,
        fmin: None,
        fmax: None,
        chain: None,
        stem: None,
        pitch: None,
        pitch_part: None,
        harmonics: None,
        source: None,
        extra: Default::default(),
    }
}
