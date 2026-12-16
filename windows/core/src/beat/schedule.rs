use std::collections::BTreeMap;

use crate::model::beat::{BeatDocument, Chord, StepHit};

pub const SAMPLE_RATE: u32 = 48_000;
pub const MAX_EVENTS: usize = 1_000_000;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScheduledEvent {
    pub frame: u64,
    pub row_idx: usize,
    pub is_drum: bool,
    /// MIDI pitch for melodic voices; zero for a drum trigger.
    pub pitch_or_drum: i32,
    pub velocity: f32,
    pub duration_frames: u64,
    pub freq_hz: f32,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Schedule {
    pub events: Vec<ScheduledEvent>,
    pub rows: Vec<String>,
    pub total_frames: u64,
    pub frames_per_bar: f64,
}

impl Schedule {
    pub fn compile(doc: &BeatDocument) -> Schedule {
        Self::from_sanitized(&doc.clone().sanitized())
    }

    pub(super) fn from_sanitized(doc: &BeatDocument) -> Schedule {
        let mut rows: Vec<String> = doc.tracks.iter().map(|t| t.id.clone()).collect();
        rows.push("keys".into());
        rows.push("bass".into());
        rows.extend(doc.instruments.as_deref().unwrap_or_default().iter().map(|x| x.id.clone()));
        let row_index: BTreeMap<String, usize> = rows.iter().cloned().enumerate().map(|(i, id)| (id, i)).collect();
        let frames_per_beat = SAMPLE_RATE as f64 * 60.0 / doc.tempo;
        let frames_per_bar = frames_per_beat * 4.0;
        let frames_per_step = frames_per_bar / 16.0;
        let total_frames = (frames_per_bar * doc.total_bars() as f64).round().max(1.0) as u64;
        let mut events = Vec::with_capacity(4096);
        let mut section_start_bar = 0i64;

        for section in &doc.sections {
            let section_bars = section.bars.max(1);
            let pattern_bars = section.pattern.bars.clamp(1, 4);
            for bar in 0..section_bars {
                let global_bar = section_start_bar + bar;
                let section_frame = (global_bar as f64 * frames_per_bar).round() as i64;
                let pattern_bar = bar % pattern_bars;
                let fill = section.fills.as_deref().unwrap_or_default().iter()
                    .find(|f| bar >= f.start_bar && bar < f.start_bar + f.bars);
                let muted: Vec<&str> = section.mute.iter().map(String::as_str).collect();
                for (row, hits) in &section.pattern.hits {
                    if muted.contains(&row.as_str()) { continue; }
                    let Some(&row_idx) = row_index.get(row) else { continue; };
                    if fill.is_some_and(|f| f.replace && f.hits.contains_key(row)) { continue; }
                    for hit in hits.iter().filter(|h| h.step / 16 == pattern_bar) {
                        push_hit(&mut events, hit, section_frame, frames_per_step,
                                 doc.swing, doc.humanize, doc.seed, row_idx, drum_frequency(doc, row), MAX_EVENTS);
                    }
                }
                if let Some(fill) = fill {
                    // A fill can introduce a row that the underlying pattern never plays.
                    for (row, hits) in &fill.hits {
                        if muted.contains(&row.as_str()) { continue; }
                        let Some(&row_idx) = row_index.get(row) else { continue };
                        for hit in hits.iter().filter(|h| h.step / 16 == bar - fill.start_bar) {
                            push_hit(&mut events, hit, section_frame, frames_per_step, doc.swing, doc.humanize,
                                     doc.seed ^ 0x51ed, row_idx, drum_frequency(doc, row), MAX_EVENTS);
                        }
                    }
                }
                let chord = section.chords.get((bar as usize) % section.chords.len()).and_then(|c| c.as_deref()).and_then(Chord::parse);
                // Global mutes are live row controls. Keep the events for an in-place unmute.
                if !muted.contains(&"keys") {
                    if let Some(chord) = chord.as_ref().filter(|c| c.root.is_some()) {
                        let idx = row_index["keys"];
                        schedule_keys(&mut events, chord, &doc.keys.rhythm, section_frame, frames_per_step, idx, doc.humanize, doc.seed ^ global_bar, MAX_EVENTS);
                    }
                }
                if !muted.contains(&"bass") {
                    if let Some(chord) = chord.as_ref().filter(|c| c.root.is_some()) {
                        let idx = row_index["bass"];
                        schedule_bass(&mut events, chord, doc, section_frame, frames_per_step, idx, doc.humanize, doc.seed ^ global_bar.wrapping_mul(13), MAX_EVENTS);
                    }
                }
            }
            section_start_bar += section_bars;
        }

        if let Some(clips) = &doc.clips {
            for clip in clips.iter().filter(|c| c.muted != Some(true)) {
                let Some(&row_idx) = row_index.get(&clip.track_id) else { continue; };
                let clip_start = clip.start_bar.max(0) as f64 * 16.0;
                let clip_len = clip.bars.max(1) as f64 * 16.0;
                let loop_steps = clip.loop_bars.unwrap_or(clip.bars).max(1) as f64 * 16.0;
                for repeat in 0..((clip_len / loop_steps).ceil() as usize).min(64) {
                    for note in &clip.notes {
                        let step = clip_start + repeat as f64 * loop_steps + note.step;
                        if step >= clip_start + clip_len || step >= doc.total_bars() as f64 * 16.0 { continue; }
                        let frame = (step * frames_per_step).round().max(0.0) as u64;
                        let pitch = note.pitch.clamp(0, 127) as i32;
                        let mut velocity = note.vel.clamp(0.05, 1.0) as f32;
                        let mut jitter = 0i64;
                        if doc.humanize {
                            let r = random01(doc.seed ^ note.id.bytes().map(i64::from).sum::<i64>(), frame);
                            jitter = ((r * 2.0 - 1.0) * SAMPLE_RATE as f64 * 0.004).round() as i64;
                            velocity = (velocity * (0.97 + random01(doc.seed, frame ^ 0xa5a5) as f32 * 0.06)).clamp(0.05, 1.0);
                        }
                        let frame = (frame as i64 + jitter).max(0) as u64;
                        events.push(ScheduledEvent { frame, row_idx, is_drum: false, pitch_or_drum: pitch, velocity,
                            duration_frames: (note.len.max(0.25) * frames_per_step).round() as u64,
                            freq_hz: midi_frequency(pitch) });
                        if events.len() >= MAX_EVENTS { break; }
                    }
                }
            }
        }
        events.sort_by(|a, b| a.frame.cmp(&b.frame).then(a.row_idx.cmp(&b.row_idx)));
        Schedule { events, rows, total_frames, frames_per_bar }
    }
}

#[allow(clippy::too_many_arguments)]
fn push_hit(events: &mut Vec<ScheduledEvent>, hit: &StepHit, bar_frame: i64,
            frames_per_step: f64, swing: f64, humanize: bool, seed: i64, row_idx: usize, freq_hz: f32,
            max_events: usize) {
    if events.len() >= max_events || random01(seed, hit.step as u64) > hit.prob.unwrap_or(1.0) { return; }
    let ratchet = hit.ratchet.unwrap_or(1).clamp(1, 8);
    for n in 0..ratchet {
        let step = hit.step % 16;
        let swing_frames = if step % 2 == 1 { (swing - 0.5) * 2.0 * frames_per_step } else { 0.0 };
        let offset_frames = hit.offset.unwrap_or(0.0) * frames_per_step;
        let human_frames = if humanize { (random01(seed.wrapping_add(17), (hit.step * 11 + n) as u64) - 0.5) * SAMPLE_RATE as f64 * 0.004 } else { 0.0 };
        let frame = (bar_frame as f64 + (step as f64 * frames_per_step) + swing_frames + offset_frames
            + n as f64 * frames_per_step / ratchet as f64 + human_frames).round().max(0.0) as u64;
        events.push(ScheduledEvent { frame, row_idx, is_drum: true, pitch_or_drum: 0,
            velocity: (hit.vel.clamp(0.05, 1.0) * (1.0 - n as f64 / (ratchet as f64 * 12.0))) as f32,
            duration_frames: (frames_per_step * 0.9 / ratchet as f64).round() as u64, freq_hz });
        if events.len() >= max_events { break; }
    }
}

#[allow(clippy::too_many_arguments)]
fn schedule_keys(events: &mut Vec<ScheduledEvent>, chord: &Chord, rhythm: &str, bar_frame: i64,
                 frames_per_step: f64, row_idx: usize, humanize: bool, seed: i64, max_events: usize) {
    let pitches = chord_pitches(chord, 48);
    let starts: &[i64] = match rhythm { "hold" => &[0], "stabs" => &[0,4,8,12], "half" => &[0,8], _ => &[0,10] };
    let len = if rhythm == "hold" { 16.0 } else if rhythm == "stabs" { 1.5 } else if rhythm == "half" { 7.5 } else { 4.0 };
    for &step in starts {
        let frame = bar_frame as f64 + step as f64 * frames_per_step;
        for (i, pitch) in pitches.iter().enumerate() {
            let jitter = if humanize { (random01(seed + i as i64, frame as u64) - 0.5) * 80.0 } else { 0.0 };
            let p = *pitch;
            events.push(ScheduledEvent { frame: (frame + jitter).max(0.0) as u64, row_idx, is_drum: false,
                pitch_or_drum: p, velocity: 0.38, duration_frames: (len * frames_per_step) as u64,
                freq_hz: midi_frequency(p) });
            if events.len() >= max_events { return; }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn schedule_bass(events: &mut Vec<ScheduledEvent>, chord: &Chord, doc: &BeatDocument, bar_frame: i64,
                 frames_per_step: f64, row_idx: usize, humanize: bool, seed: i64, max_events: usize) {
    let root = chord.root.unwrap_or(0) as i32;
    let starts: Vec<i64> = match doc.bass.rhythm.as_str() {
        "half" => vec![0,8], "eighth" => (0..16).step_by(2).collect(),
        "kick" => {
            let kicks: Vec<i64> = doc.sections.iter().flat_map(|s| s.pattern.hits.get("kick").into_iter().flatten())
                .map(|h| h.step % 16).collect();
            if kicks.is_empty() { vec![0,8] } else { kicks }
        }
        _ => vec![0],
    };
    for (i, step) in starts.into_iter().enumerate() {
        let pitch = 36 + root + chord_intervals(&chord.quality).first().copied().unwrap_or(0);
        let frame = bar_frame as f64 + step as f64 * frames_per_step;
        let jitter = if humanize { (random01(seed, frame as u64) - 0.5) * 60.0 } else { 0.0 };
        events.push(ScheduledEvent { frame: (frame + jitter).max(0.0) as u64, row_idx, is_drum: false, pitch_or_drum: pitch,
            velocity: 0.72, duration_frames: (frames_per_step * if doc.bass.rhythm == "eighth" { 1.8 } else { 7.5 }) as u64,
            freq_hz: midi_frequency(pitch) });
        if events.len() >= max_events { return; }
        let _ = i;
    }
}

fn chord_pitches(chord: &Chord, base: i32) -> Vec<i32> {
    let Some(root) = chord.root else { return vec![]; };
    let intervals = chord_intervals(&chord.quality);
    let use_root = intervals.len() < 5;
    let mut notes: Vec<i32> = intervals.iter().enumerate().filter_map(|(i, step)| {
        if !use_root && (i == 0 || (intervals.len() >= 5 && chord.quality == "13" && i == 1)) { None }
        else { Some(base + root as i32 + *step) }
    }).collect();
    while notes.len() > 4 { notes.remove(0); }
    notes
}

fn chord_intervals(quality: &str) -> Vec<i32> {
    match quality {
        "m" => vec![0,3,7], "7" => vec![0,4,7,10], "maj7" => vec![0,4,7,11], "m7" => vec![0,3,7,10],
        "m7b5" => vec![0,3,6,10], "dim" => vec![0,3,6], "sus4" => vec![0,5,7], "sus2" => vec![0,2,7],
        "6" => vec![0,4,7,9], "m6" => vec![0,3,7,9], "add9" => vec![0,4,7,14], "9" => vec![0,4,7,10,14],
        "maj9" => vec![0,4,7,11,14], "m9" => vec![0,3,7,10,14], "13" => vec![0,4,10,14,21], _ => vec![0,4,7],
    }
}

fn random01(seed: i64, index: u64) -> f64 {
    let mut x = (seed as u64) ^ index.wrapping_mul(0x9e37_79b9_7f4a_7c15);
    x ^= x >> 30; x = x.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x ^= x >> 27; x = x.wrapping_mul(0x94d0_49bb_1331_11eb); x ^= x >> 31;
    (x >> 11) as f64 / ((1u64 << 53) as f64)
}

fn midi_frequency(note: i32) -> f32 { 440.0 * 2.0f32.powf((note as f32 - 69.0) / 12.0) }

fn drum_frequency(doc: &BeatDocument, row: &str) -> f32 {
    match doc.tracks.iter().find(|t| t.id == row).map(|t| t.sound.as_str()).unwrap_or(row) {
        "kick" | "808-kick" => 55.0, "tom-hi" => 180.0, "tom-lo" => 100.0, "rim" => 900.0,
        _ => 220.0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::beat::starter_beat;

    #[test]
    fn schedule_is_sorted_stereo_ready_and_repeatable() {
        let doc = starter_beat("boombap");
        let a = Schedule::compile(&doc);
        let b = Schedule::compile(&doc);
        assert_eq!(a, b);
        assert!(a.total_frames > 0 && a.events.len() > 10);
        assert!(a.events.windows(2).all(|w| w[0].frame <= w[1].frame));
    }

    fn drum_frames(pattern_bars: i64, steps: &[i64], fill: bool) -> Vec<u64> {
        let mut doc = starter_beat("default");
        doc.tempo = 120.0; // 96,000 frames per bar and 6,000 per step
        let section = &mut doc.sections[0];
        section.bars = 4;
        section.pattern.bars = pattern_bars;
        section.pattern.hits.clear();
        section.chords = vec![None];
        let hits = steps.iter().map(|&step| StepHit {
            step, vel: 1.0, offset: None, ratchet: None, prob: None, extra: Default::default(),
        }).collect();
        if fill {
            section.fills = Some(vec![crate::model::beat::DrumFill {
                id: "fill".into(), name: String::new(), start_bar: 1, bars: 2,
                hits: BTreeMap::from([("kick".into(), hits)]), replace: true, extra: Default::default(),
            }]);
        } else {
            section.pattern.hits.insert("kick".into(), hits);
        }
        Schedule::compile(&doc).events.into_iter().filter(|e| e.is_drum).map(|e| e.frame).collect()
    }

    #[test]
    fn multi_bar_patterns_add_each_bar_offset_once() {
        assert_eq!(drum_frames(2, &[2, 17], false), [12_000, 102_000, 204_000, 294_000]);
        assert_eq!(drum_frames(4, &[0, 19, 40, 63], false), [0, 114_000, 240_000, 378_000]);
    }

    #[test]
    fn multi_bar_fill_is_relative_to_its_start_bar() {
        assert_eq!(drum_frames(1, &[2, 16, 31], true), [108_000, 192_000, 282_000]);
    }

    #[test]
    fn swing_and_midi_notes_have_sample_locked_frames() {
        let mut doc = starter_beat("default");
        doc.sections[0].pattern.bars = 1;
        doc.sections[0].pattern.hits.clear();
        doc.sections[0].pattern.hits.insert("hat".into(), vec![crate::model::beat::StepHit {
            step: 1, vel: 1.0, offset: None, ratchet: None, prob: None, extra: Default::default(),
        }]);
        doc.sections[0].bars = 1;
        doc.swing = 0.64;
        doc.sections[0].chords = vec![None];
        doc.clips = Some(vec![crate::model::beat::MidiClip {
            id: "clip1".into(), track_id: "lead".into(), name: String::new(), start_bar: 0, bars: 1,
            loop_bars: None, notes: vec![crate::model::beat::MidiNote { id: "note".into(), pitch: 69, step: 0.0, len: 2.0, vel: 0.8, extra: Default::default() }], muted: None, extra: Default::default(),
        }]);
        doc.instruments = Some(vec![crate::model::beat::InstrumentTrack {
            id: "lead".into(), name: "Lead".into(), sound: "lead".into(), gain_db: 0.0, pan: 0.0,
            room_send: 0.2, octave: None, color: None, muted: None, au_instrument: None, extra: Default::default(),
        }]);
        let schedule = Schedule::compile(&doc);
        assert!(schedule.events.iter().any(|e| e.row_idx == 9 && e.pitch_or_drum == 69));
        let hat = schedule.events.iter().find(|e| e.pitch_or_drum == 0).unwrap();
        assert!(hat.frame > (SAMPLE_RATE as f64 * 60.0 / doc.tempo / 4.0) as u64);
    }
}
