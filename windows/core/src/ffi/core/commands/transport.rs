//! The transport's commands (play, seek, what is heard, the loop, the selection, the meter) and the two
//! that only a headless output takes (`Pump`, `SimulateDeviceChange`).

use serde_json::{json, Value};

use crate::audio::{OutputFormat, SLOT_COUNT, STEM_COUNT};
use crate::error::{CoreError, Result};
use crate::ffi::core::{finite, invalid, pair, Core};

impl Core {
    pub(super) fn play(&self) -> Result<Value> {
        self.with_session(|s| {
            s.transport.play();
            Ok(json!({"playing": s.transport.is_playing(), "output_error": s.player().output_error()}))
        })
    }

    pub(super) fn pause(&self) -> Result<Value> {
        self.with_session(|s| {
            s.transport.stop();
            Ok(json!({"playing": false, "time": s.transport.cursor()}))
        })
    }

    pub(super) fn toggle_play(&self) -> Result<Value> {
        self.with_session(|s| {
            s.transport.toggle_play();
            Ok(json!({"playing": s.transport.is_playing(), "time": s.transport.cursor(), "output_error": s.player().output_error()}))
        })
    }

    pub(super) fn seek(&self, time: f64) -> Result<Value> {
        self.with_session(|s| {
            s.transport.seek(finite("time", time)?);
            Ok(json!({"time": s.transport.cursor(), "looping": s.transport.looping()}))
        })
    }

    pub(super) fn click_to(&self, time: f64) -> Result<Value> {
        self.with_session(|s| {
            s.transport.click_to(finite("time", time)?);
            Ok(json!({"time": s.transport.cursor(), "looping": s.transport.looping()}))
        })
    }

    pub(super) fn go_to_start(&self) -> Result<Value> {
        self.with_session(|s| {
            let _ = s.transport.go_to_start();
            // the view scrolls there at the same zoom: `Viewport::show_start` on the caller's side
            Ok(json!({"time": s.transport.cursor(), "looping": s.transport.looping(), "zoom": "start"}))
        })
    }

    pub(super) fn set_active(&self, slot: usize, difference: bool) -> Result<Value> {
        self.with_session(|s| {
            if slot >= SLOT_COUNT {
                return Err(invalid(format!("slot {slot} (there are {SLOT_COUNT})")));
            }
            let switched = s.transport.set_active(slot, difference);
            Ok(json!({"switched": switched, "active_slot": s.transport.active_slot(), "hearing_removed": s.transport.hearing_removed()}))
        })
    }

    pub(super) fn set_loop(&self, range: Option<[f64; 2]>, looping: Option<bool>) -> Result<Value> {
        self.with_session(|s| {
            match (pair(range)?, looping) {
                (Some(r), on) => {
                    s.transport.set_selection(Some(r));
                    s.transport.set_looping(on.unwrap_or(true));
                }
                (None, on) => s.transport.set_looping(on.unwrap_or(false)),
            }
            Ok(json!({"looping": s.transport.looping(), "loop": s.transport.looping().then(|| s.transport.loop_range()).flatten().map(|(a, b)| [a, b]), "time": s.transport.cursor()}))
        })
    }

    pub(super) fn set_selection(&self, range: Option<[f64; 2]>) -> Result<Value> {
        self.with_session(|s| {
            s.transport.set_selection(pair(range)?);
            Ok(json!({"looping": s.transport.looping()}))
        })
    }

    pub(super) fn set_mark(&self, range: Option<[f64; 2]>) -> Result<Value> {
        self.with_session(|s| {
            s.transport.set_mark(pair(range)?);
            Ok(json!({"looping": s.transport.looping()}))
        })
    }

    pub(super) fn set_loudness_match(&self, on: bool) -> Result<Value> {
        self.with_session(|s| {
            s.transport.set_loudness_match(on);
            Ok(json!({"gains": s.transport.applied_gains().to_vec()}))
        })
    }

    pub(super) fn set_speed(&self, rate: f64) -> Result<Value> {
        self.with_session(|s| {
            s.player().set_rate(finite("rate", rate)? as f32);
            Ok(json!({"speed": s.player().rate()}))
        })
    }

    pub(super) fn set_band_solo(&self, band: Option<[f64; 2]>) -> Result<Value> {
        self.with_session(|s| {
            let band = pair(band)?;
            if band.is_some_and(|(lo, hi)| !(lo > 0.0) || !(hi > lo)) {
                return Err(invalid("a band needs 0 < low < high (Hz)"));
            }
            s.player().set_band(band);
            Ok(json!({"band": s.player().soloed_band().map(|(a, b)| [a, b])}))
        })
    }

    pub(super) fn set_stem_mix(&self, solo: Vec<usize>, mute: Vec<usize>) -> Result<Value> {
        self.with_session(|s| {
            if let Some(bad) = solo.iter().chain(&mute).find(|i| **i >= STEM_COUNT) {
                return Err(invalid(format!("stem {bad} (there are {STEM_COUNT})")));
            }
            let shaped = !solo.is_empty() || !mute.is_empty();
            if shaped && s.app.active_slot() != 0 {
                s.app.set_active(0, &mut s.transport);
            }
            s.transport.set_stems(&solo, &mute);
            s.app.session_dirty = true;
            s.app.write_session_if_needed(&s.transport);
            Ok(json!({"active_slot": s.transport.active_slot()}))
        })
    }

    pub(super) fn set_playhead_offset(&self, ms: i64) -> Result<Value> {
        self.with_session(|s| {
            s.player().set_playhead_offset_ms(ms);
            Ok(json!({"playhead_offset_ms": s.player().playhead_offset_ms()}))
        })
    }

    pub(super) fn set_easy(&self, on: bool) -> Result<Value> {
        self.with_session(|s| {
            s.transport.set_easy(on);
            s.transport.selection_changed();
            Ok(json!({}))
        })
    }

    pub(super) fn levels_at(&self, time: Option<f64>) -> Result<Value> {
        self.with_session(|s| {
            let t = match time {
                Some(t) => finite("time", t)?,
                None => s.transport.cursor(),
            };
            Ok(json!({"levels": s.transport.levels_at(t)}))
        })
    }

    pub(super) fn get_state(&self) -> Result<Value> {
        let inner = self.lock();
        let mut live_ids = std::collections::HashSet::<u64>::new();
        let mut session_queued_renders = 0usize;
        let mut session_pending_unarchives = 0usize;
        let mut rendering_active = false;
        if let Some(s) = inner.session.as_ref() {
            live_ids.extend(s.app_jobs.keys().copied());
            session_queued_renders = s.app.queued_render_count();
            session_pending_unarchives = s.app.pending_unarchive.len();
            rendering_active = s.app.rendering_mark_id().is_some();
        }
        let mut detached_pending_marks = 0usize;
        for q in &inner.detached_renders {
            if let Some(id) = q.active_job {
                live_ids.insert(id);
            }
            detached_pending_marks += q.pending_marks.len();
        }
        let pending_unarchives = inner.pending_unarchive.len() + session_pending_unarchives;
        // Strict lock order: inner -> (retake_jobs | shared.jobs), never held together.
        {
            let retake = self.retake_jobs.lock().unwrap_or_else(|e| e.into_inner());
            live_ids.extend(retake.keys().copied());
        }
        {
            let jobs = self.shared.jobs.lock().unwrap_or_else(|e| e.into_inner());
            live_ids.extend(jobs.keys().copied());
        }
        let live_jobs = live_ids.len().max(usize::from(rendering_active))
            + session_queued_renders
            + detached_pending_marks
            + pending_unarchives;
        let mut state = if let Some(beat) = &inner.beat {
            beat.state_json()
        } else {
            match &inner.session { Some(s) => s.state(), None => json!({"project": null}) }
        };
        if let Some(map) = state.as_object_mut() {
            map.insert("live_jobs".into(), json!(live_jobs));
        }
        Ok(state)
    }

    pub(super) fn pump(&self, frames: usize) -> Result<Value> {
        if frames > 1 << 22 {
            return Err(invalid(format!("{frames} frames at once")));
        }
        let mut inner = self.lock();
        if let Some(beat) = inner.beat.as_mut() {
            let out = beat.pump(frames).ok_or_else(|| invalid("Pump is for a headless output, after BeatPlay"))?;
            let peak = out.iter().fold(0.0f32, |m, v| m.max(v.abs()));
            let time = beat.mixer.lock().unwrap_or_else(|e| e.into_inner()).snapshot().time;
            Ok(json!({"frames": frames, "peak": peak, "time": time}))
        } else {
            let s = inner.session.as_ref().ok_or(CoreError::NoProject)?;
            let out = s.player().pump(frames).ok_or_else(|| invalid("Pump is for a headless output, after Play"))?;
            let peak = out.iter().fold(0.0f32, |m, v| m.max(v.abs()));
            Ok(json!({"frames": frames, "peak": peak, "time": s.player().current_time()}))
        }
    }

    pub(super) fn simulate_device_change(&self, sample_rate: f64, channels: usize) -> Result<Value> {
        if !(sample_rate > 0.0) || !(1..=8).contains(&channels) {
            return Err(invalid(format!("a device of {sample_rate} Hz and {channels} channels")));
        }
        let mut inner = self.lock();
        let format = OutputFormat { sample_rate, channels };
        if let Some(beat) = inner.beat.as_mut() {
            if !beat.simulate_device_change(format) { return Err(invalid("SimulateDeviceChange is for a headless output, after BeatPlay")); }
            Ok(json!({"device_changes": 1}))
        } else if let Some(s) = inner.session.as_ref() {
            if !s.player().simulate_device_change(format) { return Err(invalid("SimulateDeviceChange is for a headless output, after Play")); }
            Ok(json!({"device_changes": s.player().device_changes()}))
        } else { Err(CoreError::NoProject) }
    }
}
