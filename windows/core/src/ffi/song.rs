//! The song screen's commands: what `AppModel` does on the Mac, through [`crate::app::SongApp`], as JSON.
//!
//! The commands here keep the screen's state (markers, fixes, folds, 쉽게 다듬기, undo) and the transport in
//! step: a shell showing the song screen sends these, not the transport's own (`Seek`, `SetSelection`, …),
//! which leave the screen's state behind. The names that would clash with a transport command start with
//! `Song` (`SongSeek`, `SongSetSelection`).
//!
//! Each reply holds what that command gives (a marker's id, a request's text); the whole screen is
//! `GetAppState`. The audio a command asks for (a fix opened, the 완성본) is read before the reply, and the
//! engine commands it asks for (a card render, 곡 점검) are started then: their end comes as an
//! `engine_done` event that also says `"app": "render"` or `"app": "checkup"`.

use std::collections::{BTreeMap, BTreeSet};

use serde::Deserialize;
use serde_json::{json, Value};

use crate::app::easy::EasySound;
use crate::app::marks::CardChange;
use crate::app::split::StemRefusal;
use crate::app::state::text_json;
use crate::app::{Deck, SongApp};
use crate::audio::SLOT_COUNT;
use crate::error::{CoreError, Result};
use crate::model::{CardKind, MarkAmount, MarkKind, MasterSettings};

fn yes() -> bool {
    true
}

/// One command of the song screen. `{"type":"AddMark"}`, `{"type":"Choose","candidate":"c1","mark":"m1"}`.
#[derive(Debug, Deserialize)]
#[serde(tag = "type", deny_unknown_fields)]
pub enum SongCommand {
    /// The whole screen as JSON: every marker with its state and name, the open marker's fixes, the folds,
    /// the counts, the checkup, the easy side's places, undo, the 완성본 and codec rows. Texts come as
    /// catalogue keys with their arguments (`{"key","args","ko"}`).
    GetAppState,

    // markers
    /// M: a marker at the selection (or the playhead); the same spot again opens the marker there.
    AddMark,
    /// 쉽게 다듬기: a stretch dragged on the waveform becomes a marker.
    MarkRange { start: f64, end: f64 },
    /// Opens a marker (none: back to the list). `seek` false keeps the playhead.
    SelectMark {
        #[serde(default)]
        id: Option<String>,
        #[serde(default = "yes")]
        seek: bool,
    },
    /// Esc.
    CloseMark,
    /// ← / → (-1, 1): the marker before or after, in list order.
    OpenAdjacentMark { direction: i32 },
    /// 다음 고를 곳.
    OpenNextToChoose,
    DeleteMark { id: String },
    DeleteMarks {
        ids: Vec<String>,
        #[serde(default)]
        expected_revisions: Option<BTreeMap<String, String>>,
    },
    /// 되돌리기 on the deleted-marker panel.
    UndoDelete,
    /// The deleted-marker panel timed out (only its own delete).
    DismissDeleted { token: u64 },
    /// A drag: `start` is where its start is now (its span is kept). Between BeginMarkDrag and EndMarkDrag
    /// the moves are one undo step.
    MoveMark { id: String, start: f64 },
    BeginMarkDrag {
        id: String,
        #[serde(default)]
        expected_start: Option<f64>,
        #[serde(default)]
        expected_end: Option<f64>,
    },
    EndMarkDrag {
        id: String,
        #[serde(default)]
        cancel: bool,
    },
    SetMarkTiming { id: String, start: f64, end: f64 },
    /// The open marker by `delta` seconds; with `edge` ("start" or "end") only that edge.
    NudgeMark {
        delta: f64,
        #[serde(default)]
        edge: Option<String>,
    },
    SetKind { id: String, kind: MarkKind },
    SetNote { id: String, note: String },
    SetAmount { id: String, amount: MarkAmount },
    SetKeep { id: String, keep: Vec<String> },
    ClearBand { id: String },
    /// AI에게 요청: the marker is asked for; the reply holds the text to copy.
    Request { id: String },
    CancelRequest { id: String },
    RequestText { id: String },
    /// The request text went to the clipboard.
    RequestCopied,
    /// marks.json as it would be written now, for a copy kept elsewhere when it cannot be saved. Writes nothing.
    MarksRecovery,
    /// 숨기기 on AI markers.
    RemoveAiMarks { ids: Vec<String> },

    // choosing
    /// A fix for a marker (no `candidate`: the original).
    Choose {
        #[serde(default)]
        candidate: Option<String>,
        #[serde(default)]
        mark: Option<String>,
    },
    KeepOriginal {
        #[serde(default)]
        mark: Option<String>,
    },
    ClearChoice { mark: String },
    /// 치워 두기 and back.
    Archive { ids: Vec<String> },
    Unarchive { ids: Vec<String> },

    // undo
    Undo,
    Redo,

    // listening
    /// 0 to 9: the original, or the open marker's fix with that number.
    PressDigit { digit: u8 },
    /// `: the original and the fix compared.
    ToggleAB,
    /// R: what the fix took out.
    ToggleRemoved,
    /// A fix's row: `removed` true for its difference; `focus` false leaves the keys where they are.
    ListenTo {
        #[serde(default)]
        candidate: Option<String>,
        #[serde(default)]
        mark: Option<String>,
        #[serde(default)]
        removed: Option<bool>,
        #[serde(default = "yes")]
        focus: bool,
    },
    SetActiveSlot { slot: usize },
    ListenMaster {
        #[serde(default)]
        around: Option<[f64; 2]>,
    },
    MasterRowTapped,
    /// A codec preview ("apple", "youtube", "spotify"), around a place when one is given.
    ListenCodec {
        preset: String,
        #[serde(default)]
        around: Option<[f64; 2]>,
    },
    SongSeek { time: f64 },
    /// A plain click on the timeline.
    SongClickTo { time: f64 },
    SongTogglePlay,
    SongStop,
    SongSetSelection {
        #[serde(default)]
        range: Option<[f64; 2]>,
    },
    /// A box on the spectrogram: the selection's band (Hz).
    SongSetSelectionBand {
        #[serde(default)]
        band: Option<[f64; 2]>,
    },
    SongSetLooping { on: bool },
    ToggleBandSolo,

    // folds
    ToggleTakesFold,
    SetTakesFolded { folded: bool },
    SetShowSpectrum { on: bool },
    SetShowStems { on: bool },
    SetNotesShown { shown: bool },
    SetNotePart {
        #[serde(default)]
        part: Option<String>,
    },
    /// A note picked in the notes lane (`mark`: and a marker made on it).
    PickNote {
        part: String,
        pitch: i64,
        start: f64,
        end: f64,
        #[serde(default)]
        mark: bool,
    },

    // 쉽게 다듬기
    SetSongEasy { on: bool },
    /// A marker's sound named ("hiss", "click", "tone", …).
    EasyFix { mark: String, sound: String },
    /// 약하게 / 보통 / 강하게 (soft, normal, hard: 0.3, 0.5, 0.8).
    SetEasyLevel { mark: String, level: MarkAmount },
    /// A found place taken: a marker with the finding's cards, rendered.
    EasyAccept { finding: String },
    EasyNudge { mark: String, earlier: bool },
    EasyOpen { mark: String },
    EasyOpened,
    /// The notes' words in the shell's language (`note_keys` of the state, translated).
    SetNoteWords { words: BTreeMap<String, String> },

    // 곡 점검
    RunCheckup,
    AnalyzeBeats {
        #[serde(default)]
        force: bool,
    },
    AcceptFinding {
        id: String,
        #[serde(default)]
        note: Option<String>,
    },
    DismissFinding { id: String },
    ShowFindingAgain { id: String },
    ResetDismissedFindings,

    // similar & donors
    FindSimilar { mark: String },
    AcceptSuggestion { mark: String, id: String },
    AcceptAllSuggestions { mark: String },
    UndoAcceptAll,
    DismissSuggestion { id: String },
    FindDonors { mark: String },
    UseDonor { mark: String, id: String },
    SetCardReference {
        mark: String,
        #[serde(rename = "ref")]
        reference: String,
    },
    SetHarmonics {
        mark: String,
        #[serde(default)]
        mode: Option<String>,
    },
    ListenAt {
        start: f64,
        end: f64,
        #[serde(default)]
        padding: Option<f64>,
    },

    // stems
    /// 로컬 스템 분리 (engine `stems-local`): `mode` vocals (the default), 4stems or 6stems; `quality` fast (the
    /// default) or precise; optional 4stems `model` (`subroformer`, `scnet`, `hybrid`, `htdemucs`);
    /// requires `accept_research_weights` true. One stem job at a time.
    SeparateLocalStems {
        #[serde(default)]
        mode: Option<String>,
        #[serde(default)]
        quality: Option<String>,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        accept_research_weights: Option<bool>,
    },
    /// 이전 스템 되돌리기 (engine `stems-restore`): the set a local split kept in stems/.backup (the state's
    /// `stems.can_restore_backup`); its end is an engine_done with "app": "stems_restore".
    RestoreStemsBackup,
    /// 외부 스템 가져오기 (engine `import --attach-to <project> --stems-only`): external WAV/ZIP stems with
    /// optional lossless sample-lock verification (`sample_locked`) and provenance metadata (`provider`, `tool`,
    /// `terms_url`, `commercial_cleared`). Its end is an `engine_done` with `"app": "stems_import"`.
    ImportStems {
        paths: Vec<String>,
        #[serde(default)]
        provider: Option<String>,
        #[serde(default)]
        tool: Option<String>,
        #[serde(default)]
        terms_url: Option<String>,
        #[serde(default)]
        commercial_cleared: Option<bool>,
        #[serde(default)]
        sample_locked: Option<bool>,
    },
    /// 커스텀 스템 러너 실행 (engine `stems-custom <project> --runner <id> [--sample-locked ...] --json`).
    RunCustomStemRunner {
        runner_id: String,
        #[serde(default)]
        sample_locked: Option<String>,
    },

    // cards
    /// One card of a marker (`kind`: declick, denoise, deess, …); `render` false waits for more changes.
    SetCard {
        mark: String,
        kind: String,
        #[serde(default)]
        on: Option<bool>,
        #[serde(default)]
        amount: Option<f64>,
        #[serde(default)]
        cents: Option<f64>,
        #[serde(default)]
        shift_ms: Option<f64>,
        #[serde(default)]
        formant: Option<bool>,
        #[serde(default = "yes")]
        render: bool,
    },
    ResetCards { mark: String },

    // the 완성본, lyrics, the release checklist, the AI
    SetMasterSettings {
        settings: MasterSettings,
        #[serde(default)]
        expected_settings: Option<MasterSettings>,
    },
    NudgeLyrics { delta: f64 },
    ResetLyricsOffset,
    /// 발매 전 점검표: optional number of similar passages found, independent of audio slots.
    ReleaseChecklist {
        #[serde(default)]
        similar_matches: Option<usize>,
    },
    /// Whether an AI read the requests lately (the engine's `mcp_seen.json`).
    RefreshMcp,
}

fn invalid(message: impl Into<String>) -> CoreError {
    CoreError::InvalidArgument { message: message.into() }
}

fn stem_refusal_error(why: StemRefusal, mode: Option<&str>, quality: Option<&str>, model: Option<&str>) -> CoreError {
    let mode = mode.unwrap_or("vocals");
    let quality = quality.unwrap_or("fast");
    match why {
        StemRefusal::Mode => invalid(format!("mode {mode:?} (vocals, 4stems or 6stems)")),
        StemRefusal::Quality => invalid(format!("quality {quality:?} (fast or precise)")),
        StemRefusal::Model => invalid(format!("model {model:?} (4stems: subroformer, scnet, hybrid, htdemucs)")),
        StemRefusal::Consent => invalid(format!("{mode} needs accept_research_weights: the research-weights notice agreed to")),
        StemRefusal::EmptyPaths => invalid("ImportStems needs at least one file or folder path"),
        StemRefusal::Runner => invalid("invalid custom stem runner id"),
        StemRefusal::SampleLock => invalid("sample_locked must be auto, require, or off"),
        StemRefusal::NoBackup => invalid("no stems kept in stems/.backup"),
        StemRefusal::Busy => invalid("a stem split, restore or import is running"),
        StemRefusal::NoProject => CoreError::NoProject,
    }
}

fn finite(name: &str, v: f64) -> Result<f64> {
    if v.is_finite() {
        Ok(v)
    } else {
        Err(invalid(format!("{name} is not a number")))
    }
}

fn range(r: Option<[f64; 2]>) -> Result<Option<(f64, f64)>> {
    match r {
        None => Ok(None),
        Some([a, b]) if a.is_finite() && b.is_finite() && a <= b => Ok(Some((a, b))),
        Some([a, b]) => Err(invalid(format!("the range {a} to {b}"))),
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64)
}

/// Runs one command on the open song.
pub fn run(app: &mut SongApp, deck: &mut dyn Deck, command: SongCommand) -> Result<Value> {
    use SongCommand as C;
    if !app.is_open() {
        return Err(CoreError::NoProject);
    }
    Ok(match command {
        C::GetAppState => app.state_json(deck),
        C::AddMark => {
            app.add_mark(deck);
            json!({"mark_id": app.selected_mark_id()})
        }
        C::MarkRange { start, end } => {
            app.mark_range(finite("start", start)?, finite("end", end)?, deck);
            json!({"mark_id": app.selected_mark_id()})
        }
        C::SelectMark { id, seek } => {
            app.select_mark_with(id.as_deref(), seek, true, deck);
            json!({"mark_id": app.selected_mark_id()})
        }
        C::CloseMark => {
            app.close_mark(deck);
            json!({})
        }
        C::OpenAdjacentMark { direction } => {
            app.open_adjacent_mark(direction.signum(), deck);
            json!({"mark_id": app.selected_mark_id()})
        }
        C::OpenNextToChoose => {
            app.open_next_to_choose(deck);
            json!({"mark_id": app.selected_mark_id()})
        }
        C::DeleteMark { id } => {
            let deleted = app.delete_mark(&id, deck);
            json!({"deleted": deleted.map(|d| json!({"id": d.mark.id, "number": d.number, "count": d.count(), "token": d.token}))})
        }
        C::DeleteMarks { ids, expected_revisions } => {
            let deleted = match app.delete_marks_checked(&ids, expected_revisions.as_ref(), deck) {
                Ok(d) => d,
                Err("marks_changed") => return Err(invalid("marks_changed")),
                Err(_) => return Err(CoreError::io("marks.json", std::io::Error::other("marks.json could not be saved"))),
            };
            json!({"deleted": deleted.map(|d| json!({"id": d.mark.id, "number": d.number, "count": d.count(), "token": d.token}))})
        }
        C::UndoDelete => {
            app.undo_delete(deck);
            json!({})
        }
        C::DismissDeleted { token } => {
            app.dismiss_deleted(token);
            json!({})
        }
        C::MoveMark { id, start } => {
            app.move_mark(&id, finite("start", start)?, deck);
            json!({})
        }
        C::BeginMarkDrag { id, expected_start, expected_end } => {
            let expected = match (expected_start, expected_end) {
                (Some(s), Some(e)) => Some((finite("expected_start", s)?, finite("expected_end", e)?)),
                (None, None) => None,
                _ => return Err(invalid("BeginMarkDrag requires both expected_start and expected_end when either is provided")),
            };
            json!({"started": app.begin_mark_drag_checked(&id, expected)})
        }
        C::EndMarkDrag { id, cancel } => {
            if cancel {
                app.cancel_mark_drag(&id, deck);
            } else {
                app.end_mark_drag(&id);
            }
            app.sync_deck(deck);
            json!({})
        }
        C::SetMarkTiming { id, start, end } => {
            app.set_mark_timing(&id, finite("start", start)?, finite("end", end)?, deck);
            json!({})
        }
        C::NudgeMark { delta, edge } => {
            let delta = finite("delta", delta)?;
            match edge.as_deref() {
                None => app.nudge_selected_mark(delta, deck),
                Some("start") => app.nudge_selected_edge(delta, true, deck),
                Some("end") => app.nudge_selected_edge(delta, false, deck),
                Some(other) => return Err(invalid(format!("edge {other:?} (start or end)"))),
            }
            json!({})
        }
        C::SetKind { id, kind } => {
            app.set_kind(&id, kind);
            json!({})
        }
        C::SetNote { id, note } => {
            app.set_note(&id, &note);
            json!({})
        }
        C::SetAmount { id, amount } => {
            app.set_amount(&id, amount);
            json!({})
        }
        C::SetKeep { id, keep } => {
            app.set_keep(&id, keep);
            json!({})
        }
        C::ClearBand { id } => {
            app.clear_band(&id, deck);
            json!({})
        }
        C::Request { id } => {
            app.request(&id);
            json!({"text": app.request_text(&id).as_ref().map(text_json)})
        }
        C::CancelRequest { id } => {
            app.cancel_request(&id);
            json!({})
        }
        C::RequestText { id } => json!({"text": app.request_text(&id).as_ref().map(text_json)}),
        C::RequestCopied => {
            app.request_copied();
            json!({})
        }
        C::MarksRecovery => json!({"file": app.recovery_marks_file()}),
        C::RemoveAiMarks { ids } => {
            let ids: BTreeSet<String> = ids.into_iter().collect();
            app.remove_ai_marks(&ids, deck);
            json!({})
        }
        C::Choose { candidate, mark } => {
            app.choose(candidate.as_deref(), mark.as_deref());
            json!({})
        }
        C::KeepOriginal { mark } => {
            app.keep_original(mark.as_deref());
            json!({})
        }
        C::ClearChoice { mark } => {
            app.clear_choice(&mark);
            json!({})
        }
        C::Archive { ids } => {
            app.try_archive(&ids)?;
            json!({})
        }
        C::Unarchive { ids } => {
            app.try_unarchive(&ids)?;
            json!({})
        }
        C::Undo => json!({"done": app.try_undo_step(deck)?}),
        C::Redo => json!({"done": app.try_redo_step(deck)?}),
        C::PressDigit { digit } => {
            if digit > 9 {
                return Err(invalid(format!("digit {digit} (0 to 9)")));
            }
            app.press_digit(digit, deck);
            json!({"active_slot": app.active_slot()})
        }
        C::ToggleAB => {
            app.toggle_ab(deck);
            json!({"active_slot": app.active_slot()})
        }
        C::ToggleRemoved => {
            app.toggle_removed(deck);
            json!({"active_slot": app.active_slot(), "hearing_removed": app.hearing_removed()})
        }
        C::ListenTo { candidate, mark, removed, focus } => {
            app.listen_to(candidate.as_deref(), mark.as_deref(), removed, focus, deck);
            json!({"active_slot": app.active_slot()})
        }
        C::SetActiveSlot { slot } => {
            if slot >= SLOT_COUNT {
                return Err(invalid(format!("slot {slot} (there are {SLOT_COUNT})")));
            }
            app.set_active(slot, deck);
            json!({"active_slot": app.active_slot()})
        }
        C::ListenMaster { around } => {
            app.listen_master_around(range(around)?, deck);
            json!({"active_slot": app.active_slot()})
        }
        C::MasterRowTapped => {
            app.master_row_tapped(deck);
            json!({"active_slot": app.active_slot()})
        }
        C::ListenCodec { preset, around } => {
            app.listen_codec(&preset, range(around)?, deck);
            json!({"active_slot": app.active_slot()})
        }
        C::SongSeek { time } => {
            app.seek(finite("time", time)?, deck);
            json!({"time": deck.cursor()})
        }
        C::SongClickTo { time } => {
            app.click_to(finite("time", time)?, deck);
            json!({"time": deck.cursor()})
        }
        C::SongTogglePlay => {
            app.toggle_play(deck);
            json!({"playing": deck.is_playing()})
        }
        C::SongStop => {
            app.stop(deck);
            json!({"playing": false})
        }
        C::SongSetSelection { range: r } => {
            app.set_selection(range(r)?, deck);
            json!({})
        }
        C::SongSetSelectionBand { band } => {
            let band = range(band)?;
            if band.is_some_and(|(lo, hi)| !(lo > 0.0) || !(hi > lo)) {
                return Err(invalid("a band needs 0 < low < high (Hz)"));
            }
            app.set_selection_band(band, deck);
            json!({})
        }
        C::SongSetLooping { on } => {
            app.set_looping(on, deck);
            json!({"looping": deck.looping()})
        }
        C::ToggleBandSolo => {
            app.toggle_band_solo(deck);
            json!({"band": app.solo_band().map(|(a, b)| [a, b])})
        }
        C::ToggleTakesFold => {
            app.toggle_takes_fold();
            json!({})
        }
        C::SetTakesFolded { folded } => {
            app.set_takes_folded(folded);
            json!({})
        }
        C::SetShowSpectrum { on } => {
            app.set_show_spectrum(on);
            json!({})
        }
        C::SetShowStems { on } => {
            app.set_show_stems(on);
            json!({})
        }
        C::SetNotesShown { shown } => {
            app.set_notes_shown(shown);
            json!({})
        }
        C::SetNotePart { part } => {
            app.set_note_part(part.as_deref());
            json!({})
        }
        C::PickNote { part, pitch, start, end, mark } => {
            app.pick_note(&part, pitch, finite("start", start)?, finite("end", end)?, mark, deck);
            json!({"mark_id": app.selected_mark_id()})
        }
        C::SetSongEasy { on } => {
            app.set_song_easy(on, deck);
            json!({})
        }
        C::EasyFix { mark, sound } => {
            let sound = EasySound::from_raw(&sound).ok_or_else(|| invalid(format!("sound {sound:?}")))?;
            app.easy_fix(&mark, sound);
            json!({})
        }
        C::SetEasyLevel { mark, level } => {
            app.set_easy_level(&mark, level);
            json!({})
        }
        C::EasyAccept { finding } => json!({"mark_id": app.easy_accept(&finding, deck)}),
        C::EasyNudge { mark, earlier } => {
            app.easy_nudge(&mark, earlier, deck);
            json!({})
        }
        C::EasyOpen { mark } => {
            app.easy_open(&mark, deck);
            json!({})
        }
        C::EasyOpened => {
            app.easy_opened();
            json!({})
        }
        C::SetNoteWords { words } => {
            app.set_note_words(words);
            json!({})
        }
        C::RunCheckup => {
            app.run_checkup();
            json!({})
        }
        C::AnalyzeBeats { force } => json!({"started": app.analyze_beats(force)}),
        C::AcceptFinding { id, note } => json!({"mark_id": app.accept_finding(&id, note.as_deref(), deck)}),
        C::DismissFinding { id } => {
            app.try_dismiss_finding(&id)?;
            json!({})
        }
        C::ShowFindingAgain { id } => {
            app.try_show_finding_again(&id)?;
            json!({})
        }
        C::ResetDismissedFindings => {
            app.try_reset_dismissed_findings()?;
            json!({})
        }
        C::FindSimilar { mark } => json!({"started": app.find_similar(&mark)}),
        C::AcceptSuggestion { mark, id } => json!({"mark_id": app.accept_suggestion(&id, &mark)}),
        C::AcceptAllSuggestions { mark } => json!({"mark_ids": app.accept_all_suggestions(&mark)}),
        C::UndoAcceptAll => json!({"undone": app.undo_accept_all(deck)}),
        C::DismissSuggestion { id } => {
            if id.trim().is_empty() {
                return Err(invalid("DismissSuggestion needs a suggestion id"));
            }
            json!({"dismissed": app.try_dismiss_suggestion(&id, deck)?})
        }
        C::FindDonors { mark } => json!({"started": app.find_donors(&mark)}),
        C::UseDonor { mark, id } => json!({"used": app.use_donor_by_id(&mark, &id)}),
        C::SetCardReference { mark, reference } => {
            if reference != "near" && reference != "repeat" {
                return Err(invalid(format!("ref {reference:?} (near or repeat)")));
            }
            app.set_card_reference(&mark, &reference);
            json!({})
        }
        C::SetHarmonics { mark, mode } => {
            if let Some(v) = mode.as_deref() {
                if v != "partials" && v != "gaps" {
                    return Err(invalid(format!("harmonics {v:?} (partials or gaps)")));
                }
            }
            app.set_harmonics(&mark, mode.as_deref());
            json!({})
        }
        C::ListenAt { start, end, padding } => {
            let s = finite("start", start)?;
            let e = finite("end", end)?;
            if e < s {
                return Err(invalid(format!("the range {s} to {e}")));
            }
            let pad = match padding {
                Some(p) => {
                    let p = finite("padding", p)?;
                    if p < 0.0 {
                        return Err(invalid(format!("padding {p}")));
                    }
                    p
                }
                None => 0.2,
            };
            app.listen_at(s, e, pad, deck);
            json!({})
        }
        C::SeparateLocalStems { mode, quality, model, accept_research_weights } => {
            let mode = mode.as_deref().unwrap_or("vocals");
            let quality = quality.as_deref().unwrap_or("fast");
            app.separate_local_stems_with_model(mode, quality, model.as_deref(), accept_research_weights.unwrap_or(false))
                .map_err(|why| stem_refusal_error(why, Some(mode), Some(quality), model.as_deref()))?;
            json!({"started": true})
        }
        C::RestoreStemsBackup => {
            app.restore_stems_backup()
                .map_err(|why| stem_refusal_error(why, None, None, None))?;
            json!({"started": true})
        }
        C::ImportStems { paths, provider, tool, terms_url, commercial_cleared, sample_locked } => {
            app.import_external_stems(
                &paths,
                provider.as_deref(),
                tool.as_deref(),
                terms_url.as_deref(),
                commercial_cleared.unwrap_or(false),
                sample_locked.unwrap_or(false),
            )
            .map_err(|why| stem_refusal_error(why, None, None, None))?;
            json!({"started": true})
        }
        C::RunCustomStemRunner { runner_id, sample_locked } => {
            app.run_custom_stem_runner(&runner_id, sample_locked.as_deref())
                .map_err(|why| stem_refusal_error(why, None, None, None))?;
            json!({"started": true})
        }
        C::SetCard { mark, kind, on, amount, cents, shift_ms, formant, render } => {
            let kind = CardKind::from_raw(&kind).ok_or_else(|| invalid(format!("card {kind:?}")))?;
            for (name, v) in [("amount", amount), ("cents", cents), ("shift_ms", shift_ms)] {
                if let Some(v) = v {
                    finite(name, v)?;
                }
            }
            app.set_card(&mark, kind, &CardChange { on, amount, cents, shift_ms, formant }, render);
            json!({})
        }
        C::ResetCards { mark } => {
            app.reset_cards(&mark);
            json!({})
        }
        C::SetMasterSettings { settings, expected_settings } => {
            match app.set_master_settings_checked(settings, expected_settings.as_ref()) {
                Ok(()) => {}
                Err("master_settings_changed") => return Err(invalid("master_settings_changed")),
                Err(_) => return Err(CoreError::io("app.json", std::io::Error::other("app.json could not be saved"))),
            }
            json!({"out_of_date": app.master_out_of_date()})
        }
        C::NudgeLyrics { delta } => {
            app.try_nudge_lyrics(finite("delta", delta)?)?;
            json!({"offset": app.lyrics_offset()})
        }
        C::ResetLyricsOffset => {
            app.try_reset_lyrics_offset()?;
            json!({"offset": app.lyrics_offset()})
        }
        C::ReleaseChecklist { similar_matches } => app.checklist_json(similar_matches),
        C::RefreshMcp => {
            let status = app.refresh_mcp(&crate::files::Host::current().mcp_seen_path(), now_ms());
            let (last_seen, profile) = match &status {
                crate::app::ai::McpStatus::NotConnected => (None, None),
                crate::app::ai::McpStatus::Connected { last_seen, profile } | crate::app::ai::McpStatus::SeenBefore { last_seen, profile } => (Some(last_seen.clone()), profile.clone()),
            };
            json!({"mcp": status.raw(), "last_seen": last_seen, "profile": profile})
        }
    })
}
