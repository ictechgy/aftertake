//! The song screen as JSON (`GetAppState`): everything the WinUI shell draws, in one snapshot.
//!
//! Every text is a [`Text`] as JSON: `{"key": "%lld번 수정본이 없어요", "args": [3], "ko": "3번 수정본이 없어요"}`
//! (a catalogue key the shell looks up in its `.resw` through `strings.manifest.json`, its arguments, and the
//! Korean for a log or a test), `{"text": "…", "ko": "…"}` for words that are not translated (a memo, a lyric),
//! `{"parts": […], "ko": "…"}` for several in a row.

use serde_json::{json, Value};

use super::checklist::codec_encoder_note;
use super::easy::{easy_fixable, easy_short, easy_text, note_keys, EasySound};
use super::folds::TakeLabel;
use super::marks::{cards_for, listen_items, ListenItem, MarkState};
use super::search::SIMILAR_MAX_LENGTH;
use super::{Deck, SongApp};
use crate::audio::{MASTER_SLOT, SLOT_COUNT};
use crate::model::text::{self, Arg, Text};
use crate::model::{Candidate, Mark};

/// A text as JSON (see the module's note).
pub fn text_json(t: &Text) -> Value {
    let mut v = text_body(t);
    v["ko"] = json!(t.korean());
    v
}

fn text_body(t: &Text) -> Value {
    match t {
        Text::Plain(s) => json!({"text": s}),
        Text::Concat(parts) => json!({"parts": parts.iter().map(text_body).collect::<Vec<_>>()}),
        Text::Key { key, default, args } => {
            let args: Vec<Value> = args
                .iter()
                .map(|a| match a {
                    Arg::Text(t) => text_body(t),
                    Arg::Int(n) => json!(n),
                    Arg::Float(f) => json!(f),
                })
                .collect();
            let mut v = json!({"key": key, "args": args});
            if let Some(d) = default {
                v["default"] = json!(d);
            }
            v
        }
    }
}

fn opt_text(t: Option<Text>) -> Value {
    t.as_ref().map_or(Value::Null, text_json)
}

fn pair(r: Option<(f64, f64)>) -> Value {
    r.map_or(Value::Null, |(a, b)| json!([a, b]))
}

impl SongApp {
    fn candidate_json(&self, c: &Candidate) -> Value {
        json!({
            "id": c.id,
            "mark_id": c.mark_id,
            "number": self.number_of(c),
            "key": self.key_of(c),
            "slot": self.play_slot_of(c),
            "loaded": self.play_slot_of(c).is_some_and(|s| self.loaded.contains(&s)),
            "reading": self.play_slot_of(c).is_some_and(|s| self.is_reading(s)),
            "file": c.file,
            "group": c.group,
            "strength": c.strength,
            "archived": self.archived.contains(&c.id),
            "title": text_json(&self.title_of(c)),
            "label": text_json(&text::candidate_label(c)),
            "note": opt_text(text::candidate_note(c)),
            "melody_kept": c.melody.as_ref().and_then(|m| m.kept),
            "melody_changed": c.melody_changed(),
            "seams": c.seams.as_ref().map(Vec::len),
            "stem": c.stem.as_ref().map(|s| &s.part),
            "region": c.region,
            "changed": c.changed,
        })
    }

    fn mark_json(&self, i: usize, m: &Mark) -> Value {
        let state = self.state_of(m);
        let fixes = match state {
            MarkState::Fixes(n) => n,
            _ => 0,
        };
        let e = self.easy_state(m);
        let easy_state = json!({"text": text_json(&e.text), "done": e.done, "kept": e.kept});
        json!({
            "id": m.id,
            "number": i + 1,
            "start": m.start,
            "end": m.end,
            "is_point": m.is_point(),
            "kind": m.kind.raw(),
            "kind_label": text_json(&text::mark_kind_label(m.kind)),
            "amount": m.amount.raw(),
            "note": m.note,
            "status": m.status,
            "chosen": m.chosen_candidate_id,
            "requested": m.requested,
            "request_seen": self.mark_request_seen_by_ai(m),
            "band": pair(m.band()),
            "stem": m.stem,
            "pitch": m.pitch,
            "pitch_part": m.pitch_part,
            "harmonics": m.harmonics,
            "partials_available": self.partials_available(m),
            "source": m.source,
            "state": state.raw(),
            "fixes": fixes,
            "answers": self.answers_to(m),
            "stale": self.stale_chosen_marks.contains(&m.id) || self.chosen_card_fix_is_stale(m),
            "name": text_json(&self.mark_name(m)),
            "place": text_json(&self.describe(m)),
            "easy_state": easy_state,
            "easy_sound": self.easy_sound_of(m).map(|s| s.raw()),
            "easy_outside": self.easy_outside(m).map(|s| s.raw()),
            "making": self.easy_making(m),
            "has_chain": m.chain.is_some(),
            "revision": super::marks::mark_revision(m),
        })
    }

    /// One fixed version's lane on the timeline: its name, where it plays, and where it changed the song.
    fn lane_json(&self, m: &Mark, c: &Candidate, label: TakeLabel) -> Value {
        let slot = self.play_slot_of(c);
        json!({
            "id": c.id,
            "name": text_json(&label.name),
            "sub": opt_text(label.sub),
            "number": self.number_of(c),
            "key": self.key_of(c),
            "slot": slot,
            "loaded": slot.is_some_and(|s| self.loaded.contains(&s)),
            "reading": slot.is_some_and(|s| self.is_reading(s)),
            "chosen": m.chosen_candidate_id.as_deref() == Some(c.id.as_str()),
            "file": c.file,
            // what the slot plays now: while a new render is read in, still the one before it
            "audio_file": slot.and_then(|s| self.loaded_files.get(&s)),
            "region": c.region,
            "changed": c.changed,
            "differs": c.melody.as_ref().and_then(|x| x.differs.as_ref()),
            "sound_removed": c.sound_removed(),
        })
    }

    /// The song's tempo in a line: tempo.json holds every beat of it, which the shell reads by itself.
    fn tempo_json(&self) -> Value {
        self.tempo.as_ref().map_or(Value::Null, |t| {
            json!({
                "bpm": t.bpm,
                "time_signature": t.time_signature,
                "key": t.key.as_ref().map(|k| json!({"root": k.root, "mode": k.mode, "name": k.name, "confidence": k.confidence})),
                "bar_count": t.bars.as_ref().map_or(0, Vec::len),
            })
        })
    }

    /// Which parts have notes, without the notes: a sung contour alone has a value for every 10 ms of the song.
    fn melody_json(&self) -> Value {
        self.melody.as_ref().map_or(Value::Null, |m| {
            let tracks: Vec<Value> = m
                .tracks
                .iter()
                .map(|t| {
                    let (lo, hi) = t.range();
                    json!({
                        "part": t.part, "name": t.name, "label": text_json(&text::part_name(&t.part, &t.name)), "shown": self.note_part.as_deref() == Some(t.part.as_str()),
                        "source": t.source, "note_count": t.notes.len(), "range": [lo, hi],
                    })
                })
                .collect();
            json!({"tracks": tracks})
        })
    }

    /// The open marker's page: its listen rows, cards and lanes.
    fn open_mark_json(&self, m: &Mark) -> Value {
        let shown: Vec<Candidate> = self.shown_candidates(Some(&m.id)).into_iter().cloned().collect();
        let rows: Vec<Value> = listen_items(&shown)
            .iter()
            .map(|item| {
                let members: Vec<Value> = item.members().iter().map(|c| self.candidate_json(c)).collect();
                let kind = match item {
                    ListenItem::Single(_) => "single",
                    ListenItem::Strengths(_) => "strengths",
                };
                json!({"id": item.id(), "kind": kind, "members": members})
            })
            .collect();
        let archived: Vec<Value> = self.archived_candidates(Some(&m.id)).iter().map(|c| self.candidate_json(c)).collect();
        let lanes: Vec<Value> = self.take_lanes().iter().zip(self.take_labels()).map(|(c, l)| self.lane_json(m, c, l)).collect();
        let cards: Vec<Value> = cards_for(m)
            .iter()
            .map(|c| {
                let kind = crate::model::CardKind::from_raw(&c.kind);
                json!({
                    "kind": c.kind, "on": c.on, "amount": c.amount, "cents": c.cents, "shift_ms": c.shift_ms, "formant": c.formant,
                    "ref": c.reference, "offset": c.offset, "active": c.is_active(),
                    "label": kind.map_or(Value::Null, |k| text_json(&text::card_label(k))),
                    "hint": kind.map_or(Value::Null, |k| text_json(&text::card_hint(k, m.band().is_some()))),
                })
            })
            .collect();
        let similar_search = self.search_for(&m.id).map(|sr| {
            let items: Vec<Value> = self
                .suggestions_for(&m.id)
                .iter()
                .map(|s| {
                    json!({
                        "id": s.id,
                        "start": s.start,
                        "end": s.end,
                        "score": s.score,
                        "place": text_json(&self.describe_range(s.start, s.end)),
                        "hearing": self.is_hearing(s.start, s.end),
                    })
                })
                .collect();
            json!({
                "algorithm": sr.algorithm,
                "is_tone": sr.is_tone(),
                "tone_hz": sr.tone_hz,
                "query": sr.query,
                "suggestions": items,
            })
        });
        let donors = self.donor_search_for(m).map(|ds| {
            let items: Vec<Value> = ds
                .donors
                .iter()
                .map(|d| {
                    json!({
                        "id": d.id,
                        "line": d.line,
                        "section": d.section,
                        "text": d.text,
                        "start": d.start,
                        "end": d.end,
                        "offset": d.offset,
                        "score": d.score,
                        "clean_db": d.clean_db,
                        "context_db": d.context_db,
                        "flags": d.flags,
                        "flagged": d.is_flagged(),
                        "label": text_json(&self.donor_label(d)),
                        "hearing": self.is_hearing(d.start, d.end),
                    })
                })
                .collect();
            json!({
                "algorithm": ds.algorithm,
                "donors": items,
            })
        });
        json!({
            "id": m.id,
            "rows": rows,
            "archived": archived,
            "lanes": lanes,
            "takes_group_title": text_json(&self.takes_group_title()),
            "cards": cards,
            "card_candidate": self.card_candidate(&m.id).map(|c| &c.id),
            "compare_fix": self.compare_fix().map(|c| &c.id),
            "ab_candidate": self.ab_candidate(m).map(|c| &c.id),
            "easy_card": self.easy_card(m).map(|k| k.raw()),
            "strength_state": self.strength_state(m).raw(),
            "harmonics": m.harmonics,
            "partials_available": self.partials_available(m),
            "can_find_similar": (m.end - m.start <= SIMILAR_MAX_LENGTH || self.tone_search(m)),
            "searching_similar": self.searching_mark_id.as_deref() == Some(m.id.as_str()),
            "similar_search": similar_search,
            "searching_donors": self.searching_donors_mark_id.as_deref() == Some(m.id.as_str()),
            "donor_offset": self.donor_offset_for(m),
            "donors": donors,
            "can_retake": (!m.is_point() && self.retake_split().is_some()),
        })
    }

    /// Everything the song screen shows, as of now.
    pub fn state_json(&self, deck: &dyn Deck) -> Value {
        if self.files.is_none() {
            return json!({"open": false, "note_keys": note_keys()});
        }
        let meta = self.meta.as_ref();
        let counts = self.mark_counts();
        let findings: Vec<Value> = self
            .shown_findings()
            .iter()
            .map(|f| {
                let easy = easy_text(f);
                json!({
                    "id": f.id, "check": f.check, "scope": f.scope, "start": f.start, "end": f.end, "band": pair(f.fmin.zip(f.fmax)),
                    "kind": f.kind.raw(), "place": f.is_place(), "fixable": easy_fixable(f),
                    "title": text_json(&text::finding_title(f)), "detail": text_json(&text::finding_detail(f)),
                    "easy_title": opt_text(easy.as_ref().map(|e| e.0.clone())), "easy_detail": opt_text(easy.map(|e| e.1)),
                    "easy_short": opt_text(easy_short(f)),
                })
            })
            .collect();
        let places: Vec<Value> = self
            .easy_places()
            .iter()
            .map(|p| json!({"id": p.id, "mark_id": p.mark_id, "finding_id": p.finding_id, "start": p.start, "end": p.end, "label": text_json(&p.label), "title": text_json(&p.title), "done": p.done}))
            .collect();
        let loose: Vec<Value> = self.shown_candidates(None).iter().map(|c| self.candidate_json(c)).collect();
        let shown_suggestions: Vec<Value> = self
            .shown_suggestions()
            .into_iter()
            .map(|(mark_id, s)| {
                json!({
                    "id": s.id,
                    "mark_id": mark_id,
                    "start": s.start,
                    "end": s.end,
                    "score": s.score,
                    "place": text_json(&self.describe_range(s.start, s.end)),
                    "hearing": self.is_hearing(s.start, s.end),
                })
            })
            .collect();
        let codec: Option<Vec<Value>> = self.codec.as_ref().map(|c| {
            c.versions
                .iter()
                .map(|v| {
                    json!({
                        "preset": v.preset, "name": super::slots::codec_name(v), "slot": self.codec_slot(v), "ready": self.codec_slot(v).is_some_and(|s| self.codec_ready(s)),
                        "tp": v.tp, "over": super::checklist::over(v), "encoder": v.encoder, "note": opt_text(codec_encoder_note(v)),
                        "peak_margin": v.peak_margin,
                        "peak_time_s": v.peak_time_s,
                        "overs": {"samples": v.overs.samples, "count": v.overs.count, "places": v.overs.places},
                        "tp_peaks": v.tp_peaks,
                    })
                })
                .collect()
        });
        let codec_summary: Value = self.codec.as_ref().map_or(Value::Null, |c| {
            json!({
                "master_tp": c.master_tp,
                "suggested_ceiling": c.suggested_ceiling,
                "previous_summary": c.previous_summary,
            })
        });
        let master_json: Value = self.master.as_ref().map_or(Value::Null, |m| {
            let loudness = json!({
                "on": m.loudness.on,
                "mode": m.loudness.mode,
                "effective_mode": m.loudness.effective_mode,
                "target": m.loudness.target,
                "ceiling": m.loudness.ceiling,
                "after_i": m.loudness.after.i,
                "after_tp": m.loudness.after.tp,
                "stopped_by_peak": m.loudness.stopped_by_peak,
                "target_met": m.loudness.target_met,
                "max_gr_db": m.loudness.max_gr_db,
                "max_gr_time_s": m.loudness.max_gr_time_s,
                "gr_peaks": m.loudness.gr_peaks,
                "peak_time_s": m.diagnostics.as_ref().and_then(|d| d.peak_time_s),
                "low_corr": m.diagnostics.as_ref().and_then(|d| d.low_corr),
                "clip_runs": m.diagnostics.as_ref().and_then(|d| d.clip_runs),
            });
            json!({
                "file": m.file,
                "duration": m.duration,
                "loaded": self.loaded.contains(&MASTER_SLOT),
                "out_of_date": self.master_out_of_date(),
                "loudness": loudness,
            })
        });
        let easy_sounds: Vec<Value> = EasySound::ALL
            .iter()
            .map(|s| json!({"raw": s.raw(), "label": text_json(&s.label()), "short": opt_text(s.short())}))
            .collect();
        let audio = json!({
            "active_slot": self.active_slot,
            "hearing_removed": self.hearing_removed,
            "active_label": text_json(&self.active_label()),
            "fixed_slot": self.fixed_slot(),
            "fixed_label": text_json(&self.fixed_label()),
            "fixed_key": self.fixed_key(),
            "codec_pair": self.codec_pair(),
            "last_candidate": self.last_candidate_id(),
            "slot_owner": self.slot_owner,
            "slots": (0..SLOT_COUNT).filter(|s| self.loaded.contains(s) || self.loading.contains_key(s)).map(|s| json!({
                "slot": s, "loaded": self.loaded.contains(&s), "file": self.loading.get(&s), "candidate": self.slot_candidate.get(&s),
            })).collect::<Vec<_>>(),
            "pending_loads": self.loads.len(),
            "playing": deck.is_playing(),
            "looping": deck.looping(),
            "time": deck.cursor(),
        });
        let folds = json!({
            "takes_folded": self.takes_folded,
            "can_fold_takes": self.can_fold_takes(),
            "take_fold_choice": self.selected_mark_id.as_deref().and_then(|id| self.take_fold_choice(id)),
            "show_spectrum": self.show_spectrum,
            "spectrum_shown": !self.song_easy && self.show_spectrum,
            "spectrum_preferences": {"rest": self.spectrum_pref_rest, "marker": self.spectrum_pref_marker},
            "show_stems": self.show_stems,
            "has_stems": self.has_stems(),
            "has_notes": self.has_notes(),
            "notes_shown": self.notes_shown(),
            "note_part": self.note_part,
            "last_note_part": self.last_note_part,
            "picked_note": self.picked_note.as_ref().map(|p| json!({"part": p.part, "pitch": p.pitch, "span": [p.span.0, p.span.1]})),
            "has_sections": self.has_sections(),
            "has_lyrics": self.has_lyrics(),
        });
        let (missing, stale) = self.master_guards();
        let stale_items: Vec<Value> = self
            .stale_chosen_details()
            .into_iter()
            .map(|(number, mark_id, candidate_id, candidate_file)| {
                json!({"number": number, "mark_id": mark_id, "candidate_id": candidate_id, "candidate_file": candidate_file})
            })
            .collect();
        let deleted_mark = self.deleted_mark.as_ref().map(|d| json!({"id": d.mark.id, "number": d.number, "count": d.count(), "title": text_json(&d.title), "token": d.token, "command_z": d.command_z}));
        let mut state = json!({
            "open": true,
            "project": {
                "dir": self.root.as_ref().map(|r| r.to_string_lossy().into_owned()),
                "title": meta.map(|m| m.title.clone()), "slug": meta.map(|m| m.slug.clone()), "duration": self.duration(),
                "sample_rate": meta.map(|m| m.sample_rate),
            },
            "easy": self.song_easy,
            "detail_stage": !self.song_easy,
            "status": opt_text(self.status.clone()),
            "status_serial": self.status_serial,
            "marks": self.marks.iter().enumerate().map(|(i, m)| self.mark_json(i, m)).collect::<Vec<_>>(),
            "counts": {"to_choose": counts.to_choose, "waiting": counts.waiting, "done": counts.done},
            "next_to_choose": self.next_to_choose(self.selected_mark_id.as_deref()).map(|m| &m.id),
            "selected_mark": self.selected_mark_id,
            "open_mark": self.selected_mark().map(|m| self.open_mark_json(m)),
            "mark_focused": self.mark_focused,
            "selection": pair(self.selection),
            "selection_band": pair(self.selection_band),
            "loop_range": pair(self.loop_range()),
            "pad_short_loop": self.pad_short_loop,
            "can_toggle_loop_padding": self.can_toggle_loop_padding(),
            "user_disabled_loop": self.user_disabled_loop,
            "shown_range": self.shown_range().map(|(n, (a, b))| json!({"marker": n, "range": [a, b]})),
            "readout_range": self.readout_range(deck).map(|(n, (a, b))| json!({"marker": n, "range": [a, b]})),
            "band_solo": self.band_solo,
            "solo_band": pair(self.solo_band()),
            "loose_candidates": loose,
            "audio": audio,
            "folds": folds,
            "stems": self.stems_state(),
            "checkup": {
                "ran": self.checkup.is_some(),
                "running": self.checking_up,
                "found": self.checkup.as_ref().map(|c| c.findings.len()),
                "findings": findings,
                "dismissed": self.dismissed_findings.len(),
            },
            "easy_places": places,
            "shown_suggestions": shown_suggestions,
            "searching_mark": self.searching_mark_id,
            "searching_donors_mark": self.searching_donors_mark_id,
            "can_undo_accept_all": !self.last_accepted_all.is_empty(),
            "rendering_mark": self.rendering_mark_id,
            "undo": {"can_undo": self.can_undo(), "can_redo": self.can_redo(), "undo_name": self.undo_name(), "redo_name": self.redo_name()},
            "deleted_mark": deleted_mark,
            "master": master_json,
            "codec": codec,
            "codec_summary": codec_summary,
            "marks_unreadable": self.marks_unreadable,
            "easy_sounds": easy_sounds,
            "note_keys": note_keys(),
        });
        state["marks_write_failed"] = json!(self.marks_write_failed);
        state["marks_conflict_unsaved"] = json!(self.has_conflict_draft());
        state["chosen_fixes"] = json!(self
            .chosen_fixes_snapshot()
            .into_iter()
            .map(|(mid, cid, cfile)| json!({"mark_id": mid, "candidate_id": cid, "candidate_file": cfile}))
            .collect::<Vec<_>>());
        state["master_settings"] = json!(self.master_settings());
        state["missing_chosen_marks"] = json!(missing);
        state["stale_chosen_marks"] = json!(stale);
        state["stale_chosen_items"] = json!(stale_items);
        state["lyrics_offset"] = json!(self.lyrics_offset);
        state["analyzing_beats"] = json!(self.analyzing_beats);
        state["tempo"] = self.tempo_json();
        state["melody"] = self.melody_json();
        state
    }

    /// The release checklist as JSON.
    pub fn checklist_json(&self, comparison: Option<usize>) -> Value {
        let rows: Vec<Value> = self
            .release_checklist_rows(comparison)
            .iter()
            .map(|r| json!({"id": r.id, "title": text_json(&r.title), "state": r.state.raw(), "state_label": text_json(&r.state.label()), "detail": text_json(&r.detail), "caution": opt_text(r.caution.clone())}))
            .collect();
        let s = self.release_checklist(comparison);
        json!({"rows": rows, "melody_warnings": s.melody_warnings, "seam_warnings": s.seam_warnings, "unchecked": s.unchecked})
    }
}
