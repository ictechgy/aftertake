//! Which fixed version is in which player slot, and what `, R and 0-9 play (`AppModel.swift`: `fillSlots`,
//! `setActive`, `toggleAB`, `toggleRemoved`, `pressDigit`, `listen`, `followMark`, the 완성본 and codec slots).
//!
//! Slots 1-9 hold the open marker's fixes by their numbers; slot 10 (the spare) a fix without a key there,
//! one at a time; 11 the 완성본; 12-14 its codec previews. A slot's audio is read by the caller
//! ([`SongApp::take_loads`]) and reported with [`SongApp::slot_loaded`]; what waited for it goes ahead then.

use super::{codec_slot_of, AutoListen, Deck, Heard, SlotLoad, SongApp, SpareListen, CODEC_PRESETS, SPARE};
use crate::audio::{is_codec, reference_of, CODEC_SLOTS, MASTER_SLOT, SLOT_COUNT};
use crate::model::text::{Arg, Text};
use crate::model::{Candidate, CodecFile, CodecVersion, Mark, MasterFile};

impl SongApp {
    // MARK: reading audio into slots

    /// Asks for a slot's audio (`raw`: an engine raw float32 file, mapped as it is).
    pub(crate) fn load_source(&mut self, slot: usize, file: &str, raw: Option<(usize, f64)>) {
        self.loading.insert(slot, file.to_string());
        self.loads.retain(|l| l.slot != slot);
        self.loads.push(SlotLoad { slot, file: file.to_string(), raw });
        if slot == 0 {
            self.say_key("오디오 읽는 중…");
        }
    }

    /// Whether the audio of `file` is still wanted in `slot` (read meanwhile, the slot may have moved on).
    pub fn wants_load(&self, slot: usize, file: &str) -> bool {
        self.loading.get(&slot).is_some_and(|f| f == file)
    }

    /// A slot's audio is in the player now (the caller put it there): it plays from there, and whatever waited
    /// for it goes ahead.
    pub fn slot_loaded(&mut self, slot: usize, file: &str, deck: &mut dyn Deck) {
        if !self.wants_load(slot, file) || !deck.has_audio(slot) {
            return;
        }
        self.loaded_files.insert(slot, file.to_string());
        self.loaded.insert(slot);
        if slot == 0 && self.status == Some(Text::key("오디오 읽는 중…")) {
            self.status = None;
        }
        if slot == SPARE {
            if let Some(id) = self.spare_candidate_id() {
                if self.spare_loading_id.as_deref() == Some(id.as_str()) {
                    self.spare_loading_id = None;
                    if let (Some(w), Some(c)) = (self.spare_listen.take(), self.candidate(&id).cloned()) {
                        let mark_gone = w.mark_id.as_deref().is_some_and(|mid| self.mark(mid).is_none())
                            || (w.mark_id.is_some() && c.mark_id.as_deref().is_some_and(|mid| self.mark(mid).is_none()));
                        if !mark_gone {
                            self.listen(Some(&c), w.mark_id.as_deref(), Some(w.removed), w.focus, deck);
                        }
                    }
                }
            }
        }
        // a waiting switch goes once its fix is in; a difference also needs what it is taken from (the original)
        if let Some(a) = self.auto_listen.clone() {
            if a.slot == slot || slot == reference_of(a.slot) {
                if !self.loaded.contains(&a.slot) || (a.removed && !self.loaded.contains(&reference_of(a.slot))) {
                    return;
                }
                self.auto_listen = None;
                let here = a.mark_id.is_none() || self.selected_mark_id == a.mark_id;
                if here && self.slot_candidate.get(&a.slot) == Some(&a.candidate_id) {
                    self.hearing_removed = a.removed;
                    self.set_active(a.slot, deck);
                    if a.autoplay {
                        self.play_if_stopped(deck);
                    }
                }
            }
        }
    }

    /// A slot whose file did not read. A fix without a key lets its row go back to clickable; a number key keeps
    /// its fix but reads nothing now, so its digit or row reads it again.
    pub fn slot_failed(&mut self, slot: usize, file: &str, deck: &mut dyn Deck) {
        if !self.wants_load(slot, file) {
            return;
        }
        let name = file.rsplit(['/', '\\']).next().unwrap_or(file).to_string();
        self.say(Text::with("오디오를 읽지 못했어요: %@", vec![Arg::Text(Text::plain(name))]));
        if slot == SPARE {
            self.clear_slot(slot, deck);
            return;
        }
        if !(1..=9).contains(&slot) {
            self.loading.remove(&slot);
            return;
        }
        self.loading.remove(&slot);
        if self.auto_listen.as_ref().is_some_and(|a| a.slot == slot) {
            self.auto_listen = None;
        }
    }

    /// A slot reading audio it does not have yet (its row shows a spinner meanwhile).
    pub fn is_reading(&self, slot: usize) -> bool {
        self.loading.contains_key(&slot) && !self.loaded.contains(&slot)
    }

    /// A number key holding a fix with no audio and no read going (its read failed): read it again.
    fn read_again(&mut self, c: &Candidate) {
        let Some(s) = self.play_slot_of(c) else { return };
        if (1..=9).contains(&s) && !self.loaded.contains(&s) && !self.loading.contains_key(&s) {
            self.load_source(s, &c.file, None);
        }
    }

    // MARK: the number keys and the spare slot

    pub fn slot_owner(&self) -> Option<&str> {
        self.slot_owner.as_deref()
    }

    pub(crate) fn spare_candidate_id(&self) -> Option<String> {
        self.slot_candidate.get(&SPARE).cloned()
    }

    /// The fix a slot holds (or is loading): a number key's, or the spare slot's.
    pub fn candidate_in(&self, slot: usize) -> Option<&Candidate> {
        self.slot_candidate.get(&slot).and_then(|id| self.candidate(id))
    }

    /// Slot -> the fix it holds.
    pub fn slot_candidates(&self) -> &std::collections::BTreeMap<usize, String> {
        &self.slot_candidate
    }

    /// Where a fix plays: the number key's slot holding it, or the spare slot while it is there.
    pub fn play_slot_of(&self, c: &Candidate) -> Option<usize> {
        self.slot_candidate.iter().filter(|(s, id)| **s <= SPARE && **id == c.id).map(|(s, _)| *s).min()
    }

    /// Slots 1-9 take fixes 1-9 of `owner` (None: none), changing only the slots whose fix changed; then the
    /// spare slot follows. Called when a marker opens and whenever candidates.json changes.
    pub(crate) fn fill_slots(&mut self, owner: Option<&str>, deck: &mut dyn Deck) {
        self.fill_number_keys(owner, deck);
        self.follow_spare(deck);
    }

    /// The spare slot follows its fix: a new file reloads in place; gone, or now held by a number key too, it
    /// empties, and if it was playing the key takes over once loaded.
    fn follow_spare(&mut self, deck: &mut dyn Deck) {
        if self.files.is_none() {
            return;
        }
        let Some(id) = self.spare_candidate_id() else { return };
        let keyed = (1..=9).find(|s| self.slot_candidate.get(s) == Some(&id));
        match (self.candidate(&id).cloned(), keyed) {
            (Some(c), None) => {
                if self.loading.get(&SPARE) != Some(&c.file) {
                    self.load_source(SPARE, &c.file, None);
                }
            }
            _ => {
                let follow = if self.active_slot == SPARE { keyed } else { None };
                let removed = self.hearing_removed;
                self.clear_slot(SPARE, deck);
                if let Some(s) = follow {
                    self.auto_listen = Some(AutoListen { slot: s, mark_id: None, candidate_id: id, removed, autoplay: false });
                }
            }
        }
    }

    fn fill_number_keys(&mut self, owner: Option<&str>, deck: &mut dyn Deck) {
        self.slot_owner = owner.map(str::to_string);
        if self.files.is_none() {
            return;
        }
        let mut wanted: std::collections::BTreeMap<i64, Candidate> = std::collections::BTreeMap::new();
        if let Some(o) = owner {
            for c in self.candidates.iter().filter(|c| c.mark_id.as_deref() == Some(o)) {
                if let Some(n) = self.number_of(c).filter(|n| (1..=9).contains(n)) {
                    wanted.entry(n).or_insert_with(|| c.clone());
                }
            }
        }
        for slot in 1..=9usize {
            match wanted.get(&(slot as i64)).cloned() {
                Some(c) => {
                    if self.slot_candidate.get(&slot) == Some(&c.id) {
                        // a new render of the same fix: keep playing the previous one until the new audio is in
                        if self.loading.get(&slot) != Some(&c.file) {
                            self.load_source(slot, &c.file, None);
                        }
                    } else {
                        self.vacate(slot, deck); // never play the old audio under a new label
                        self.slot_candidate.insert(slot, c.id.clone());
                        if !self.take_spare(slot, &c, deck) {
                            self.load_source(slot, &c.file, None);
                        }
                    }
                }
                None => {
                    if self.loading.contains_key(&slot) || self.slot_candidate.contains_key(&slot) {
                        self.vacate(slot, deck);
                    }
                }
            }
        }
    }

    /// A fix in the spare slot that now has a number key takes its audio along: what plays goes on from the key,
    /// the same tap and mode. A newer file of it is then read into the key. False when the spare has no audio of it.
    fn take_spare(&mut self, slot: usize, c: &Candidate, deck: &mut dyn Deck) -> bool {
        if self.slot_candidate.get(&SPARE) != Some(&c.id) || !self.loaded.contains(&SPARE) || !deck.has_audio(SPARE) {
            return false;
        }
        let Some(had) = self.loaded_files.get(&SPARE).cloned() else { return false };
        deck.copy_source(SPARE, slot);
        self.loading.insert(slot, had.clone());
        self.loaded_files.insert(slot, had.clone());
        self.loaded.insert(slot);
        if self.active_slot == SPARE && deck.move_active(slot, self.hearing_removed) {
            self.active_slot = slot;
        }
        self.clear_slot(SPARE, deck); // nothing plays from it any more, so nothing switches
        if had != c.file {
            self.load_source(slot, &c.file, None);
        }
        true
    }

    /// Empty a number key's slot for another fix. A fix heard from it moves to the spare slot with its audio and
    /// keeps playing.
    fn vacate(&mut self, slot: usize, deck: &mut dyn Deck) {
        let id = self.slot_candidate.get(&slot).cloned();
        if let Some(id) = id.filter(|id| self.active_slot == slot && self.loaded.contains(&slot) && self.candidates.iter().any(|c| &c.id == id) && deck.has_audio(slot)) {
            self.clear_slot(SPARE, deck);
            deck.copy_source(slot, SPARE);
            self.slot_candidate.insert(SPARE, id);
            if let Some(f) = self.loaded_files.get(&slot).cloned() {
                self.loading.insert(SPARE, f.clone());
                self.loaded_files.insert(SPARE, f);
            }
            self.loaded.insert(SPARE);
            if deck.move_active(SPARE, self.hearing_removed) {
                self.active_slot = SPARE;
            }
        }
        self.clear_slot(slot, deck);
    }

    pub(crate) fn clear_slot(&mut self, slot: usize, deck: &mut dyn Deck) {
        self.loading.remove(&slot);
        self.loaded_files.remove(&slot);
        self.slot_candidate.remove(&slot);
        self.loads.retain(|l| l.slot != slot);
        if slot == SPARE {
            self.spare_loading_id = None;
            self.spare_listen = None;
        }
        if slot == MASTER_SLOT && self.last_heard == Some(Heard::Master) {
            self.last_heard = None;
        }
        if self.codec_partner == Some(slot) {
            self.codec_partner = None;
        }
        // a codec version going away (a new 완성본) leaves its 완성본 playing, not the original
        if self.active_slot == slot {
            let to = if is_codec(slot) && self.loaded.contains(&MASTER_SLOT) { MASTER_SLOT } else { 0 };
            self.set_active(to, deck);
        }
        deck.clear_source(slot);
        self.loaded.remove(&slot);
    }

    /// A fix without a number key here goes into the spare slot (one at a time: the one there before goes).
    fn load_spare(&mut self, c: &Candidate, deck: &mut dyn Deck) {
        if self.files.is_none() || self.spare_candidate_id().as_deref() == Some(c.id.as_str()) {
            return;
        }
        self.clear_slot(SPARE, deck);
        self.slot_candidate.insert(SPARE, c.id.clone());
        self.spare_loading_id = Some(c.id.clone());
        self.load_source(SPARE, &c.file, None);
    }

    // MARK: what is heard

    /// Switch to a slot (0 = original). In 차이 mode a fixed version's slot plays what it took out; going back
    /// to the original ends it.
    pub fn set_active(&mut self, slot: usize, deck: &mut dyn Deck) {
        // a newer choice: a fix still loading does not take over when it is in
        self.spare_listen = None;
        self.auto_listen = None;
        if slot >= SLOT_COUNT {
            return;
        }
        if slot != 0 && !self.loaded.contains(&slot) {
            let t = if slot == MASTER_SLOT {
                Text::key("완성본이 아직 없어요")
            } else if is_codec(slot) {
                Text::key("코덱 미리듣기를 읽는 중이에요")
            } else {
                match self.candidate_in(slot).and_then(|c| self.number_of(c)) {
                    Some(n) => Text::with("%lld번 수정본을 읽는 중이에요", vec![Arg::Int(n)]),
                    None => Text::key("수정본이 없어요"),
                }
            };
            self.say(t);
            return;
        }
        if is_codec(slot) && !self.codec_ready(slot) {
            let t = self.codec_wait(slot);
            self.say(t);
            return;
        }
        if slot == 0 || slot == MASTER_SLOT {
            self.hearing_removed = false;
        }
        let shaped = deck.stems_shaped();
        if deck.set_active(slot, self.hearing_removed) {
            self.active_slot = slot;
            // a codec version pairs with the 완성본 (` flips between them); it is not "the last fixed version"
            if is_codec(slot) {
                self.codec_partner = Some(slot);
            } else if slot != MASTER_SLOT {
                self.codec_partner = None;
            }
            if slot == MASTER_SLOT {
                self.last_heard = Some(Heard::Master);
            } else if slot != 0 && !is_codec(slot) {
                if let Some(id) = self.slot_candidate.get(&slot) {
                    self.last_heard = Some(Heard::Fix(id.clone()));
                }
            }
            if slot != 0 && shaped {
                // a solo or mute plays the original's stems instead: going to a fix means hearing it
                deck.hear_all_stems();
                self.say_key("수정본을 들으려고 솔로·뮤트를 풀었어요");
            }
            self.session_dirty = true;
        } else {
            // the player did not switch: say what it still plays (a difference tap or not)
            self.hearing_removed = deck.active_tap() >= SLOT_COUNT;
        }
    }

    /// The fix heard last, while it is still there: ` and R go back to it with no marker open.
    pub(crate) fn last_fix(&self) -> Option<&Candidate> {
        match &self.last_heard {
            Some(Heard::Fix(id)) => self.candidate(id),
            _ => None,
        }
    }

    /// The id of the fix heard last.
    pub fn last_candidate_id(&self) -> Option<&str> {
        match &self.last_heard {
            Some(Heard::Fix(id)) => Some(id),
            _ => None,
        }
    }

    /// A marker's fix with the lowest number, not put away.
    fn first_fix(&self, mark_id: &str) -> Option<&Candidate> {
        self.shown_candidates(Some(mark_id)).into_iter().min_by_key(|c| self.number_of(c).unwrap_or(i64::MAX))
    }

    /// What ` compares the original with at an open marker: the fix of it heard last, its choice, else its first.
    pub fn ab_candidate(&self, m: &Mark) -> Option<&Candidate> {
        if let Some(c) = self.last_fix().filter(|c| c.mark_id.as_deref() == Some(m.id.as_str())) {
            return Some(c);
        }
        self.shown_candidates(Some(&m.id)).into_iter().find(|c| m.chosen_candidate_id.as_deref() == Some(c.id.as_str())).or_else(|| self.first_fix(&m.id))
    }

    /// The open marker's fixed version that the 원본 | 수정본 switch, ` and R stand for, and that the timeline
    /// compares with the original (차이, the second spectrogram): the one heard, else `ab_candidate`'s.
    pub fn compare_fix(&self) -> Option<&Candidate> {
        let m = self.selected_mark()?;
        if self.active_slot != 0 {
            if let Some(c) = self.candidate_in(self.active_slot).filter(|c| c.mark_id.as_deref() == Some(m.id.as_str())) {
                return Some(c);
            }
        }
        self.ab_candidate(m)
    }

    /// Opening a marker: its fixes take the number keys. A fix made for another marker that is heard is left
    /// first, for this marker's chosen fix (now, or as soon as its audio is in) or the original. A marker whose
    /// fix is chosen opens on that fix from the original too (2026-12-13).
    pub(crate) fn follow_mark(&mut self, m: &Mark, hear_choice: bool, deck: &mut dyn Deck) {
        let chosen = self.candidates.iter().find(|c| m.chosen_candidate_id.as_deref() == Some(c.id.as_str()) && c.mark_id.as_deref() == Some(m.id.as_str())).cloned();
        let mut left = false;
        if self.active_slot != 0 {
            let other = self.candidate_in(self.active_slot).and_then(|c| c.mark_id.clone());
            if let Some(other) = other.filter(|o| *o != m.id && self.marks.iter().any(|x| &x.id == o)) {
                let _ = other;
                self.hearing_removed = false; // A's difference must not become B's
                self.set_active(0, deck);
                left = true;
            }
        }
        self.fill_slots(Some(&m.id), deck); // after leaving: the slot of the fix left is free to reuse
        let from_original = hear_choice && self.active_slot == 0 && !deck.stems_shaped();
        if let Some(c) = chosen {
            if left || (from_original && !self.archived.contains(&c.id)) {
                self.hear_soon(&c, &m.id, false, deck);
            }
        }
    }

    /// A marker's chosen fix after leaving another's: now when its audio is in, else once it has loaded.
    fn hear_soon(&mut self, c: &Candidate, mark_id: &str, autoplay: bool, deck: &mut dyn Deck) {
        if let Some(s) = self.play_slot_of(c).filter(|s| self.loaded.contains(s)) {
            self.set_active(s, deck);
            if autoplay {
                self.play_if_stopped(deck);
            }
            return;
        }
        if self.play_slot_of(c).is_none() {
            self.load_spare(c, deck);
        }
        self.read_again(c);
        if let Some(s) = self.play_slot_of(c) {
            self.auto_listen = Some(AutoListen { slot: s, mark_id: Some(mark_id.to_string()), candidate_id: c.id.clone(), removed: false, autoplay });
        }
    }

    /// ` and R on a fix: switch to it, wait for one whose number key is still loading, or load one without a key
    /// into the spare slot. True when it switched now.
    fn hear(&mut self, c: &Candidate, mark_id: Option<&str>, removed: bool, deck: &mut dyn Deck) -> bool {
        if let Some(s) = self.play_slot_of(c).filter(|s| self.loaded.contains(s)) {
            self.hearing_removed = removed;
            self.set_active(s, deck);
            return true;
        }
        match self.play_slot_of(c).filter(|s| *s != SPARE) {
            Some(s) => {
                self.read_again(c);
                self.spare_listen = None;
                let n = self.number_of(c).unwrap_or(s as i64);
                self.say(Text::with("%lld번 수정본을 읽는 중이에요", vec![Arg::Int(n)]));
                self.auto_listen = Some(AutoListen { slot: s, mark_id: mark_id.map(str::to_string), candidate_id: c.id.clone(), removed, autoplay: false });
            }
            None => self.listen(Some(c), mark_id, Some(removed), false, deck),
        }
        false
    }

    /// R: between a fixed version and what it took out. From the original, opens the last fixed version's.
    pub fn toggle_removed(&mut self, deck: &mut dyn Deck) {
        let pair = self.codec_pair();
        // from the original at an open marker: what this marker's fix took out, never another marker's
        if pair.is_none() && self.active_slot == 0 && self.last_heard != Some(Heard::Master) {
            if let Some(m) = self.selected_mark().cloned() {
                let Some(c) = self.ab_candidate(&m).cloned() else {
                    self.say_key("이 마커에는 아직 수정본이 없어요");
                    return;
                };
                if self.hear(&c, Some(&m.id), true, deck) {
                    self.say_key("차이 듣기: 목소리나 악기가 들리면 너무 강하게 수정한 거예요");
                }
                return;
            }
        }
        // from the original with no marker open: what the fix heard last took out, wherever it is now
        if pair.is_none() && self.active_slot == 0 && self.selected_mark().is_none() {
            if let Some(c) = self.last_fix().cloned() {
                if self.hear(&c, None, true, deck) {
                    self.say_key("차이 듣기: 목소리나 악기가 들리면 너무 강하게 수정한 거예요");
                }
                return;
            }
        }
        // the 완성본 heard against a codec version: R hears what that codec changed
        let slot = pair.or(if self.active_slot != 0 { Some(self.active_slot) } else { self.last_slot().or(self.first_slot()) });
        if slot == Some(MASTER_SLOT) {
            self.say_key("완성본은 음량과 곡 전체 처리가 달라 차이 듣기를 하지 않아요");
            return;
        }
        let Some(slot) = slot.filter(|s| self.loaded.contains(s)) else {
            self.say_key("수정본이 없어요");
            return;
        };
        if is_codec(slot) && !self.codec_ready(slot) {
            let t = self.codec_wait(slot);
            self.say(t);
            return;
        }
        self.hearing_removed = !self.hearing_removed;
        self.set_active(slot, deck);
        if !self.hearing_removed {
            return;
        }
        self.say_key(if is_codec(slot) {
            "차이 듣기: 완성본과 압축본의 차이예요. 곡 전체가 희미하게 들리는 건 정상이고, 음악과 함께 들으면 작게 느껴질 수 있어요"
        } else {
            "차이 듣기: 목소리나 악기가 들리면 너무 강하게 수정한 거예요"
        });
    }

    /// `: original <-> the last fixed version heard; a codec version <-> the 완성본 while one is paired.
    pub fn toggle_ab(&mut self, deck: &mut dyn Deck) {
        if let Some(c) = self.codec_pair() {
            if self.active_slot == c {
                self.set_active(MASTER_SLOT, deck);
            } else if self.codec_ready(c) {
                self.set_active(c, deck);
            } else {
                let t = self.codec_wait(c);
                self.say(t);
            }
            return;
        }
        if self.active_slot != 0 {
            self.set_active(0, deck);
            return;
        }
        if self.last_heard == Some(Heard::Master) && self.loaded.contains(&MASTER_SLOT) {
            self.set_active(MASTER_SLOT, deck);
            return;
        }
        if let Some(m) = self.selected_mark().cloned() {
            // another marker's fix sounds like the original here: with none of its own, stay
            let Some(c) = self.ab_candidate(&m).cloned() else {
                self.say_key("이 마커에는 아직 수정본이 없어요");
                return;
            };
            self.hear(&c, Some(&m.id), false, deck);
            return;
        }
        if let Some(c) = self.last_fix().cloned() {
            self.hear(&c, None, false, deck);
            return;
        }
        if let Some(s) = self.other_slot() {
            self.set_active(s, deck);
        } else if !self.candidates.is_empty() {
            self.say_key("마커를 열면 그 마커의 수정본과 비교해요");
        }
    }

    /// 0-9 on the timeline. 0: the original. 1-9: the open marker's fix with that number, now when it is loaded,
    /// else as soon as it is (with no marker open they play nothing).
    pub fn press_digit(&mut self, d: u8, deck: &mut dyn Deck) {
        if d == 0 {
            self.set_active(0, deck);
            return;
        }
        let Some(m) = self.selected_mark().cloned() else {
            let hint = Text::key("마커를 열면 숫자 키로 그 마커의 수정본을 들어요");
            if self.status.as_ref() != Some(&hint) {
                self.say(hint);
            }
            return;
        };
        let Some(c) = self.fix_number(i64::from(d), &m.id).cloned() else {
            self.say(Text::with("%lld번 수정본이 없어요", vec![Arg::Int(i64::from(d))]));
            return;
        };
        if let Some(s) = self.play_slot_of(&c).filter(|s| self.loaded.contains(s)) {
            self.set_active(s, deck);
            return;
        }
        if self.slot_owner.as_deref() != Some(m.id.as_str()) {
            self.fill_slots(Some(&m.id), deck); // not filled for this marker yet
        }
        self.read_again(&c);
        let Some(s) = self.play_slot_of(&c) else { return };
        self.spare_listen = None;
        self.say(Text::with("%lld번 수정본을 읽는 중이에요", vec![Arg::Int(i64::from(d))]));
        self.auto_listen = Some(AutoListen { slot: s, mark_id: Some(m.id.clone()), candidate_id: c.id.clone(), removed: self.hearing_removed && self.active_slot != 0, autoplay: false });
    }

    /// Listen to a fixed version (None: the original) at its mark: select the mark, switch the sound, loop the
    /// spot, play. `removed`: Some(true) plays what it took out, Some(false) the version itself, None keeps the
    /// mode. `focus` false for ` and R (listening, not working on the marker).
    pub fn listen(&mut self, c: Option<&Candidate>, mark_id: Option<&str>, removed: Option<bool>, focus: bool, deck: &mut dyn Deck) {
        let c = c.cloned();
        // at its marker first: opening a marker gives its fixes the number keys
        if let Some(id) = mark_id {
            if self.selected_mark_id.as_deref() != Some(id) {
                self.select_mark_internal(Some(id), true, c.is_none(), true, deck);
            }
        }
        let to_spare = c.as_ref().is_some_and(|c| self.play_slot_of(c).is_none_or(|s| s == SPARE && !self.loaded.contains(&s)));
        if to_spare && self.files.is_none() {
            return;
        }
        if mark_id.is_some() && (self.selection.is_some() || self.selection_band.is_some()) {
            self.set_selection(None, deck);
        }
        let mode = |s: &SongApp| removed.unwrap_or(s.hearing_removed && s.active_slot != 0);
        if let Some(c) = c.as_ref().filter(|_| to_spare && self.active_slot != SPARE) {
            // no number key here: read into the spare slot first; this runs again once it is in
            let m = mode(self);
            self.auto_listen = None;
            self.load_spare(c, deck);
            self.spare_listen = Some(SpareListen { mark_id: mark_id.map(str::to_string), removed: m, focus });
            return;
        }
        if mark_id.is_some() && focus && !to_spare {
            self.mark_focused = true;
        }
        // at a marker, listening means its loop: playback outside it moves to its start first
        if mark_id.is_some() {
            if let Some((lo, hi)) = self.loop_range() {
                let t = deck.cursor();
                if t < lo || t > hi {
                    deck.seek(lo);
                }
            }
        }
        match &c {
            Some(c) if to_spare => {
                // replacing the spare slot that plays: cleared for the new read; the new fix plays once it is in
                let m = mode(self);
                self.auto_listen = None;
                self.load_spare(c, deck);
                self.spare_listen = Some(SpareListen { mark_id: mark_id.map(str::to_string), removed: m, focus });
            }
            Some(c) if self.play_slot_of(c).is_some_and(|s| !self.loaded.contains(&s)) => {
                let s = self.play_slot_of(c).unwrap_or(0);
                self.read_again(c);
                let n = self.number_of(c).unwrap_or(s as i64);
                self.say(Text::with("%lld번 수정본을 읽는 중이에요", vec![Arg::Int(n)]));
                let m = mode(self);
                self.auto_listen = Some(AutoListen { slot: s, mark_id: mark_id.map(str::to_string), candidate_id: c.id.clone(), removed: m, autoplay: false });
            }
            _ => {
                if let Some(r) = removed {
                    self.hearing_removed = r && c.is_some();
                }
                let s = c.as_ref().and_then(|c| self.play_slot_of(c)).unwrap_or(0);
                self.set_active(s, deck);
            }
        }
        if mark_id.is_some() && !self.user_disabled_loop && !deck.looping() {
            deck.set_looping(true);
        }
        if !to_spare {
            self.play_if_stopped(deck);
        }
        self.session_dirty = true;
    }

    /// A row of 비교 듣기 by its fix's id (None: the original row) at a marker.
    pub fn listen_to(&mut self, candidate_id: Option<&str>, mark_id: Option<&str>, removed: Option<bool>, focus: bool, deck: &mut dyn Deck) {
        let c = candidate_id.and_then(|id| self.candidate(id)).cloned();
        if candidate_id.is_some() && c.is_none() {
            self.say_key("수정본이 없어요");
            return;
        }
        self.listen(c.as_ref(), mark_id, removed, focus, deck);
    }

    // MARK: the top bar's switch

    /// The slot of what was heard last: the 완성본, or the fix while a slot holds it.
    fn last_slot(&self) -> Option<usize> {
        match &self.last_heard {
            Some(Heard::Master) => Some(MASTER_SLOT),
            Some(Heard::Fix(id)) => self.candidate(id).and_then(|c| self.play_slot_of(c)),
            None => None,
        }
    }

    /// What ` goes to before anything was heard: the first fixed version, or the 완성본 when there is none.
    fn other_slot(&self) -> Option<usize> {
        self.first_slot().or(self.loaded.contains(&MASTER_SLOT).then_some(MASTER_SLOT))
    }

    /// The first number key holding a fixed version not put away (any, if all are).
    fn first_slot(&self) -> Option<usize> {
        let held: Vec<usize> = (1..=9).filter(|s| self.slot_candidate.contains_key(s)).collect();
        held.iter().copied().find(|s| !self.archived.contains(self.slot_candidate.get(s).map_or("", String::as_str))).or(held.first().copied())
    }

    /// Where a fix plays when its audio is in, else 0.
    fn ready_slot(&self, c: Option<&Candidate>) -> usize {
        c.and_then(|c| self.play_slot_of(c)).filter(|s| self.loaded.contains(s)).unwrap_or(0)
    }

    /// The fixed version the top bar's switch plays: the one playing, else the last heard, else the first.
    pub fn fixed_slot(&self) -> usize {
        if self.active_slot != 0 {
            return self.active_slot;
        }
        if self.last_heard == Some(Heard::Master) && self.loaded.contains(&MASTER_SLOT) {
            return MASTER_SLOT;
        }
        if let Some(m) = self.selected_mark() {
            return self.ready_slot(self.ab_candidate(m));
        }
        if let Some(c) = self.last_fix() {
            return self.ready_slot(Some(c));
        }
        self.last_slot().or(self.other_slot()).unwrap_or(0)
    }

    /// The fix the switch's fixed side stands for.
    fn fixed_candidate(&self) -> Option<&Candidate> {
        if let Some(c) = self.candidate_in(self.fixed_slot()) {
            return Some(c);
        }
        if self.active_slot != 0 {
            return None;
        }
        match self.selected_mark() {
            Some(m) => self.ab_candidate(m),
            None => self.last_fix(),
        }
    }

    /// The key cap on the switch's fixed side: the digit of the fix it plays.
    pub fn fixed_key(&self) -> Option<i64> {
        let s = self.fixed_slot();
        if s == MASTER_SLOT || is_codec(s) {
            return None;
        }
        self.fixed_candidate().and_then(|c| self.key_of(c))
    }

    pub fn fixed_label(&self) -> Text {
        let s = self.fixed_slot();
        if s == MASTER_SLOT {
            return Text::key("완성본");
        }
        let diff = self.active_slot != 0 && self.hearing_removed;
        if let Some(v) = self.codec_version(s) {
            let name = Text::plain(codec_name(v));
            return if diff { Text::with("차이: %@", vec![Arg::Text(name)]) } else { name };
        }
        let Some(c) = self.fixed_candidate() else { return Text::key("수정본") };
        let name = self.title_of(c);
        if diff {
            Text::with("차이: %@", vec![Arg::Text(name)])
        } else {
            name
        }
    }

    /// What is heard, in words (session.json's `active_label` in Korean).
    pub fn active_label(&self) -> Text {
        let s = self.active_slot;
        if s == 0 {
            return Text::key("원본");
        }
        if s == MASTER_SLOT {
            return Text::key("완성본");
        }
        if let Some(v) = self.codec_version(s) {
            let name = Text::plain(codec_name(v));
            return if self.hearing_removed { Text::with("차이: %@", vec![Arg::Text(name)]) } else { name };
        }
        let name = self.candidate_in(s).map_or_else(|| Text::plain(""), |c| self.title_of(c));
        if self.hearing_removed {
            Text::with("차이: %@", vec![Arg::Text(name)])
        } else {
            name
        }
    }

    // MARK: the 완성본 and its codec previews

    pub fn master(&self) -> Option<&MasterFile> {
        self.master.as_ref()
    }

    pub fn codec(&self) -> Option<&CodecFile> {
        self.codec.as_ref()
    }

    /// The 완성본's settings as 완성본 만들기 will use them (app.json `master`, which the engine reads).
    pub fn master_settings(&self) -> crate::model::MasterSettings {
        self.settings.master.clone().unwrap_or_default()
    }

    /// 완성본 settings changed: saved for the engine (the defaults are not written). The 완성본 there now may be
    /// out of date then ([`SongApp::master_out_of_date`]). Returns false and rolls back memory if saving fails.
    pub fn set_master_settings(&mut self, settings: crate::model::MasterSettings) -> bool {
        self.set_master_settings_checked(settings, None).is_ok()
    }

    pub(crate) fn reload_master(&mut self, deck: &mut dyn Deck) {
        self.link_revision += 1;
        let Some(f) = self.files.as_mut() else { return };
        f.changed("master.json");
        let m: Option<MasterFile> = f.read("master.json");
        let m = m.filter(|m| f.path(&m.file).exists());
        match m {
            Some(m) => {
                let file = m.file.clone();
                self.master = Some(m);
                // a new 완성본: the old one keeps playing until the new audio is in
                if self.loading.get(&MASTER_SLOT) != Some(&file) {
                    if is_codec(self.active_slot) {
                        self.leave_codec(deck);
                    }
                    self.codec_partner = None;
                    self.load_source(MASTER_SLOT, &file, None);
                }
            }
            None => {
                self.master = None;
                if self.loading.contains_key(&MASTER_SLOT) || self.loaded.contains(&MASTER_SLOT) {
                    self.clear_slot(MASTER_SLOT, deck);
                }
            }
        }
        self.reload_codec(deck);
    }

    /// codec.json: its versions into the codec slots when it was made from the 완성본 there now, by the recipe
    /// the engine uses now; else nothing.
    pub(crate) fn reload_codec(&mut self, deck: &mut dyn Deck) {
        self.link_revision += 1;
        let Some(f) = self.files.as_mut() else { return };
        f.changed("codec.json");
        let c: Option<CodecFile> = f.read("codec.json");
        let master_file = self.master.as_ref().map(|m| m.file.clone());
        let c = c.filter(|c| Some(&c.master_file) == master_file.as_ref() && c.recipe == Some(CodecFile::CURRENT_RECIPE) && c.versions.iter().all(|v| f.path(&v.file).exists()));
        self.codec = c.clone();
        for (i, slot) in CODEC_SLOTS.enumerate() {
            match c.as_ref().and_then(|c| c.versions.iter().find(|v| v.preset == CODEC_PRESETS[i]).map(|v| (v.file.clone(), c.channels, c.sample_rate))) {
                Some((file, channels, rate)) => {
                    if self.loading.get(&slot) != Some(&file) {
                        // new audio for this version: off it first, so its name never sits on the old sound
                        if self.active_slot == slot {
                            self.leave_codec(deck);
                        }
                        self.load_source(slot, &file, Some((channels.max(1) as usize, rate)));
                    }
                }
                None => {
                    if self.loading.contains_key(&slot) || self.loaded.contains(&slot) {
                        self.clear_slot(slot, deck);
                    }
                }
            }
        }
    }

    pub fn codec_version(&self, slot: usize) -> Option<&CodecVersion> {
        if !is_codec(slot) {
            return None;
        }
        let preset = CODEC_PRESETS[slot - *CODEC_SLOTS.start()];
        self.codec.as_ref()?.versions.iter().find(|v| v.preset == preset)
    }

    pub fn codec_slot(&self, v: &CodecVersion) -> Option<usize> {
        self.codec.as_ref()?.versions.iter().any(|x| x.preset == v.preset).then(|| codec_slot_of(&v.preset)).flatten()
    }

    /// A codec version is heard against its own 완성본 only while both slots hold those very files.
    pub fn codec_ready(&self, slot: usize) -> bool {
        let (Some(c), Some(v)) = (self.codec.as_ref(), self.codec_version(slot)) else { return false };
        self.loaded_files.get(&slot) == Some(&v.file) && self.loaded_files.get(&MASTER_SLOT) == Some(&c.master_file)
    }

    fn codec_wait(&self, slot: usize) -> Text {
        match self.codec_version(slot) {
            Some(v) if self.loaded_files.get(&slot) == Some(&v.file) => Text::key("완성본을 읽는 중이에요"),
            _ => Text::key("코덱 미리듣기를 읽는 중이에요"),
        }
    }

    /// Off a codec version (its audio is being replaced): to its 완성본, plainly, and out of the pair.
    fn leave_codec(&mut self, deck: &mut dyn Deck) {
        self.codec_partner = None;
        self.hearing_removed = false;
        let to = if self.loaded.contains(&MASTER_SLOT) { MASTER_SLOT } else { 0 };
        self.set_active(to, deck);
    }

    /// The codec version the top bar's switch pairs with the 완성본 now.
    pub fn codec_pair(&self) -> Option<usize> {
        let c = self.codec_partner?;
        (self.active_slot == c || self.active_slot == MASTER_SLOT).then_some(c)
    }

    pub fn listen_master(&mut self, deck: &mut dyn Deck) {
        self.listen_master_around(None, deck);
    }

    pub fn listen_master_around(&mut self, around: Option<(f64, f64)>, deck: &mut dyn Deck) {
        if self.master.is_none() {
            return;
        }
        if !self.loaded.contains(&MASTER_SLOT) {
            self.say_key("완성본을 읽는 중이에요");
            return;
        }
        if self.band_solo {
            self.band_solo = false;
            self.apply_band(deck);
        }
        self.codec_partner = None;
        self.hearing_removed = false;
        self.set_active(MASTER_SLOT, deck);
        if let Some((a, b)) = around.filter(|(a, b)| a.is_finite() && b.is_finite()) {
            self.mark_focused = false;
            let dur = self
                .master
                .as_ref()
                .map(|m| m.duration)
                .filter(|d| d.is_finite() && *d > 0.0)
                .unwrap_or_else(|| self.duration());
            let (mut lo_raw, mut hi_raw) = (a.min(b), a.max(b));
            if dur > 0.0 {
                lo_raw = lo_raw.clamp(0.0, dur);
                hi_raw = hi_raw.clamp(0.0, dur);
            } else {
                lo_raw = lo_raw.max(0.0);
                hi_raw = hi_raw.max(lo_raw);
            }
            let (lo_exp, hi_exp) = if hi_raw - lo_raw <= 0.02 {
                ((lo_raw - 1.0).max(0.0), hi_raw + 1.0)
            } else {
                (lo_raw, hi_raw)
            };
            let lo = if dur > 0.0 { lo_exp.clamp(0.0, dur) } else { lo_exp.max(0.0) };
            let hi = if dur > 0.0 { hi_exp.clamp(lo, dur) } else { hi_exp.max(lo) };
            if hi - lo > 0.02 {
                self.selection = Some((lo, hi));
                self.selection_band = None;
                deck.set_selection(Some((lo, hi)));
                deck.seek(lo);
                deck.set_looping(true);
            } else {
                deck.set_looping(false);
                deck.seek(lo);
            }
        }
        self.play_if_stopped(deck);
    }

    /// The 완성본's row: hear it, or pause and play it.
    pub fn master_row_tapped(&mut self, deck: &mut dyn Deck) {
        if self.active_slot == MASTER_SLOT {
            self.codec_partner = None;
            self.toggle_play(deck);
        } else {
            self.listen_master(deck);
        }
    }

    /// Hear a codec version (its preset), looping around a place when given.
    pub fn listen_codec(&mut self, preset: &str, around: Option<(f64, f64)>, deck: &mut dyn Deck) {
        let Some(slot) = self.codec.as_ref().and_then(|c| c.versions.iter().find(|v| v.preset == preset)).and_then(|v| self.codec_slot(v)) else { return };
        if !self.codec_ready(slot) {
            let t = self.codec_wait(slot);
            self.say(t);
            return;
        }
        if self.band_solo {
            self.band_solo = false;
            self.apply_band(deck);
        }
        if let Some((a, b)) = around {
            self.mark_focused = false;
            let lo = (a - 0.5).max(0.0);
            let hi = a.max(b + 0.5);
            if hi - lo > 0.02 {
                self.selection = Some((lo, hi));
                self.selection_band = None;
                deck.set_selection(Some((lo, hi)));
                deck.seek(lo);
                deck.set_looping(true);
            } else {
                deck.set_looping(false);
                deck.seek(lo);
            }
        }
        self.hearing_removed = false;
        self.set_active(slot, deck);
        self.play_if_stopped(deck);
    }
}

/// "YouTube · Opus 128"
pub fn codec_name(v: &CodecVersion) -> String {
    format!("{} · {} {}", v.service, v.codec, v.kbps)
}
