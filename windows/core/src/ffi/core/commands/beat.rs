//! The beat editor's commands: the transport of its mixer, the document's edits (each one undoable), its
//! proposals, and what leaves it (a bounce, a song, MIDI through the engine).

use std::path::Path;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::error::Result;
use crate::ffi::core::{invalid, Core};

/// Beat editor commands use the same JSON entry point as Song commands and keep the C ABI version unchanged.
#[derive(Debug, Deserialize)]
#[serde(tag = "type", deny_unknown_fields)]
pub enum BeatCommand {
    GetBeatState,
    BeatPlay,
    BeatPause,
    BeatTogglePlay,
    BeatSeek { time: f64 },
    BeatSetLoop { #[serde(default)] range: Option<[f64; 2]>, #[serde(default)] looping: Option<bool> },
    BeatSetMetronome { on: bool },
    BeatSetTempo { tempo: f64 },
    BeatSetSwing { swing: f64 },
    BeatSetKey { root: i64, mode: String },
    BeatSetHumanize { on: bool },
    BeatSetRoom { amount: f64 },
    BeatToggleHit { section_id: String, track_id: String, step: usize },
    BeatSetHitVelocity { section_id: String, track_id: String, step: usize, #[serde(default)] vel: Option<f64> },
    BeatSetTrackMix { row_id: String, #[serde(default)] gain_db: Option<f64>, #[serde(default)] pan: Option<f64>,
        #[serde(default)] mute: Option<bool>, #[serde(default)] solo: Option<bool>, #[serde(default)] room_send: Option<f64> },
    BeatSetTrackSound { row_id: String, sound: String },
    BeatSetKeys { #[serde(default)] sound: Option<String>, #[serde(default)] rhythm: Option<String>, #[serde(default)] gain_db: Option<f64>,
        #[serde(default)] pan: Option<f64>, #[serde(default)] room_send: Option<f64>, #[serde(default)] muted: Option<bool> },
    BeatSetBass { #[serde(default)] sound: Option<String>, #[serde(default)] rhythm: Option<String>, #[serde(default)] gain_db: Option<f64>,
        #[serde(default)] pan: Option<f64>, #[serde(default)] room_send: Option<f64>, #[serde(default)] muted: Option<bool> },
    BeatAddSection { #[serde(default)] name: Option<String>, #[serde(default)] bars: Option<i64>, #[serde(default)] preset: Option<String> },
    BeatRemoveSection { id: String },
    BeatDuplicateSection { id: String },
    BeatMoveSection { id: String, delta: i64 },
    BeatSetSection { id: String, #[serde(default)] name: Option<String>, #[serde(default)] bars: Option<i64>,
        #[serde(default)] pattern_bars: Option<i64>, #[serde(default)] chords: Option<Vec<Option<String>>> },
    BeatApplyDrumPreset { section_id: String, preset: String },
    BeatAddInstrument { name: String, #[serde(default)] sound: Option<String> },
    BeatSetMidiNote { #[serde(default)] clip_id: Option<String>, track_id: String, note_id: String, pitch: i64, step: f64, len: f64,
        #[serde(default)] vel: Option<f64>, #[serde(default)] start_bar: Option<i64> },
    BeatRemoveMidiNote { clip_id: String, note_id: String },
    BeatAuditionRow { row_id: String },
    BeatUndo,
    BeatRedo,
    BeatApplyProposal { id: String },
    BeatDismissProposal { id: String },
    #[serde(alias = "BeatBounce")]
    BeatBounceWav,
    BeatExportToSong { #[serde(default)] title: Option<String>, #[serde(default)] open_dir: Option<String> },
    BeatImportMidi { paths: Vec<String> },
    BeatExportMidi,
}

impl Core {
    pub(in crate::ffi::core) fn run_beat(&self, command: BeatCommand) -> Result<Value> {
        use BeatCommand as B;
        match command {
            B::GetBeatState => self.with_beat(|b| Ok(b.state_json())),
            B::BeatPlay => self.with_beat(|b| {
                b.play(self.kind.clone())?;
                Ok(json!({"playing": true, "state": b.state_json()}))
            }),
            B::BeatPause => self.with_beat(|b| {
                b.mixer.lock().unwrap_or_else(|e| e.into_inner()).pause();
                Ok(json!({"playing": false, "time": b.mixer.lock().unwrap_or_else(|e| e.into_inner()).snapshot().time}))
            }),
            B::BeatTogglePlay => self.with_beat(|b| {
                if b.mixer.lock().unwrap_or_else(|e| e.into_inner()).is_playing() {
                    b.mixer.lock().unwrap_or_else(|e| e.into_inner()).pause();
                } else { b.play(self.kind.clone())?; }
                Ok(json!({"playing": b.mixer.lock().unwrap_or_else(|e| e.into_inner()).is_playing()}))
            }),
            B::BeatSeek { time } => self.with_beat(|b| {
                if !time.is_finite() { return Err(invalid("beat seek time is not finite")); }
                let mut mixer = b.mixer.lock().unwrap_or_else(|e| e.into_inner());
                mixer.seek(time);
                Ok(json!({"time": mixer.snapshot().time}))
            }),
            B::BeatSetLoop { range, looping } => self.with_beat(|b| {
                let mut mixer = b.mixer.lock().unwrap_or_else(|e| e.into_inner());
                mixer.set_loop(range, looping);
                Ok(json!({"looping": mixer.is_looping(), "range": range}))
            }),
            B::BeatSetMetronome { on } => self.with_beat(|b| {
                b.mixer.lock().unwrap_or_else(|e| e.into_inner()).set_metronome(on);
                Ok(json!({"metronome": on}))
            }),
            B::BeatSetTempo { tempo } => self.with_beat(|b| { b.set_tempo(tempo)?; Ok(json!({"tempo": b.doc.tempo})) }),
            B::BeatSetSwing { swing } => self.with_beat(|b| { b.set_swing(swing)?; Ok(json!({"swing": b.doc.swing})) }),
            B::BeatSetKey { root, mode } => self.with_beat(|b| { b.set_key(root, &mode)?; Ok(json!({"key": b.doc.key})) }),
            B::BeatSetHumanize { on } => self.with_beat(|b| { b.set_humanize(on)?; Ok(json!({"humanize": b.doc.humanize})) }),
            B::BeatSetRoom { amount } => self.with_beat(|b| { b.set_room(amount)?; Ok(json!({"room": b.doc.room})) }),
            B::BeatToggleHit { section_id, track_id, step } => self.with_beat(|b| {
                b.toggle_hit(&section_id, &track_id, step)?;
                Ok(json!({"beat": b.doc}))
            }),
            B::BeatSetHitVelocity { section_id, track_id, step, vel } => self.with_beat(|b| {
                b.set_hit_velocity(&section_id, &track_id, step, vel)?;
                Ok(json!({"beat": b.doc}))
            }),
            B::BeatSetTrackMix { row_id, gain_db, pan, mute, solo, room_send } => self.with_beat(|b| {
                b.set_track_mix(&row_id, gain_db, pan, mute, solo, room_send)?;
                Ok(json!({"row_id": row_id, "beat": b.doc}))
            }),
            B::BeatSetTrackSound { row_id, sound } => self.with_beat(|b| {
                b.set_track_sound(&row_id, &sound)?; Ok(json!({"row_id": row_id, "sound": sound}))
            }),
            B::BeatSetKeys { sound, rhythm, gain_db, pan, room_send, muted } => self.with_beat(|b| {
                b.set_keys(sound, rhythm, gain_db, pan, room_send, muted)?; Ok(json!({"keys": b.doc.keys}))
            }),
            B::BeatSetBass { sound, rhythm, gain_db, pan, room_send, muted } => self.with_beat(|b| {
                b.set_bass(sound, rhythm, gain_db, pan, room_send, muted)?; Ok(json!({"bass": b.doc.bass}))
            }),
            B::BeatAddSection { name, bars, preset } => self.with_beat(|b| {
                let id = b.add_section(name, bars, preset.as_deref())?; Ok(json!({"id": id, "beat": b.doc}))
            }),
            B::BeatRemoveSection { id } => self.with_beat(|b| { b.remove_section(&id)?; Ok(json!({"beat": b.doc})) }),
            B::BeatDuplicateSection { id } => self.with_beat(|b| {
                let (new_id, cloned_clips) = b.duplicate_section(&id)?;
                let clip_map: serde_json::Map<String, Value> = cloned_clips
                    .into_iter()
                    .map(|(src, dst)| (src, json!(dst)))
                    .collect();
                Ok(json!({"id": new_id, "cloned_clips": clip_map, "beat": b.doc}))
            }),
            B::BeatMoveSection { id, delta } => self.with_beat(|b| {
                b.move_section(&id, delta)?; Ok(json!({"beat": b.doc}))
            }),
            B::BeatSetSection { id, name, bars, pattern_bars, chords } => self.with_beat(|b| {
                b.set_section(&id, name, bars, pattern_bars, chords)?; Ok(json!({"beat": b.doc}))
            }),
            B::BeatApplyDrumPreset { section_id, preset } => self.with_beat(|b| {
                b.apply_drum_preset(&section_id, &preset)?; Ok(json!({"beat": b.doc}))
            }),
            B::BeatAddInstrument { name, sound } => self.with_beat(|b| {
                let id = b.add_instrument(name, sound)?; Ok(json!({"id": id, "beat": b.doc}))
            }),
            B::BeatSetMidiNote { clip_id, track_id, note_id, pitch, step, len, vel, start_bar } => self.with_beat(|b| {
                if !step.is_finite() || !len.is_finite() || vel.is_some_and(|v| !v.is_finite()) { return Err(invalid("MIDI note contains a non-finite number")); }
                let note = crate::model::beat::MidiNote { id: note_id, pitch: pitch.clamp(21, 108), step: step.max(0.0), len: len.clamp(0.25, 64.0),
                    vel: vel.unwrap_or(0.85).clamp(0.05, 1.0), extra: Default::default() };
                let id = b.set_midi_note(clip_id, track_id, note, start_bar)?; Ok(json!({"clip_id": id, "beat": b.doc}))
            }),
            B::BeatRemoveMidiNote { clip_id, note_id } => self.with_beat(|b| { b.remove_midi_note(&clip_id, &note_id)?; Ok(json!({"beat": b.doc})) }),
            B::BeatAuditionRow { row_id } => self.with_beat(|b| {
                let playing = b.audition_row(&row_id, self.kind.clone())?;
                Ok(json!({"row_id": row_id, "playing": playing}))
            }),
            B::BeatUndo => self.with_beat(|b| Ok(json!({"changed": b.undo_once()?}))),
            B::BeatRedo => self.with_beat(|b| Ok(json!({"changed": b.redo_once()?}))),
            B::BeatApplyProposal { id } => self.with_beat(|b| { b.handle_proposal(&id, true)?; Ok(json!({"handled": id, "applied": true})) }),
            B::BeatDismissProposal { id } => self.with_beat(|b| { b.handle_proposal(&id, false)?; Ok(json!({"handled": id, "applied": false})) }),
            B::BeatBounceWav => {
                let (root, doc) = self.with_beat(|b| Ok((b.root.clone(), b.doc.clone())))?;
                crate::beat::bounce::bounce_wav_from(&root, &doc)
            }
            B::BeatExportToSong { title, open_dir } => {
                let (root, meta, doc) = self.with_beat(|b| Ok((b.root.clone(), b.meta.clone(), b.doc.clone())))?;
                crate::beat::bounce::export_to_song_from(&root, &meta, &doc, title.as_deref(), open_dir.as_deref().map(Path::new))
            }
            B::BeatImportMidi { paths } => {
                let root = self.with_beat(|b| Ok(b.root.clone()))?;
                let mut args = vec!["beat-import-midi".to_string()];
                args.extend(paths);
                args.push("--project".into()); args.push(root.to_string_lossy().into_owned());
                self.run_engine(args, None, None)
            }
            B::BeatExportMidi => {
                let root = self.with_beat(|b| Ok(b.root.clone()))?;
                self.run_engine(vec!["beat-midi".into(), root.to_string_lossy().into_owned()], None, None)
            }
        }
    }
}
