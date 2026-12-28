//! The transport: the cursor, the loop, what is heard and at what level, over a [`Player`].
//!
//! This is the part of the Mac app's `AppModel` (`// MARK: transport`, `loopRange`, `applyLoop`,
//! `computeGains`, `setActive`, `applyStemMix`, `levels(at:)`) that is about playback alone. It holds no
//! project and no UI: the app tells it what is selected and it tells the player, in the same order the Mac
//! app does, so a move and its loop reach the player in one step.

use std::sync::Arc;

use super::pcm::{levels_at, Pcm};
use super::player::Player;
use super::render::{is_codec, reference_of, removed, CODEC_SLOTS, MASTER_SLOT, SLOT_COUNT, STEM_COUNT};
use crate::layout::ZoomCommand;

/// The easy side: a place shorter than this repeats with what is sung around it (`AppModel.easyLoop`).
pub const EASY_LOOP: f64 = 3.0;

pub struct Transport {
    player: Arc<Player>,
    cursor: f64,
    /// the song's length as project.json has it
    duration: f64,
    selection: Option<(f64, f64)>,
    /// the selected mark's start and end (the same for a point)
    mark: Option<(f64, f64)>,
    easy: bool,
    pad_short_loop: bool,
    looping: bool,
    loudness_match: bool,
    active_slot: usize,
    hearing_removed: bool,
    applied_gains: [f32; SLOT_COUNT],
    /// which stems have audio, which are soloed, which are muted
    present: [bool; STEM_COUNT],
    soloed: [bool; STEM_COUNT],
    muted: [bool; STEM_COUNT],
    is_playing: bool,
    /// Set while `seek` hands the player its place and loop together.
    seeking_with_loop: bool,
}

/// Comparison loudness window: short loops (< `EASY_LOOP` = 3.0 s) expand centered to 3.0 s clamped to song
/// bounds so a short edit does not skew loudness-match gain; longer loops and the no-loop ±2 s fallback stay.
pub fn loudness_reference_range(loop_range: Option<(f64, f64)>, cursor: f64, duration: f64) -> (f64, f64) {
    let win = EASY_LOOP;
    let dur = if duration.is_finite() && duration > 0.0 { duration } else { 0.0 };
    let safe_cursor = if cursor.is_finite() {
        let c = cursor.max(0.0);
        if dur > 0.0 { c.min(dur) } else { c }
    } else {
        0.0
    };
    let valid_loop = loop_range.and_then(|(raw_lo, raw_hi)| {
        if !raw_lo.is_finite() || !raw_hi.is_finite() {
            return None;
        }
        let lo = raw_lo.max(0.0);
        let hi = raw_hi.max(lo);
        if dur > 0.0 {
            let c_lo = lo.min(dur);
            let c_hi = hi.clamp(c_lo, dur);
            Some((c_lo, c_hi))
        } else {
            Some((lo, hi))
        }
    });
    let Some((lo, hi)) = valid_loop else {
        let a = (safe_cursor - 2.0).max(0.0);
        let b = if dur > 0.0 { (safe_cursor + 2.0).min(dur) } else { safe_cursor + 2.0 };
        return (a, b.max(a));
    };
    if hi - lo >= win {
        return (lo, hi);
    }
    let mid = (lo + hi) * 0.5;
    if dur > 0.0 {
        if dur <= win {
            return (0.0, dur);
        }
        let mut a = mid - win * 0.5;
        let mut b = mid + win * 0.5;
        if a < 0.0 {
            b = (b - a).min(dur);
            a = 0.0;
        }
        if b > dur {
            a = (a - (b - dur)).max(0.0);
            b = dur;
        }
        return (a, b);
    }
    let a = (mid - win * 0.5).max(0.0);
    (a, a + win)
}

impl Transport {
    pub fn new(player: Arc<Player>, duration: f64) -> Transport {
        Transport {
            player,
            cursor: 0.0,
            duration,
            selection: None,
            mark: None,
            easy: false,
            pad_short_loop: true,
            looping: false,
            loudness_match: true,
            active_slot: 0,
            hearing_removed: false,
            applied_gains: [1.0; SLOT_COUNT],
            present: [false; STEM_COUNT],
            soloed: [false; STEM_COUNT],
            muted: [false; STEM_COUNT],
            is_playing: false,
            seeking_with_loop: false,
        }
    }

    pub fn player(&self) -> &Arc<Player> {
        &self.player
    }

    pub fn cursor(&self) -> f64 {
        self.cursor
    }

    pub fn duration(&self) -> f64 {
        self.duration
    }

    pub fn set_duration(&mut self, seconds: f64) {
        self.duration = seconds;
    }

    pub fn is_playing(&self) -> bool {
        self.is_playing
    }

    pub fn looping(&self) -> bool {
        self.looping
    }

    pub fn selection(&self) -> Option<(f64, f64)> {
        self.selection
    }

    pub fn active_slot(&self) -> usize {
        self.active_slot
    }

    pub fn hearing_removed(&self) -> bool {
        self.hearing_removed
    }

    pub fn loudness_match(&self) -> bool {
        self.loudness_match
    }

    pub fn applied_gains(&self) -> &[f32; SLOT_COUNT] {
        &self.applied_gains
    }

    /// Which slots have audio, bit `slot`.
    pub fn loaded_slots_mask(&self) -> u32 {
        (0..SLOT_COUNT).filter(|s| self.player.source(*s).is_some()).fold(0, |m, s| m | 1 << s)
    }

    // MARK: transport

    /// Follows the player: the cursor while it plays, and the moment it stops (a song that ran to its end).
    /// Returns whether playing changed.
    pub fn tick(&mut self) -> bool {
        let playing = self.player.is_playing();
        if playing {
            self.cursor = self.player.current_time();
        }
        if playing != self.is_playing {
            self.is_playing = playing;
            if !playing {
                self.cursor = self.player.current_time();
            }
            return true;
        }
        false
    }

    pub fn toggle_play(&mut self) {
        if self.player.is_playing() {
            self.player.pause();
            self.cursor = self.player.current_time();
            self.is_playing = false;
        } else {
            self.apply_loop();
            if !self.looping {
                self.player.seek(self.cursor);
            }
            self.player.play();
            self.is_playing = self.player.is_playing();
        }
    }

    pub fn play(&mut self) {
        if !self.player.is_playing() {
            self.toggle_play();
        }
    }

    pub fn stop(&mut self) {
        self.player.pause();
        self.cursor = self.player.current_time();
        self.is_playing = false;
    }

    pub fn seek(&mut self, t: f64) {
        let heard = [self.active_slot, reference_of(self.active_slot)].iter().filter_map(|s| self.player.source(*s)).map(|p| p.duration()).fold(0.0, f64::max);
        let longest = self.duration.max(self.player.source(0).map_or(0.0, |p| p.duration())).max(heard);
        let c = t.min(longest).max(0.0);
        self.cursor = c;
        // a move outside the loop ends it. The player gets the place and the loop in one step (apply_loop leaves
        // it alone meanwhile): a render between the two could wrap the place into the old loop, or stop at the
        // end of an old loop that ran to the song's end
        self.seeking_with_loop = true;
        if self.looping {
            if let Some((lo, hi)) = self.loop_range() {
                if c < lo || c > hi {
                    self.set_looping(false);
                }
            }
        }
        self.seeking_with_loop = false;
        // the loudness-match levels for there go in with the move (after it, the new place started at the old level)
        let g = self.loudness_match.then(|| self.compute_gains());
        let range = if self.looping { self.loop_range() } else { None };
        self.player.seek_with(c, range, None, g.as_ref().map(|g| &g[..]));
        if let Some(g) = g {
            self.apply_gains(Some(g));
        }
    }

    /// 처음으로 (Home): the play position back to 0:00, and the timeline scrolled there at the same zoom (the
    /// command that comes back, for the view). Like any move outside a loop, it ends the loop.
    pub fn go_to_start(&mut self) -> ZoomCommand {
        self.seek(0.0);
        ZoomCommand::Start
    }

    /// A plain click on the timeline: move there.
    pub fn click_to(&mut self, t: f64) {
        self.selection = None;
        self.seek(t);
        self.selection_changed();
    }

    pub fn set_selection(&mut self, range: Option<(f64, f64)>) {
        self.selection = range;
        self.selection_changed();
    }

    /// The selected mark's span (start and end the same for a point), or none.
    pub fn set_mark(&mut self, span: Option<(f64, f64)>) {
        self.mark = span;
        self.selection_changed();
    }

    pub fn set_easy(&mut self, easy: bool) {
        self.easy = easy;
    }

    pub fn set_pad_short_loop(&mut self, pad: bool) {
        self.pad_short_loop = pad;
    }

    pub fn selection_changed(&mut self) {
        if self.looping {
            self.apply_loop();
        } else if self.loudness_match {
            self.apply_gains(None);
        }
    }

    pub fn set_looping(&mut self, on: bool) {
        self.looping = on;
        self.apply_loop();
    }

    /// The range to repeat: the selection, else the selected mark (a point gets ±0.2 s).
    pub fn loop_range(&self) -> Option<(f64, f64)> {
        if let Some((a, b)) = self.selection {
            if b - a > 0.02 {
                return Some((a, b));
            }
        }
        let (start, end) = self.mark?;
        if end <= start {
            return Some(((start - 0.2).max(0.0), start + 0.2));
        }
        // Only what is heard widens when pad_short_loop is true: the marker and its fix keep their span
        if self.pad_short_loop && end - start < EASY_LOOP {
            let pad = (EASY_LOOP - (end - start)) / 2.0;
            let lo = (start - pad).max(0.0);
            return Some((lo, if self.duration > 0.0 { self.duration.min(end + pad) } else { end + pad }));
        }
        Some((start, end))
    }

    fn apply_loop(&mut self) {
        if self.seeking_with_loop {
            return;
        }
        if self.looping && self.loop_range().is_none() {
            self.looping = false;
        }
        match self.loop_range().filter(|_| self.looping) {
            Some(r) => {
                self.player.set_loop(Some(r));
                if !self.player.is_playing() && (self.cursor < r.0 || self.cursor > r.1) {
                    self.player.seek(r.0);
                    self.cursor = r.0;
                }
            }
            None => self.player.set_loop(None),
        }
        self.apply_gains(None);
    }

    // MARK: levels

    pub fn set_loudness_match(&mut self, on: bool) {
        self.loudness_match = on;
        self.apply_gains(None);
    }

    /// With loudness match on, every candidate is scaled so its RMS over the loop (or around the cursor)
    /// equals the original's, so a quieter fix does not lose the comparison for being quieter.
    fn apply_gains(&mut self, worked: Option<[f32; SLOT_COUNT]>) {
        let gains = worked.unwrap_or_else(|| self.compute_gains());
        for (slot, g) in gains.iter().enumerate() {
            self.player.set_gain(slot, *g);
        }
        self.applied_gains = gains;
    }

    /// The loudness-match levels for where it is now (the loop, else around the cursor); all 1 when it is off.
    pub fn compute_gains(&self) -> [f32; SLOT_COUNT] {
        let mut gains = [1.0f32; SLOT_COUNT];
        let Some(orig) = self.player.source(0).filter(|_| self.loudness_match) else { return gains };
        let song_dur = self.duration.max(orig.duration());
        let (lo, hi) = loudness_reference_range(self.loop_range(), self.cursor, song_dur);
        let sr = orig.sample_rate();
        if !lo.is_finite() || !hi.is_finite() || !sr.is_finite() || sr <= 0.0 {
            return gains;
        }
        let max_frames = orig.frames() as f64;
        let a = (lo * sr).clamp(0.0, max_frames) as i64;
        let b = (hi * sr).clamp(a as f64, max_frames) as i64;
        let ro = orig.rms(a, b);
        for (slot, gain) in gains.iter_mut().enumerate().skip(1) {
            if is_codec(slot) {
                continue;
            }
            let Some(c) = self.player.source(slot) else { continue };
            let rc = c.rms(a, b);
            if rc > 1e-6 && ro > 1e-6 {
                *gain = (ro / rc).clamp(0.25, 4.0) as f32; // ±12 dB
            }
        }
        // a codec version plays at the 완성본's gain, so a level the codec itself moved is still heard
        for slot in CODEC_SLOTS {
            gains[slot] = gains[MASTER_SLOT];
        }
        gains
    }

    // MARK: what is heard

    /// Switch to a slot (0 = original); with `difference`, to what that slot's version took out of its
    /// reference (never for the original or the 완성본). Returns whether the switch was made: false when
    /// the slot has no audio yet.
    pub fn set_active(&mut self, slot: usize, difference: bool) -> bool {
        if slot >= SLOT_COUNT || (slot != 0 && self.player.source(slot).is_none()) {
            return false;
        }
        let difference = difference && slot != 0 && slot != MASTER_SLOT;
        let tap = if difference { removed(slot) } else { slot };
        if self.player.set_active(tap) {
            self.active_slot = slot;
            self.hearing_removed = difference;
            // a solo or mute plays the original's stems instead of what is heard, so no fixed version would be
            // heard at all: going to one means hearing it
            if slot != 0 && self.stems_shaped() {
                self.hear_all_stems();
            }
            self.apply_gains(None);
            true
        } else {
            // the player did not switch: say what it still plays (a difference tap or not)
            self.hearing_removed = self.player.active() >= SLOT_COUNT;
            false
        }
    }

    /// What is heard was copied to `slot` (the same audio, see [`Transport::copy_source`]): hear it from there,
    /// the same tap and mode, with no crossfade. False when `slot` has no audio.
    pub fn move_active(&mut self, slot: usize, difference: bool) -> bool {
        if slot >= SLOT_COUNT {
            return false;
        }
        let difference = difference && slot != 0 && slot != MASTER_SLOT;
        if !self.player.move_active(if difference { removed(slot) } else { slot }) {
            return false;
        }
        self.active_slot = slot;
        self.hearing_removed = difference;
        self.apply_gains(None);
        true
    }

    /// One slot's audio into another (the same samples, nothing read again).
    pub fn copy_source(&mut self, from: usize, to: usize) -> bool {
        if from >= SLOT_COUNT || to >= SLOT_COUNT {
            return false;
        }
        match self.player.source(from) {
            Some(pcm) => {
                self.player.set_source(to, Some(pcm));
                true
            }
            None => false,
        }
    }

    /// Empties a slot. The one heard is left for the original first (a codec version for its 완성본: the
    /// caller decides, see `app::slots`).
    pub fn clear_source(&mut self, slot: usize) {
        if slot >= SLOT_COUNT || slot == 0 {
            return;
        }
        if self.active_slot == slot {
            self.set_active(0, false);
        }
        self.player.set_source(slot, None);
        self.apply_gains(None);
    }

    // MARK: stems (악기별 듣기)

    /// Some instruments are soloed or muted: the original's stems play instead of what is heard.
    pub fn stems_shaped(&self) -> bool {
        self.soloed.iter().any(|s| *s) || self.muted.iter().any(|m| *m)
    }

    fn stem_heard(&self, i: usize) -> bool {
        !self.muted[i] && (!self.soloed.iter().any(|s| *s) || self.soloed[i])
    }

    pub fn hear_all_stems(&mut self) {
        self.soloed = [false; STEM_COUNT];
        self.muted = [false; STEM_COUNT];
        self.apply_stem_mix();
    }

    /// Which stems are soloed and muted (by index, as engine stems.py PARTS). A solo or mute plays the
    /// original's own stems, never a fixed version: the switch goes to the original so it says what is heard.
    pub fn set_stems(&mut self, soloed: &[usize], muted: &[usize]) {
        self.soloed = [false; STEM_COUNT];
        self.muted = [false; STEM_COUNT];
        for i in soloed.iter().filter(|i| **i < STEM_COUNT) {
            self.soloed[*i] = true;
        }
        for i in muted.iter().filter(|i| **i < STEM_COUNT) {
            self.muted[*i] = true;
        }
        if self.active_slot != 0 && self.stems_shaped() {
            self.set_active(0, false);
        }
        self.apply_stem_mix();
    }

    pub fn set_stem(&mut self, i: usize, pcm: Option<Pcm>) {
        if i < STEM_COUNT {
            self.present[i] = pcm.is_some();
            self.player.set_stem(i, pcm);
            self.apply_stem_mix();
        }
    }

    pub fn soloed_indices(&self) -> Vec<usize> {
        (0..STEM_COUNT).filter(|&i| self.soloed[i]).collect()
    }

    pub fn muted_indices(&self) -> Vec<usize> {
        (0..STEM_COUNT).filter(|&i| self.muted[i]).collect()
    }

    pub fn loaded_stem_indices(&self) -> Vec<usize> {
        (0..STEM_COUNT).filter(|&i| self.present[i]).collect()
    }

    fn apply_stem_mix(&mut self) {
        let mut coefs = [0.0f32; STEM_COUNT];
        let mut base = 1.0;
        if self.stems_shaped() {
            base = 0.0;
            for (i, c) in coefs.iter_mut().enumerate() {
                if self.present[i] && self.stem_heard(i) {
                    *c = 1.0;
                }
            }
        }
        self.player.set_stem_mix(base, &coefs);
    }

    // MARK: meter

    /// The level of what is heard at a time, per channel, as 0…1 over −48…0 dBFS: the peak of the next 40 ms
    /// of the sound playing (the difference while 차이 is heard, the instruments heard while some are soloed
    /// or muted). Read from the sounds themselves, not from what the player gave the device.
    pub fn levels_at(&self, t: f64) -> [f64; 2] {
        let slot = if self.player.source(self.active_slot).is_some() { self.active_slot } else { 0 };
        let mut sounds: Vec<Pcm> = Vec::new();
        let mut minus = None;
        if slot == 0 && self.stems_shaped() {
            sounds = (0..STEM_COUNT).filter(|i| self.present[*i] && self.stem_heard(*i)).filter_map(|i| self.player.stem(i)).collect();
        } else if let Some(pcm) = self.player.source(slot) {
            sounds.push(pcm);
            if self.hearing_removed && slot != 0 {
                // what the difference is taken from: the original, or the 완성본 for a codec version
                minus = self.player.source(reference_of(slot));
            }
        }
        // a difference is heard at its natural level, as the player plays it
        let gain = if minus.is_some() { 1.0 } else { f64::from(self.applied_gains[slot]) };
        levels_at(&sounds, minus.as_ref(), gain, t)
    }
}
