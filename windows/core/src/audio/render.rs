//! Everything the render thread touches (`Player.swift`, `RenderState`), state for state.
//!
//! One render call reads every source at the same frame, so A/B switches are sample-locked. Source switches
//! use short linear crossfades on the render thread (the two sources are mostly the same audio). Nothing
//! starts or stops dead, since a jump mid-sound is a click: playback rises from silence, a pause fades out,
//! a jump while playing fades the old place out under the new one, loop seams cross over, and every source
//! fades out over its last few ms (a song or a fix that ends mid-sound).
//!
//! What is heard is a "tap": a slot 0...14, or `removed(slot)` = 15...29, the slot's reference minus the
//! slot at its natural level: what a fix took out of the original, or what a codec changed in the 완성본.
//!
//! **The render thread allocates nothing and frees nothing.** [`RenderState::render`] takes the one lock,
//! and inside it only reads samples and changes numbers in place: the tails are a fixed array of fixed-size
//! values, a tail that finished keeps its audio until a control thread takes it
//! ([`S::take_finished_tails`]), and the way playback went ([`Segment`]) is edited by control threads only.
//! `tests/render_no_alloc.rs` counts the allocations of a render and expects none.

use std::sync::{Mutex, MutexGuard};

use super::pcm::Pcm;

/// 0 = original, 1...9 = fixes 1-9 of the marker last opened (the number keys; the app refills them),
/// 10 = a fixed version without a key, loaded when its row is clicked, 11 = the 완성본 (the chosen fixes
/// together, song pass and loudness), 12...14 = the 완성본 through streaming codecs (코덱 미리듣기).
pub const SLOT_COUNT: usize = 15;
pub const SPARE_SLOT: usize = 10;
pub const MASTER_SLOT: usize = 11;
pub const CODEC_SLOTS: std::ops::RangeInclusive<usize> = 12..=14;
/// Suno's twelve parts, the 2-track instrumental and a local split's "other" (engine stems.py PARTS).
pub const STEM_COUNT: usize = 14;
/// How many tails can sound at once (jumps faster than the ramp, as when dragging the play position).
pub const TAIL_COUNT: usize = 8;

/// The difference tap of a slot: its reference minus the slot.
pub const fn removed(slot: usize) -> usize {
    slot + SLOT_COUNT
}

pub fn is_codec(slot: usize) -> bool {
    CODEC_SLOTS.contains(&slot)
}

/// What a slot is heard against (the other side of `, and what its difference is taken from): the 완성본
/// for a codec version, the original for everything else.
pub fn reference_of(slot: usize) -> usize {
    if is_codec(slot) {
        MASTER_SLOT
    } else {
        0
    }
}

/// Whether a tap reads a slot (a difference tap reads its slot and that slot's reference).
pub fn uses(tap: usize, slot: usize) -> bool {
    if tap < SLOT_COUNT {
        tap == slot
    } else {
        tap - SLOT_COUNT == slot || reference_of(tap - SLOT_COUNT) == slot
    }
}

/// Frames `lo..hi` played round and round (half-open, as Swift's `Range<Int>`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LoopRange {
    pub lo: i64,
    pub hi: i64,
}

impl LoopRange {
    pub const fn new(lo: i64, hi: i64) -> LoopRange {
        LoopRange { lo, hi }
    }

    pub const fn count(&self) -> i64 {
        self.hi - self.lo
    }
}

/// A tap as `a * gain - b`: a slot is (source, its gain, nothing); removed is (its reference, 1, the slot).
pub type Parts = (Option<Pcm>, f32, Option<Pcm>);

/// Audio still sounding from before a pause, a jump, a loop change or new audio in its slot. It goes on as
/// it was playing, with the audio, levels and stem mix it had (a slot emptied or refilled, a loudness or
/// stem change meanwhile does not reach it), the blend of the switch it was in the middle of (kept as it
/// was heard: a switch none of which was heard is its side going out alone) and its loop and seam, while it
/// fades out over the ramp.
///
/// A tail of a jump, a loop change, a refill or a switch is part of playback: its weight and the live one's
/// add up to one (`gain` is its share), so fades that overlap keep the level, and playback's rise after
/// play applies to it too. A pause's tail is outside playback (`gain` is the level it was heard at): play
/// rises under it.
#[derive(Clone)]
pub struct Tail {
    pub pos: i64,
    pub left: i64,
    pub gain: f32,
    pub in_playback: bool,
    pub cur: Parts,
    pub prev: Parts,
    pub fade_left: i64,
    pub loop_: Option<LoopRange>,
    pub seam: i64,
    pub cur_stems: bool,
    pub prev_stems: bool,
    /// The stems it mixes, and how many of the entries count (0: it mixes none; Swift's empty array).
    pub stem_pcm: [Option<Pcm>; STEM_COUNT],
    pub stem_count: usize,
    pub stem_coef: [f32; STEM_COUNT],
    pub stem_base: f32,
    /// The mix of the side going out of its switch, and how many of the entries count (0: the mix above).
    pub prev_stem_coef: [f32; STEM_COUNT],
    pub prev_stem_count: usize,
    pub prev_stem_base: f32,
}

impl Default for Tail {
    fn default() -> Tail {
        Tail {
            pos: 0,
            left: 0,
            gain: 0.0,
            in_playback: false,
            cur: (None, 1.0, None),
            prev: (None, 1.0, None),
            fade_left: 0,
            loop_: None,
            seam: 0,
            cur_stems: false,
            prev_stems: false,
            stem_pcm: Default::default(),
            stem_count: 0,
            stem_coef: [0.0; STEM_COUNT],
            stem_base: 1.0,
            prev_stem_coef: [0.0; STEM_COUNT],
            prev_stem_count: 0,
            prev_stem_base: 1.0,
        }
    }
}

impl Tail {
    pub fn holds_audio(&self) -> bool {
        self.cur.0.is_some() || self.cur.2.is_some() || self.prev.0.is_some() || self.prev.2.is_some() || self.stem_count > 0
    }
}

/// A stretch of the way playback went: from the render frame counted `at`, the frame `anchor` and on round
/// `loop_`. The heard position walks back along these by the output latency.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Segment {
    pub loop_: Option<LoopRange>,
    pub anchor: i64,
    pub at: i64,
}

/// The state itself. Its fields are open, as in the Swift: the tests set a state up directly.
pub struct S {
    pub sources: [Option<Pcm>; SLOT_COUNT],
    pub gains: [f32; SLOT_COUNT],
    /// The level each slot is at: the slot playing glides from `level_from` to `gains` over `level_left`
    /// frames (a loudness change mid-play must not step); the side going out of a switch keeps `prev_gain`.
    pub gain_now: [f32; SLOT_COUNT],
    pub level_from: f32,
    pub level_left: i64,
    pub prev_gain: f32,
    /// The stem mix the side going out of a switch had (an R from a solo lets the live mix glide back
    /// meanwhile); `prev_stem_count` 0 means none was kept (Swift's empty array).
    pub prev_stem_coef: [f32; STEM_COUNT],
    pub prev_stem_count: usize,
    pub prev_stem_base: f32,
    pub prev_stems_on: bool,
    pub active: usize,
    pub previous: usize,
    pub fade_left: i64,
    pub fade_frames: i64,
    pub playing: bool,
    pub position: i64,
    pub length: i64,
    pub loop_: Option<LoopRange>,
    pub stems: [Option<Pcm>; STEM_COUNT],
    pub base: f32,
    pub base_target: f32,
    pub coef: [f32; STEM_COUNT],
    pub coef_target: [f32; STEM_COUNT],
    /// How far playback has risen since play (0 to 1 over `ramp_frames`). Full by default, so a state set
    /// up with `playing` directly (the tests) plays at once.
    pub env: f32,
    pub ramp_frames: i64,
    /// Loop seams cross over `seam_frames` (at most a quarter of the loop); a source that ends where it is
    /// heard fades out over its last `end_frames` (0: no fade).
    pub seam_frames: i64,
    pub end_frames: i64,
    /// The tails (a fixed array: the render thread only changes its elements in place, never its size).
    pub tails: [Tail; TAIL_COUNT],
    /// A tail pushed out by a newer one (all slots heard): kept here until a control thread takes it, so
    /// its audio is never released under the lock.
    pub evicted: Option<Tail>,
    /// Frames playback has rendered (the clock the segments are counted on), and the way it went: a jump or
    /// play starts a new way; a loop changed where playback is adds a stretch, so the audio still queued is
    /// found by the old one (several quick edits keep several).
    pub rendered: i64,
    pub segments: Vec<Segment>,
    /// Whether the loop wrapped (used only with no segment, e.g. a state set up directly).
    pub wrapped: bool,
    /// Play was pressed before the tap played had audio: where it starts is settled when the audio comes.
    pub start_pending: bool,
}

impl Default for S {
    fn default() -> S {
        S {
            sources: Default::default(),
            gains: [1.0; SLOT_COUNT],
            gain_now: [1.0; SLOT_COUNT],
            level_from: 1.0,
            level_left: 0,
            prev_gain: 1.0,
            prev_stem_coef: [0.0; STEM_COUNT],
            prev_stem_count: 0,
            prev_stem_base: 1.0,
            prev_stems_on: false,
            active: 0,
            previous: 0,
            fade_left: 0,
            fade_frames: 240,
            playing: false,
            position: 0,
            length: 0,
            loop_: None,
            stems: Default::default(),
            base: 1.0,
            base_target: 1.0,
            coef: [0.0; STEM_COUNT],
            coef_target: [0.0; STEM_COUNT],
            env: 1.0,
            ramp_frames: 480,
            seam_frames: 240,
            end_frames: 0,
            tails: Default::default(),
            evicted: None,
            rendered: 0,
            // room for every stretch `change_loop` keeps (it drops the oldest past 64), so the list never grows
            segments: Vec::with_capacity(66),
            wrapped: true,
            start_pending: false,
        }
    }
}

fn frames(p: &Option<Pcm>) -> Option<i64> {
    p.as_ref().map(|p| p.frames() as i64)
}

impl S {
    pub fn stems_active(&self) -> bool {
        self.base != 1.0 || self.base_target != 1.0 || self.coef.iter().any(|c| *c != 0.0) || self.coef_target.iter().any(|c| *c != 0.0)
    }

    pub fn tailing(&self) -> bool {
        self.tails.iter().any(|t| t.left > 0)
    }

    /// Play: from silence, rising, when it was stopped (starting mid-sound at full level clicks). Pressed
    /// before any audio is in, it waits for it.
    pub fn start(&mut self) {
        if self.playing {
            return;
        }
        self.release_tails();
        self.env = 0.0;
        self.cancel_fade(); // it rises into the tap chosen alone
        self.playing = true;
        self.start_pending = true;
        self.anchor(self.position);
        self.settle_start();
    }

    /// Play pressed: once the tap played has audio, a place past the end means from the start, and the way
    /// is counted from where it starts (a shorter file read first must not move the place asked for, nor a
    /// song read late stop at its end in silence).
    pub fn settle_start(&mut self) {
        if !(self.playing && self.start_pending && self.has(self.active)) {
            return;
        }
        self.start_pending = false;
        // at or past the end of what is heard (not of a longer file loaded too, which would run on in silence)
        if self.position >= self.frames_of(self.active) && self.loop_.is_none() {
            self.position = 0;
        }
        self.anchor(self.position);
        self.snap_stem_mix(); // nothing heard yet: the mix asked for while it waited, not a glide from the old one
    }

    /// How long a tap runs: its slot, or for a difference the longer of its two sides.
    pub fn frames_of(&self, tap: usize) -> i64 {
        if tap < SLOT_COUNT {
            return frames(&self.sources[tap]).unwrap_or(0);
        }
        let slot = tap - SLOT_COUNT;
        frames(&self.sources[slot]).unwrap_or(0).max(frames(&self.sources[reference_of(slot)]).unwrap_or(0))
    }

    pub fn snap_stem_mix(&mut self) {
        self.base = self.base_target;
        self.coef = self.coef_target;
    }

    /// The stem mix to glide to. Stopped, or play waiting for its audio, it is at once: nothing is heard,
    /// and a glide left for the first frames would let the old mix through as playback rises.
    pub fn set_stem_mix(&mut self, base: f32, coefs: &[f32]) {
        self.base_target = base;
        for (i, slot) in self.coef_target.iter_mut().enumerate() {
            *slot = coefs.get(i).copied().unwrap_or(0.0);
        }
        if !self.playing || self.start_pending {
            self.snap_stem_mix();
        }
    }

    /// Pause where the listener is; what was playing, tails of playback included, fades out from the render
    /// position meanwhile.
    pub fn pause(&mut self, latency: i64) {
        if !self.playing {
            return;
        }
        let heard_now = self.heard(latency);
        self.start_tail(true);
        self.release_tails();
        self.playing = false;
        self.cancel_fade();
        self.position = heard_now;
    }

    /// Tails of playback go on alone, at the level they are heard at (playback stops or rises again from silence).
    pub fn release_tails(&mut self) {
        let e = shape(self.env);
        for t in self.tails.iter_mut().filter(|t| t.in_playback) {
            t.gain *= e;
            t.in_playback = false;
        }
    }

    /// Move the play position. While playing, the old place fades out under the new one rising. A move to
    /// where it already is changes nothing (a switch fading in goes on). A move outside the loop ends the
    /// loop here and now, as the app's seek does (the loop's end itself counts as inside, as in the app's
    /// closed range: playback wraps to its head).
    pub fn jump(&mut self, frame: i64) {
        if frame == self.position {
            return;
        }
        if self.playing {
            self.start_tail(false);
        }
        if let Some(l) = self.loop_ {
            if frame < l.lo || frame > l.hi {
                self.loop_ = None;
            }
        }
        self.position = frame;
        self.cancel_fade();
        self.anchor(frame);
    }

    /// Where a new loop puts playback: its start when the play position is outside it, else nowhere new.
    fn loop_target(&self, new: Option<LoopRange>) -> Option<i64> {
        new.and_then(|l| (self.position < l.lo || self.position >= l.hi).then_some(l.lo))
    }

    /// A new loop (or none). Playing, what plays now fades out as it played, with the old loop (its seam,
    /// its end), while the new way rises: from the new loop's start when the play position is outside it,
    /// else from the same place. The same loop again changes nothing.
    pub fn change_loop(&mut self, new: Option<LoopRange>, latency: i64) {
        if new == self.loop_ {
            return;
        }
        let target = self.loop_target(new);
        if !self.playing {
            self.loop_ = new;
            if let Some(t) = target {
                self.position = t;
                self.cancel_fade();
                self.anchor(t);
            }
            return;
        }
        // a cross-over only when what sounds now changes: a move, or the play position in a seam or near a
        // source's end (where the loop decides the taper). Dragging a looping marker's edge away from the
        // play position changes nothing heard yet, and fades on the same audio would dip
        if target.is_some() || self.touches_now(self.loop_, new) {
            self.start_tail(false);
        }
        self.loop_ = new;
        if let Some(t) = target {
            self.position = t;
            self.cancel_fade();
        }
        // the audio already queued plays out the old way, then what is rendered from here is heard (from the
        // new loop's start, or the same place): a stretch is added so both are found. A loop edit is not a
        // seek, so the place shown stays on what is heard. Edits at the same render frame are one; stretches
        // whose audio has all been heard go
        if self.segments.last().is_some_and(|last| last.at == self.rendered) {
            self.segments.pop();
        }
        self.segments.push(Segment { loop_: new, anchor: self.position, at: self.rendered });
        while self.segments.len() > 1 && self.segments[1].at <= self.rendered - latency {
            self.segments.remove(0);
        }
        if self.segments.len() > 64 {
            self.segments.remove(0);
        }
    }

    /// Whether a loop change alters what is heard next (not only later at the loop's end): the frame read
    /// next differs (a wrap due right now, at the old loop's end), or it is in either loop's seam or near a
    /// source's end, where the loop decides the taper.
    pub fn touches_now(&self, old: Option<LoopRange>, new: Option<LoopRange>) -> bool {
        let next = |l: Option<LoopRange>| -> i64 {
            match l {
                Some(l) if self.position >= l.hi => l.lo + self.seam_span(l),
                _ => self.position,
            }
        };
        let a = next(old);
        if a != next(new) {
            return true;
        }
        for l in [old, new].into_iter().flatten() {
            if a >= l.hi - self.seam_span(l) && a < l.hi {
                return true;
            }
        }
        if self.end_frames <= 0 {
            return false;
        }
        self.sources.iter().filter_map(frames).any(|f| a >= f - self.end_frames && a < f)
    }

    /// A move and its loop in one step: what plays now fades out first, as it was (its loop and seam, its
    /// blend); then the loop and the place change with nothing more to fade. With the new loop put in
    /// first, the tail played the new loop's seam from the old place, an offset copy of its head. The place
    /// asked for is where the heard position counts from, even when the new loop put playback there.
    pub fn move_to(&mut self, f: i64, new: Option<LoopRange>, latency: i64) {
        let target = self.loop_target(new);
        if self.playing && (f != self.position || target.is_some()) {
            self.start_tail(false);
        }
        self.change_loop(new, latency);
        if self.position == f {
            self.anchor(f);
        } else {
            self.jump(f);
        }
    }

    /// Back at the frames lo...hi with their loop: playback outside them moves to their start (the tail of
    /// what plays taken with the old loop first); inside, the loop changes in place. Too short to loop
    /// (`new` none), it still moves there.
    pub fn return_to(&mut self, lo: i64, hi: i64, new: Option<LoopRange>, latency: i64) {
        if new.is_none() && (self.position < lo || self.position > hi) {
            self.move_to(lo, None, latency);
        } else {
            self.change_loop(new, latency);
        }
    }

    /// Levels worked out for a new place. After a move (`at_once`) they are set at once: what played has
    /// faded out as a tail with its own levels, and nothing of the new place is heard yet. So is the side
    /// coming in of a switch none of which was heard (the crossfade is the change). Otherwise the slot
    /// playing glides.
    pub fn install_gains(&mut self, g: &[f32], at_once: bool) {
        // `i` is the slot: it indexes the levels asked for, the levels set and the levels heard
        #[allow(clippy::needless_range_loop)]
        for i in 0..g.len().min(SLOT_COUNT) {
            if self.gains[i] == g[i] && self.gain_now[i] == g[i] {
                continue;
            }
            self.gains[i] = g[i];
            if at_once || i != self.active || (self.fade_left > 0 && self.fade_left == self.fade_frames) {
                self.gain_now[i] = g[i];
                if i == self.active {
                    self.level_left = 0;
                }
            } else {
                self.level_from = self.gain_now[i];
                self.level_left = self.fade_frames;
            }
        }
    }

    pub fn anchor(&mut self, frame: i64) {
        self.segments.clear();
        self.segments.push(Segment { loop_: self.loop_, anchor: frame, at: self.rendered });
        self.wrapped = false;
    }

    pub fn seam_of_loop(&self) -> i64 {
        self.loop_.map_or(0, |l| self.seam_span(l))
    }

    /// Switch what is heard. Playing, it crossfades: the side going out keeps the level and stem mix it is
    /// heard at (a loudness or stem change for it now must not step it), the side coming in starts at its
    /// own level. A switch before any of the previous one was rendered replaces it (its side going out
    /// stays); one in the middle of a fade lets the blend heard fade out as a tail while the tap chosen
    /// rises. Stopped, it is at once: nothing is heard, and play rises into the tap chosen alone (a fade
    /// left armed would leak the old one).
    pub fn switch_to(&mut self, tap: usize) {
        if tap == self.active {
            return;
        }
        if self.playing && self.fade_left > 0 && self.fade_left == self.fade_frames {
            self.active = tap;
        } else if self.playing && self.fade_left == 0 {
            self.prev_gain = if self.active < SLOT_COUNT { self.gain_now[self.active] } else { 1.0 };
            self.prev_stem_coef = self.coef;
            self.prev_stem_count = STEM_COUNT;
            self.prev_stem_base = self.base;
            self.prev_stems_on = self.stems_active();
            self.previous = self.active;
            self.active = tap;
            self.fade_left = self.fade_frames;
        } else {
            if self.playing {
                self.start_tail(false);
            }
            self.previous = tap;
            self.active = tap;
            self.fade_left = 0;
        }
        if tap < SLOT_COUNT {
            self.gain_now[tap] = self.gains[tap];
        }
        self.level_left = 0;
        self.settle_start();
    }

    /// What is heard was copied to another slot (the same audio, e.g. a fix moving from the spare slot to
    /// its number key): hear it from there, at the level it is heard at, gliding to the new slot's own.
    pub fn move_active(&mut self, tap: usize) {
        if tap == self.active {
            return;
        }
        if self.active < SLOT_COUNT && tap < SLOT_COUNT {
            let now = self.gain_now[self.active];
            self.gain_now[tap] = now;
            if self.gains[tap] != now {
                self.level_from = now;
                self.level_left = self.fade_frames;
            }
        }
        self.active = tap;
        self.settle_start();
    }

    /// Fade out what plays now from the level it is heard at, as it plays. Its share of playback (what the
    /// other tails of playback leave) goes to the tail, and the live way rises as the tails fade; a pause's
    /// tail takes the level heard instead. With every slot still heard, whichever is fainter makes room:
    /// the least heard tail, or this one (not taken at all).
    pub fn start_tail(&mut self, pausing: bool) {
        let share = (1.0 - self.playback_tail_weight()).max(0.0);
        let heard = shape(self.env) * share;
        if !(heard > 0.001) {
            return; // none of it heard yet: a jump right after another one
        }
        let mut at = 0;
        let mut least = f32::INFINITY;
        for (i, t) in self.tails.iter().enumerate() {
            let w = self.heard_now(t);
            if w < least {
                least = w;
                at = i;
            }
        }
        if !(least < heard) {
            return;
        }
        let cur_stems = self.stems_active() && self.active < SLOT_COUNT;
        let going_out = self.fade_left > 0 && self.prev_stems_on && self.previous < SLOT_COUNT;
        let c = self.parts(self.active);
        let p = self.parts(self.previous);
        let mixes = cur_stems || going_out;
        let t = Tail {
            pos: self.position,
            left: self.ramp_frames,
            gain: if pausing { heard } else { share },
            in_playback: !pausing,
            cur: (c.0, if self.active < SLOT_COUNT { self.gain_now[self.active] } else { c.1 }, c.2),
            prev: (p.0, if self.previous < SLOT_COUNT { self.prev_gain } else { p.1 }, p.2),
            fade_left: self.fade_left,
            loop_: self.loop_,
            seam: self.seam_of_loop(),
            cur_stems,
            prev_stems: going_out,
            // its own copies, made here: the tail goes on with them whatever the live mix does next
            stem_pcm: if mixes { self.stems.clone() } else { Default::default() },
            stem_count: if mixes { STEM_COUNT } else { 0 },
            stem_coef: if mixes { self.coef } else { [0.0; STEM_COUNT] },
            stem_base: self.base,
            prev_stem_coef: if going_out { self.prev_stem_coef } else { [0.0; STEM_COUNT] },
            prev_stem_count: if going_out { self.prev_stem_count } else { 0 },
            prev_stem_base: self.prev_stem_base,
        };
        let old = std::mem::replace(&mut self.tails[at], t);
        if old.left > 0 || old.holds_audio() {
            self.evicted = Some(old);
        }
    }

    /// A tail's weight now: its gain along its fade.
    pub fn weight(&self, t: &Tail) -> f32 {
        if t.left > 0 {
            t.gain * shape(t.left as f32 / self.ramp_frames.max(1) as f32)
        } else {
            0.0
        }
    }

    /// How loud a tail is heard now (a tail of playback rises with playback).
    pub fn heard_now(&self, t: &Tail) -> f32 {
        self.weight(t) * if t.in_playback { shape(self.env) } else { 1.0 }
    }

    /// What the tails of playback hold of it now; the live way is heard at the rest.
    pub fn playback_tail_weight(&self) -> f32 {
        let mut sum = 0.0f32;
        for t in self.tails.iter().filter(|t| t.in_playback) {
            sum += self.weight(t);
        }
        sum
    }

    /// The tails that finished (and one pushed out), taken out so their audio is released by the caller
    /// outside the lock: the render thread never releases a mapping.
    pub fn take_finished_tails(&mut self) -> Vec<Tail> {
        let mut done = Vec::new();
        if let Some(e) = self.evicted.take() {
            done.push(e);
        }
        for t in self.tails.iter_mut() {
            if t.left == 0 && t.holds_audio() {
                done.push(std::mem::take(t));
            }
        }
        done
    }

    /// The output device changed and the stream restarts: nothing from before goes on, and it rises again.
    /// Returns the tails for the caller to release outside the lock.
    pub fn rearm_after_restart(&mut self) -> Vec<Tail> {
        let mut gone: Vec<Tail> = self.tails.iter_mut().map(std::mem::take).collect();
        if let Some(e) = self.evicted.take() {
            gone.push(e);
        }
        self.env = 0.0;
        self.anchor(self.position);
        gone
    }

    /// The seam this loop gets: `seam_frames`, or a quarter of a short loop.
    pub fn seam_span(&self, l: LoopRange) -> i64 {
        self.seam_frames.min(l.count() / 4).max(0)
    }

    pub fn recompute_length(&mut self) {
        self.length = self.sources.iter().filter_map(frames).max().unwrap_or(0).max(0);
    }

    pub fn cancel_fade(&mut self) {
        self.fade_left = 0;
    }

    /// A slot's audio replaced or emptied; the old audio comes back in `pcm`, for the caller to release
    /// outside the lock. Playing, what is heard of it (a card fix made again while it loops, a fix cleared
    /// as its marker closes) fades out as a tail at the same place, under the new audio or the tap switched
    /// to, never as a cut. Stopped, a fade still reading the slot on its way out would mix the old pair's
    /// other half with the new audio (a paused difference resumed into +0.6), so that fade ends.
    pub fn replace_source(&mut self, slot: usize, pcm: &mut Option<Pcm>) {
        let replacing = pcm.is_some();
        if self.playing && (uses(self.active, slot) || (self.fade_left > 0 && uses(self.previous, slot))) {
            self.start_tail(false);
            self.fade_left = 0;
        }
        std::mem::swap(pcm, &mut self.sources[slot]);
        if replacing && self.fade_left > 0 && uses(self.previous, slot) {
            self.fade_left = 0;
        }
        self.recompute_length();
        self.settle_start();
    }

    pub fn has(&self, tap: usize) -> bool {
        if tap < SLOT_COUNT {
            return self.sources[tap].is_some();
        }
        let slot = tap - SLOT_COUNT;
        slot > 0 && slot < SLOT_COUNT && self.sources[reference_of(slot)].is_some() && self.sources[slot].is_some()
    }

    /// The tap as `a * gain - b`: a slot is (source, its gain, nothing); removed is (its reference, 1, the
    /// slot): the original minus a candidate, or the 완성본 minus a codec version.
    pub fn parts(&self, tap: usize) -> Parts {
        if tap < SLOT_COUNT {
            return (self.sources[tap].clone(), self.gains[tap], None);
        }
        // a removed tap whose candidate was just cleared is silence, so the switch away fades in instead of
        // jumping from the quiet removed sound to the full original; and one whose reference is gone (a
        // 완성본 being replaced) is silence too, not the slot upside down
        let slot = tap - SLOT_COUNT;
        match (self.sources.get(slot).and_then(|s| s.as_ref()), self.sources.get(reference_of(slot)).and_then(|s| s.as_ref())) {
            (Some(cand), Some(reference)) => (Some(reference.clone()), 1.0, Some(cand.clone())),
            _ => (None, 1.0, None),
        }
    }

    /// `parts` for the render thread: views of the samples, with nothing retained.
    fn tap_view(&self, tap: usize) -> TapView {
        if tap < SLOT_COUNT {
            return (View::of(&self.sources[tap]), self.gains[tap], View::NONE);
        }
        let slot = tap - SLOT_COUNT;
        match (self.sources.get(slot).and_then(|s| s.as_ref()), self.sources.get(reference_of(slot)).and_then(|s| s.as_ref())) {
            (Some(cand), Some(reference)) => (View::new(reference), 1.0, View::new(cand)),
            _ => (View::NONE, 1.0, View::NONE),
        }
    }

    /// The frame now audible: `latency` frames back along the way playback went. Before the first stretch's
    /// start is heard it is that stretch's place (what sounds is still from before a jump).
    pub fn heard(&self, latency: i64) -> i64 {
        let Some(first) = self.segments.first() else { return self.heard_without_anchor(latency) };
        let due = self.rendered - latency;
        if due < first.at {
            return S::along(first.anchor, -1, first.loop_, self.seam_frames);
        }
        let seg = self.segments.iter().rev().find(|s| s.at <= due).unwrap_or(first);
        S::along(seg.anchor, due - seg.at, seg.loop_, self.seam_frames)
    }

    /// The frame `done` frames along from the anchor `a0` (the anchor itself while `done` is below zero).
    /// An anchor at or past the loop's end means the loop's head, as the render wraps it; from there on to
    /// the loop's end, then round it from its start plus the head the seam played.
    pub fn along(a0: i64, done: i64, loop_: Option<LoopRange>, seam_frames: i64) -> i64 {
        let skip = loop_.map_or(0, |l| seam_frames.min(l.count() / 4).max(0));
        let mut a = a0;
        if let Some(l) = loop_ {
            if a >= l.hi {
                a = l.lo + skip;
            }
        }
        if done < 0 {
            return a;
        }
        let Some(l) = loop_.filter(|l| a < l.hi) else { return (a + done).max(0) };
        let first = l.hi - a;
        if done < first {
            return a + done;
        }
        let base = l.lo + skip;
        let cycle = l.count() - skip;
        if cycle > 0 {
            base + (done - first) % cycle
        } else {
            l.lo
        }
    }

    /// The same without a stretch to count from: back from the render position, round the loop once it wrapped.
    fn heard_without_anchor(&self, latency: i64) -> i64 {
        let p = self.position - latency;
        if let (Some(l), true) = (self.loop_, self.wrapped) {
            let skip = self.seam_span(l);
            let base = l.lo + skip;
            let cycle = l.count() - skip;
            if p < base && cycle > 0 {
                let k = (p - base) % cycle;
                return base + if k < 0 { k + cycle } else { k };
            }
        }
        p.max(0)
    }
}

/// 0 to 1 with no corner at either end (smoothstep). A fade by it and its mirror add up to 1.
#[inline(always)]
pub fn shape(t: f32) -> f32 {
    let x = t.clamp(0.0, 1.0);
    x * x * (3.0 - 2.0 * x)
}

/// A sound as the render loop reads it: where its samples are and how many. It retains nothing (the state
/// under the lock, or the tail it was made from, keeps the sound alive for the length of the render).
#[derive(Clone, Copy)]
struct View {
    base: *const f32,
    frames: i64,
    channels: usize,
}

type TapView = (View, f32, View);

impl View {
    const NONE: View = View { base: std::ptr::null(), frames: 0, channels: 1 };

    #[inline(always)]
    fn new(p: &Pcm) -> View {
        View { base: p.base(), frames: p.frames() as i64, channels: p.channels() }
    }

    #[inline(always)]
    fn of(p: &Option<Pcm>) -> View {
        match p {
            Some(p) => View::new(p),
            None => View::NONE,
        }
    }

    #[inline(always)]
    fn is_some(&self) -> bool {
        !self.base.is_null()
    }

    /// The sample, or 0 outside the sound (or with no sound).
    #[inline(always)]
    fn raw(&self, frame: i64, ch: usize) -> f32 {
        if self.base.is_null() || frame < 0 || frame >= self.frames {
            return 0.0;
        }
        // SAFETY: the frame is inside the sound and the channel is clamped to it; the sound outlives the view
        unsafe { *self.base.add(frame as usize * self.channels + ch.min(self.channels - 1)) }
    }
}

fn parts_view(p: &Parts) -> TapView {
    (View::of(&p.0), p.1, View::of(&p.2))
}

/// How much of a source is heard near its end: it fades to silence over its last `end` frames, unless it
/// runs to the loop's end or past it (`loop_end`), where the seam already crosses into the loop's start.
#[inline(always)]
fn taper(frames: i64, frame: i64, end: i64, loop_end: i64) -> f32 {
    let left = frames - frame;
    if end > 0 && left < end && frames < loop_end {
        shape(left as f32 / end as f32)
    } else {
        1.0
    }
}

#[inline(always)]
fn value(src: View, frame: i64, ch: usize, end: i64, loop_end: i64) -> f32 {
    if !src.is_some() || frame < 0 || frame >= src.frames {
        return 0.0;
    }
    src.raw(frame, ch) * taper(src.frames, frame, end, loop_end)
}

/// A tap's sample. A difference is the two sides subtracted first and faded after (where they match it
/// stays silent): it fades out where the shorter side ends, then the rest of the longer one rises in from
/// silence and fades out at its own end.
#[inline(always)]
fn tap_value(t: TapView, frame: i64, ch: usize, end: i64, loop_end: i64) -> f32 {
    let b = t.2;
    if !b.is_some() {
        return value(t.0, frame, ch, end, loop_end) * t.1;
    }
    let fa = if t.0.is_some() { t.0.frames } else { 0 };
    let shared = fa.min(b.frames);
    let d = t.0.raw(frame, ch) * t.1 - b.raw(frame, ch);
    if end <= 0 {
        return d;
    }
    if frame < shared {
        return d * taper(shared, frame, end, loop_end);
    }
    d * shape((frame - shared + 1) as f32 / end as f32) * taper(fa.max(b.frames), frame, end, loop_end)
}

/// A voice's stem mix: the stems, the mix of the side that plays, and of the side going out of a switch
/// (`prev_coef` empty: it had the same mix).
#[derive(Clone, Copy)]
struct StemMix<'a> {
    pcm: &'a [View],
    coef: &'a [f32],
    base: f32,
    prev_coef: &'a [f32],
    prev_base: f32,
}

/// What a voice gives at `pos` on channel `c`: each side of its switch (blended by `fade`), crossing into
/// its loop's head over the seam, with its stem mix added to the side that is a slot.
#[allow(clippy::too_many_arguments)]
#[inline(always)]
fn mixed(cur: TapView, prev: TapView, cur_stems: bool, prev_stems: bool, loop_: Option<LoopRange>, seam: i64, stems: StemMix, pos: i64, c: usize, fade: f32, end: i64) -> f32 {
    let loop_end = loop_.map_or(i64::MAX, |l| l.hi);
    let mut sm = 0.0f32;
    let mut sf = 0i64;
    if let Some(l) = loop_ {
        if seam > 0 && pos >= l.hi - seam && pos < l.hi {
            let k = pos - (l.hi - seam);
            sm = shape((k + 1) as f32 / (seam + 1) as f32);
            sf = l.lo + k;
        }
    }
    let tap = |t: TapView| -> f32 {
        let x = tap_value(t, pos, c, end, loop_end);
        if sm > 0.0 {
            x * (1.0 - sm) + tap_value(t, sf, c, end, loop_end) * sm
        } else {
            x
        }
    };
    let use_prev = fade > 0.0 && prev_stems;
    let use_stems = cur_stems || use_prev;
    let stem_sum = |coefs: &[f32]| -> f32 {
        let mut sum = 0.0f32;
        // `k` is the stem: it indexes its audio and its level
        #[allow(clippy::needless_range_loop)]
        for k in 0..stems.pcm.len().min(coefs.len()) {
            if coefs[k] == 0.0 {
                continue;
            }
            let mut st = value(stems.pcm[k], pos, c, end, loop_end);
            if sm > 0.0 {
                st = st * (1.0 - sm) + value(stems.pcm[k], sf, c, end, loop_end) * sm;
            }
            sum += coefs[k] * st;
        }
        sum
    };
    let mut x = tap(cur);
    if cur_stems {
        x = stems.base * x + stem_sum(stems.coef);
    }
    if fade > 0.0 {
        let mut px = tap(prev);
        // the side going out with the stem mix it had (empty: the live one)
        if prev_stems {
            px = if stems.prev_coef.is_empty() { stems.base * px + stem_sum(stems.coef) } else { stems.prev_base * px + stem_sum(stems.prev_coef) };
        }
        x = x * (1.0 - fade) + px * fade;
    }
    // level-matched stems added up can pass full scale
    if use_stems {
        x.clamp(-1.0, 1.0)
    } else {
        x
    }
}

/// The state behind its lock: held by the render thread for one buffer, and by a control thread for one
/// short update.
pub struct RenderState {
    s: Mutex<S>,
}

impl Default for RenderState {
    fn default() -> RenderState {
        RenderState::new()
    }
}

impl RenderState {
    pub fn new() -> RenderState {
        let state = RenderState { s: Mutex::new(S::default()) };
        // taken once here, so whatever the lock sets up the first time is not left for the render thread
        drop(state.lock());
        state
    }

    fn lock(&self) -> MutexGuard<'_, S> {
        // a panic in a control thread's update leaves numbers, not broken memory: playback goes on
        self.s.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// One update under the lock. Audio must not be released inside `body`: take it out and drop it after.
    pub fn with<T>(&self, body: impl FnOnce(&mut S) -> T) -> T {
        body(&mut self.lock())
    }

    pub fn fade_frames(&self) -> i64 {
        self.with(|s| s.fade_frames)
    }

    pub fn set_fade_frames(&self, frames: i64) {
        self.with(|s| s.fade_frames = frames)
    }

    /// Renders `left.len()` frames (and the same into `right`, when there is one). The only thing it may
    /// wait for is the lock; it allocates nothing and frees nothing.
    pub fn render(&self, left: &mut [f32], mut right: Option<&mut [f32]>) {
        let mut guard = self.lock();
        let s: &mut S = &mut guard;
        let n = left.len();
        let two = right.is_some();
        // a tail owns its audio: it finishes even when every live source is gone. Play pressed before any
        // audio is in waits (silent) for it.
        if !((s.playing && s.length > 0 && s.has(s.active)) || s.tailing()) {
            left.fill(0.0);
            if let Some(r) = right.as_deref_mut() {
                r.fill(0.0);
            }
            return;
        }
        let ff = s.fade_frames.max(1);
        let end = s.end_frames;
        let rr = s.ramp_frames.max(1);
        let loop_ = s.loop_;
        let seam = s.seam_of_loop();
        // stems mix into each side of a switch that is a slot (a removed tap is heard as it is); the side
        // going out keeps the mix it had through the fade, decided at the switch
        let cur_stems = s.stems_active() && s.active < SLOT_COUNT;
        let prev_stems = s.prev_stems_on && s.previous < SLOT_COUNT;
        // the live mix moves to its targets whatever is heard (during R too): a slot heard again then has
        // the mix asked for, not an old solo
        let stems_gliding = s.stems_active();
        // the slot playing at its gliding level; the side going out at the level it had
        let slot_tap = (s.active < SLOT_COUNT).then_some(s.active);
        let target = slot_tap.map_or(1.0, |t| s.gains[t]);
        let mut level = slot_tap.map_or(1.0, |t| s.gain_now[t]);
        let mut cur = s.tap_view(s.active);
        let mut prev = s.tap_view(s.previous);
        if s.previous < SLOT_COUNT {
            prev.1 = s.prev_gain;
        }
        let step = 1.0 / ff as f32;
        let rise = 1.0 / rr as f32;
        let glide = |v: &mut f32, t: f32| {
            if *v < t {
                *v = t.min(*v + step);
            } else if *v > t {
                *v = t.max(*v - step);
            }
        };
        let tailing = s.tailing();
        let can_play = s.has(s.active);
        let mut live_stems = [View::NONE; STEM_COUNT];
        for (v, p) in live_stems.iter_mut().zip(s.stems.iter()) {
            *v = View::of(p);
        }
        let live_prev_coef = s.prev_stem_coef;
        let live_prev_count = s.prev_stem_count;

        for i in 0..n {
            let mut o0 = 0.0f32;
            let mut o1 = 0.0f32;
            let e = if s.env < 1.0 { shape(s.env) } else { 1.0 };
            let mut held = 0.0f32;
            if tailing {
                for t in s.tails.iter_mut() {
                    if t.left <= 0 {
                        continue;
                    }
                    // one frame of a tail: it goes on round its loop with the blend it had, fading; a tail of
                    // playback rises with it (`e`)
                    if let Some(l) = t.loop_ {
                        if t.pos >= l.hi {
                            t.pos = l.lo + t.seam;
                        }
                    }
                    let w = t.gain * shape(t.left as f32 / rr as f32);
                    let heard = if t.in_playback { w * e } else { w };
                    let fade = if t.fade_left > 0 { t.fade_left as f32 / ff as f32 } else { 0.0 };
                    let mut views = [View::NONE; STEM_COUNT];
                    for (v, p) in views.iter_mut().zip(t.stem_pcm.iter()).take(t.stem_count) {
                        *v = View::of(p);
                    }
                    let mix = StemMix {
                        pcm: &views[..t.stem_count],
                        coef: &t.stem_coef[..t.stem_count],
                        base: t.stem_base,
                        prev_coef: &t.prev_stem_coef[..t.prev_stem_count],
                        prev_base: t.prev_stem_base,
                    };
                    let (tc, tp) = (parts_view(&t.cur), parts_view(&t.prev));
                    o0 += mixed(tc, tp, t.cur_stems, t.prev_stems, t.loop_, t.seam, mix, t.pos, 0, fade, end) * heard;
                    if two {
                        o1 += mixed(tc, tp, t.cur_stems, t.prev_stems, t.loop_, t.seam, mix, t.pos, 1, fade, end) * heard;
                    }
                    t.left -= 1;
                    t.pos += 1;
                    // what it holds of playback
                    held += if t.in_playback { w } else { 0.0 };
                }
            }
            if s.playing && s.length > 0 && can_play {
                if let Some(l) = loop_ {
                    if s.position >= l.hi {
                        s.position = l.lo + seam; // the seam below already played the loop's head under the tail
                        s.wrapped = true;
                    }
                }
                if loop_.is_none() && s.position >= s.length {
                    s.playing = false; // every source has faded out over its last frames
                } else {
                    if slot_tap.is_some() {
                        if s.level_left > 0 {
                            level = target + (s.level_from - target) * s.level_left as f32 / ff as f32;
                            s.level_left -= 1;
                        } else {
                            level = target;
                        }
                        cur.1 = level;
                    }
                    let fade = if s.fade_left > 0 { s.fade_left as f32 / ff as f32 } else { 0.0 };
                    let g = e * (1.0 - held).max(0.0);
                    let mix = StemMix { pcm: &live_stems, coef: &s.coef, base: s.base, prev_coef: &live_prev_coef[..live_prev_count], prev_base: s.prev_stem_base };
                    o0 += mixed(cur, prev, cur_stems, prev_stems, loop_, seam, mix, s.position, 0, fade, end) * g;
                    if two {
                        o1 += mixed(cur, prev, cur_stems, prev_stems, loop_, seam, mix, s.position, 1, fade, end) * g;
                    }
                    if stems_gliding {
                        let bt = s.base_target;
                        glide(&mut s.base, bt);
                        for k in 0..STEM_COUNT {
                            let ct = s.coef_target[k];
                            if s.coef[k] != ct {
                                glide(&mut s.coef[k], ct);
                            }
                        }
                    }
                    if s.fade_left > 0 {
                        s.fade_left -= 1;
                    }
                    if s.env < 1.0 {
                        s.env = (s.env + rise).min(1.0);
                    }
                    s.rendered += 1;
                    s.position += 1;
                }
            }
            left[i] = o0;
            if let Some(r) = right.as_deref_mut() {
                r[i] = o1;
            }
        }
        if let Some(t) = slot_tap {
            s.gain_now[t] = level;
        }
    }
}
