//! What the song screen needs of playback, and the transport's side of it.
//!
//! The Mac `AppModel` drives its `Player` directly; here the song screen ([`super::SongApp`]) drives a
//! [`Deck`], so its rules can be tested over a real [`Transport`] (headless player, audio made in memory) and
//! the C ABI hands it the transport of the open project.
//!
//! One thing is simpler than on the Mac: a move and the switch it causes reach the player as two calls here
//! (`seek`, then `set_active`), where the Mac app hands them over in one (`moving`). Both calls take the
//! player's lock and nothing renders between them that a person could hear as anything but the switch.

use crate::audio::transport::Transport;
use crate::audio::{removed, SLOT_COUNT};

pub trait Deck {
    fn cursor(&self) -> f64;
    fn is_playing(&self) -> bool;
    fn looping(&self) -> bool;
    fn toggle_play(&mut self);
    fn stop(&mut self);
    fn seek(&mut self, t: f64);
    fn set_selection(&mut self, range: Option<(f64, f64)>);
    /// The open marker's span (start = end for a point), for its loop.
    fn set_mark(&mut self, span: Option<(f64, f64)>);
    fn set_easy(&mut self, easy: bool);
    fn set_pad_short_loop(&mut self, pad: bool);
    fn set_looping(&mut self, on: bool);
    /// 이 대역만 듣기: the band soloed (Hz), or none.
    fn set_band(&mut self, band: Option<(f64, f64)>);
    /// Whether a slot has audio in the player.
    fn has_audio(&self, slot: usize) -> bool;
    /// Switch to a slot (its difference with `difference`). False when it did not switch.
    fn set_active(&mut self, slot: usize, difference: bool) -> bool;
    /// What the player plays now: a slot, or `removed(slot)` (≥ SLOT_COUNT) for a difference.
    fn active_tap(&self) -> usize;
    /// What is heard was copied to `slot`: hear it from there, no crossfade.
    fn move_active(&mut self, slot: usize, difference: bool) -> bool;
    /// One slot's audio into another (the same samples).
    fn copy_source(&mut self, from: usize, to: usize) -> bool;
    fn clear_source(&mut self, slot: usize);
    /// Some instruments are soloed or muted (the original's stems play instead of what is heard).
    fn stems_shaped(&self) -> bool;
    /// Lets every instrument be heard again. True when some were soloed or muted.
    fn hear_all_stems(&mut self) -> bool;
    /// Unloads all stem audio and clears solo/mute state.
    fn clear_stems(&mut self) {}
    fn soloed_stem_indices(&self) -> Vec<usize> {
        Vec::new()
    }
    fn muted_stem_indices(&self) -> Vec<usize> {
        Vec::new()
    }
}

impl Deck for Transport {
    fn cursor(&self) -> f64 {
        Transport::cursor(self)
    }

    fn is_playing(&self) -> bool {
        // the player's own state: the one shown follows a tick later (a song that just ended still shows playing)
        self.player().is_playing()
    }

    fn looping(&self) -> bool {
        Transport::looping(self)
    }

    fn toggle_play(&mut self) {
        Transport::toggle_play(self)
    }

    fn stop(&mut self) {
        Transport::stop(self)
    }

    fn seek(&mut self, t: f64) {
        Transport::seek(self, t)
    }

    fn set_selection(&mut self, range: Option<(f64, f64)>) {
        Transport::set_selection(self, range)
    }

    fn set_mark(&mut self, span: Option<(f64, f64)>) {
        Transport::set_mark(self, span)
    }

    fn set_easy(&mut self, easy: bool) {
        Transport::set_easy(self, easy);
        self.selection_changed();
    }

    fn set_pad_short_loop(&mut self, pad: bool) {
        Transport::set_pad_short_loop(self, pad);
        self.selection_changed();
    }

    fn set_looping(&mut self, on: bool) {
        Transport::set_looping(self, on)
    }

    fn set_band(&mut self, band: Option<(f64, f64)>) {
        self.player().set_band(band.filter(|(lo, hi)| *lo > 0.0 && hi > lo));
    }

    fn has_audio(&self, slot: usize) -> bool {
        slot < SLOT_COUNT && self.player().source(slot).is_some()
    }

    fn set_active(&mut self, slot: usize, difference: bool) -> bool {
        Transport::set_active(self, slot, difference)
    }

    fn active_tap(&self) -> usize {
        self.player().active()
    }

    fn move_active(&mut self, slot: usize, difference: bool) -> bool {
        Transport::move_active(self, slot, difference)
    }

    fn copy_source(&mut self, from: usize, to: usize) -> bool {
        Transport::copy_source(self, from, to)
    }

    fn clear_source(&mut self, slot: usize) {
        Transport::clear_source(self, slot)
    }

    fn stems_shaped(&self) -> bool {
        Transport::stems_shaped(self)
    }

    fn hear_all_stems(&mut self) -> bool {
        let shaped = self.stems_shaped();
        if shaped {
            Transport::hear_all_stems(self);
        }
        shaped
    }

    fn clear_stems(&mut self) {
        for i in 0..crate::audio::STEM_COUNT {
            self.set_stem(i, None);
        }
        Transport::hear_all_stems(self);
    }

    fn soloed_stem_indices(&self) -> Vec<usize> {
        Transport::soloed_indices(self)
    }

    fn muted_stem_indices(&self) -> Vec<usize> {
        Transport::muted_indices(self)
    }
}

/// The tap a slot is heard by (its difference with `difference`).
pub fn tap(slot: usize, difference: bool) -> usize {
    if difference {
        removed(slot)
    } else {
        slot
    }
}
