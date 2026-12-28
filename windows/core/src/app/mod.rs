//! The song screen without its drawing: what the Mac app's `AppModel` keeps about a song while it is open,
//! and every rule it follows when the person marks, compares, chooses, folds and undoes.
//!
//! WinUI 3 is a thin shell over this: it sends what the person did (a command), draws what [`SongApp::state`]
//! says, and plays what the [`Deck`] (the transport over the player) is told to play. Nothing here draws,
//! waits or starts a thread; whatever takes time is asked for in the outbox ([`SongApp::take_loads`],
//! [`SongApp::take_engine_requests`]) and the caller reports back when it is done
//! ([`SongApp::slot_loaded`], [`SongApp::render_finished`]).
//!
//! | module | what it is | ported from |
//! |---|---|---|
//! | [`marks`] | the marker list: add, move, delete and bring back, choose, request, cards, 곡 점검 | `AppModel.swift` (`// MARK: marks`, `처리 카드`, `곡 전체 점검`) |
//! | [`slots`] | which fixed version is in which of the 15 player slots, and what ` R 0-9 play | `AppModel.swift` (`fillSlots`, `setActive`, `toggleAB`, `listen`) |
//! | [`folds`] | the timeline's groups that fold, the two spectrogram preferences, 음표, the lanes' names | `AppModel.swift` (`// MARK: folding`), `TimelineView.swift` |
//! | [`easy`] | 쉽게 다듬기: places on the waveform, naming a sound, the three strengths | `AppModel+Easy.swift`, `EasyPanel.swift` |
//! | [`checklist`] | 발매 전 점검표 | `ReleaseChecklist.swift`, `ReleaseChecklistSheet.swift` |
//! | [`ai`] | the request an AI is handed, AI marks with their receipts, what the MCP server has seen | `AppModel.swift` (`asking Claude`, `AI marks`) |
//! | [`undo`] | one run's undo and redo of marker, choice, card, band, finding and 보관 steps | `UndoManager` as `AppModel` uses it |
//! | [`deck`] | what this needs of the transport, and the transport's side of it | `Player` as `AppModel` drives it |

pub mod ai;
pub mod checklist;
pub mod deck;
pub mod easy;
pub(crate) mod file_tx;
pub mod folds;
pub mod marks;
pub mod retake;
pub mod search;
pub mod slots;
pub mod split;
pub mod state;
pub mod undo;

#[cfg(test)]
mod catalogue_tests;
#[cfg(test)]
mod checklist_tests;
#[cfg(test)]
mod easy_tests;
#[cfg(test)]
mod fold_tests;
#[cfg(test)]
mod model_state_tests;
#[cfg(test)]
mod retake_tests;
#[cfg(test)]
mod search_tests;
#[cfg(test)]
mod split_tests;
#[cfg(test)]
pub(crate) mod test_support;
#[cfg(test)]
mod timeline_state_tests;

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use crate::audio::{CODEC_SLOTS, MASTER_SLOT, SPARE_SLOT};
use crate::error::{CoreError, Result};
use crate::files::ProjectFiles;
use crate::model::text::{self, Arg, Text};
use crate::model::{
    AppSettingsFile, Candidate, CandidatesFile, ChainCard, CheckupFile, CodecFile, DonorSearch, LyricLine,
    LyricsFile, MarkAmount, MarkKind, MarksFile, MasterFile, MelodyFile, ProjectMeta, SessionFile, SessionRange,
    SimilarSearch, StemsFile, TempoFile,
};
use crate::model::{iso, Mark};

pub use deck::Deck;
pub use undo::{DeletedMark, UndoStack};

/// One word of the lyrics, where it is sung (the lyrics offset added).
#[derive(Debug, Clone, PartialEq)]
pub struct FlatWord {
    /// index in the flattened list
    pub id: usize,
    /// 1-based
    pub line: i64,
    /// 0-based within the line
    pub index: i64,
    pub text: String,
    pub s: f64,
    pub e: f64,
    pub est: bool,
}

/// One line of the lyrics, from its first sung word to its last.
#[derive(Debug, Clone, PartialEq)]
pub struct LineSpan {
    pub index: usize,
    pub text: String,
    pub section: Option<String>,
    pub s: f64,
    pub e: f64,
    pub words: std::ops::Range<usize>,
}

/// Baseline chain recorded when an easy preset or simple checkup finding is chosen, for lossless strength scaling.
#[derive(Debug, Clone, PartialEq)]
pub struct StrengthBaseline {
    pub base_amount: MarkAmount,
    pub chain: Vec<ChainCard>,
    pub harmonics: Option<String>,
    pub stem: Option<String>,
}

/// The note picked in the 음표 lane. It counts only while the selection is still its span.
#[derive(Debug, Clone, PartialEq)]
pub struct PickedNote {
    pub part: String,
    pub pitch: i64,
    pub span: (f64, f64),
}

/// What ` and the top switch go back to from the original: the 완성본, or a fix by its id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Heard {
    Fix(String),
    Master,
}

/// Audio the caller is asked to read into a player slot: a project file (`candidates/c1.wav`), or an engine's
/// raw float32 file with its channel count and rate.
#[derive(Debug, Clone, PartialEq)]
pub struct SlotLoad {
    pub slot: usize,
    pub file: String,
    pub raw: Option<(usize, f64)>,
}

/// An engine command the song screen asks for (the caller runs it and reports with `render_finished`).
#[derive(Debug, Clone, PartialEq)]
pub enum EngineRequest {
    /// `render <project> <mark>`: the marker's card fix.
    Render { mark_id: String, args: Vec<String> },
    /// `checkup <project>`: 곡 점검.
    Checkup { args: Vec<String> },
    /// `beats <project> [--force]`: 박자·마디 분석 (`tempo.json`).
    Beats { args: Vec<String> },
    /// `similar <project> <mark>`: 비슷한 곳 찾기.
    Similar { mark_id: String, args: Vec<String> },
    /// `donors <project> <mark>`: 다른 반복 찾기.
    Donors { mark_id: String, args: Vec<String> },
    /// `stems-local <project> --mode <m> --quality <q> [--accept-research-weights]`: 로컬 스템 분리.
    Stems { args: Vec<String> },
    /// `stems-restore <project> --json`: 이전 스템 되돌리기.
    StemsRestore { args: Vec<String> },
    /// `import --json --attach-to <project> --stems-only ...`: 외부 스템 가져오기.
    StemsImport { args: Vec<String> },
}

pub(crate) enum PreparedMarksWrite {
    NoChange,
    Ready(file_tx::WriteBytes),
    DecodeError,
    WriteError,
}

/// A fix whose audio is being read, to be switched to once it is in (when nothing else was chosen meanwhile).
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct AutoListen {
    pub slot: usize,
    pub mark_id: Option<String>,
    pub candidate_id: String,
    pub removed: bool,
    pub autoplay: bool,
}

/// A fix without a number key being read into the spare slot, to be heard there once it is in.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct SpareListen {
    pub mark_id: Option<String>,
    pub removed: bool,
    pub focus: bool,
}

/// Snapshot of a marker when a timeline drag began, so the whole drag collapses into one undo step,
/// ignores writes after external/concurrent timing edits, and restores non-stale status on cancel.
#[derive(Debug, Clone)]
pub(crate) struct ActiveMarkDrag {
    pub start: f64,
    pub end: f64,
    pub epoch_before: u64,
    pub was_stale: bool,
    pub orig_chosen: Option<String>,
    pub orig_fmin: Option<f64>,
    pub orig_fmax: Option<f64>,
    pub orig_chain: Option<Vec<crate::model::ChainCard>>,
    pub orig_harmonics: Option<String>,
    pub orig_stem: Option<String>,
    pub non_drag_mutated: bool,
    pub invalidated: bool,
}

/// The song screen: one song open at most, its markers, fixed versions and what the person is doing with them.
#[derive(Debug)]
pub struct SongApp {
    /// Local writes and file reloads that can change the Link fingerprint.
    pub(crate) link_revision: u64,
    // the project
    pub(crate) files: Option<ProjectFiles>,
    pub(crate) root: Option<PathBuf>,
    pub(crate) meta: Option<ProjectMeta>,
    /// The project the marker steps in undo belong to (reopening the same one keeps them).
    pub(crate) shown_root: Option<PathBuf>,
    pub(crate) lines: Vec<LyricLine>,
    pub(crate) words: Vec<FlatWord>,
    pub(crate) line_spans: Vec<LineSpan>,
    pub(crate) lyrics_offset: f64,
    pub(crate) marks: Vec<Mark>,
    /// The marks as marks.json held them when last read or written (see `merge_after_stop`).
    pub(crate) marks_on_disk: Vec<Mark>,
    /// marks.json is there but did not decode: nothing writes it until it reads again.
    pub(crate) marks_unreadable: bool,
    pub(crate) marks_write_failed: bool,
    pub(crate) marks_conflict_marks: BTreeMap<String, Vec<Mark>>,
    pub(crate) marks_conflict_taken_ai: BTreeMap<String, String>,
    pub(crate) marks_dirty: bool,
    pub(crate) defer_mark_saves: bool,
    pub(crate) taken_ai_marks: BTreeMap<String, String>,
    pub(crate) taken_ai_marks_on_disk: BTreeMap<String, String>,
    pub(crate) candidates: Vec<Candidate>,
    pub(crate) numbers: BTreeMap<String, i64>,
    pub(crate) archived: BTreeSet<String>,
    pub(crate) checkup: Option<CheckupFile>,
    pub(crate) dismissed_findings: BTreeSet<String>,
    pub(crate) searches: Vec<SimilarSearch>,
    pub(crate) donor_searches: Vec<DonorSearch>,
    pub(crate) dismissed_suggestions: BTreeSet<String>,
    /// app.json as read: what this build does not change of it (완성본 settings, the
    /// linked beat, fields it has no name for) is written back as it was.
    pub(crate) settings: AppSettingsFile,
    pub(crate) stems: Option<StemsFile>,
    pub(crate) melody: Option<MelodyFile>,
    /// tempo.json: the BPM beside the ruler and the bar lines behind the waveform.
    pub(crate) tempo: Option<TempoFile>,
    pub(crate) master: Option<MasterFile>,
    pub(crate) codec: Option<CodecFile>,
    /// Markers whose chosen card fix no longer matches their spot or cards.
    pub(crate) stale_chosen_marks: BTreeSet<String>,
    /// The MCP server's receipts: project folder name (NFC) -> when it last read the requests (ms since 1970).
    pub(crate) mcp_requests_seen: BTreeMap<String, i64>,

    // the view
    pub(crate) selection: Option<(f64, f64)>,
    pub(crate) selection_band: Option<(f64, f64)>,
    pub(crate) selected_mark_id: Option<String>,
    /// The person is working on the open marker (picked it), so the arrow keys and Delete act on it.
    pub(crate) mark_focused: bool,
    pub(crate) last_kind: MarkKind,
    pub(crate) song_easy: bool,
    pub(crate) pad_short_loop: bool,
    pub(crate) user_disabled_loop: bool,
    pub(crate) auto_checkup_tried_root: Option<PathBuf>,
    pub(crate) strength_baselines: BTreeMap<String, StrengthBaseline>,
    pub(crate) render_generation: BTreeMap<String, u64>,
    pub(crate) rendering_generation: Option<u64>,
    pub(crate) band_solo: bool,
    pub(crate) show_spectrum: bool,
    pub(crate) spectrum_pref_rest: bool,
    pub(crate) spectrum_pref_marker: bool,
    pub(crate) spectrum_at_marker: bool,
    pub(crate) show_stems: bool,
    pub(crate) note_part: Option<String>,
    pub(crate) last_note_part: Option<String>,
    pub(crate) picked_note: Option<PickedNote>,
    pub(crate) takes_folded: bool,
    pub(crate) take_fold_choice: BTreeMap<String, bool>,
    pub(crate) take_fold_mark: Option<String>,
    pub(crate) take_fold_count: usize,

    // the slots
    pub(crate) active_slot: usize,
    pub(crate) hearing_removed: bool,
    pub(crate) last_heard: Option<Heard>,
    pub(crate) slot_owner: Option<String>,
    pub(crate) slot_candidate: BTreeMap<usize, String>,
    /// slot -> the file being read for it (or read last)
    pub(crate) loading: BTreeMap<usize, String>,
    /// slot -> the file whose audio it plays now
    pub(crate) loaded_files: BTreeMap<usize, String>,
    pub(crate) loaded: BTreeSet<usize>,
    pub(crate) spare_loading_id: Option<String>,
    pub(crate) spare_listen: Option<SpareListen>,
    pub(crate) auto_listen: Option<AutoListen>,
    pub(crate) codec_partner: Option<usize>,

    // work asked for
    pub(crate) loads: Vec<SlotLoad>,
    pub(crate) engine_requests: Vec<EngineRequest>,
    /// card renders asked for and not started yet, in the order asked
    pub(crate) scheduled_renders: Vec<String>,
    pub(crate) rendering_mark_id: Option<String>,
    pub(crate) render_again: Vec<String>,
    pub(crate) render_after_stop: BTreeSet<String>,
    pub(crate) checking_up: bool,
    pub(crate) analyzing_beats: bool,
    pub(crate) searching_mark_id: Option<String>,
    pub(crate) searching_donors_mark_id: Option<String>,
    pub(crate) last_accepted_all: Vec<String>,
    /// a local split or a restore of the kept stems, one at a time
    pub(crate) stem_job: Option<split::StemJob>,

    pub(crate) status: Option<Text>,
    pub(crate) status_serial: u64,
    pub(crate) deleted_mark: Option<DeletedMark>,
    pub(crate) undo: UndoStack,
    /// session.json is to be written again (the caller does it with `write_session` when it suits it)
    pub(crate) session_dirty: bool,
    /// The person's words for the texts written into memos (`easy::note_keys`), by catalogue key.
    pub(crate) note_words: BTreeMap<String, String>,
    /// A marker being dragged on the timeline: where it was when the drag began and its external epoch (one undo step per drag).
    pub(crate) mark_drag_start: BTreeMap<String, ActiveMarkDrag>,
    /// Incremented per mark ID whenever an external disk read changes that mark's content or multiplicity.
    pub(crate) mark_external_epoch: BTreeMap<String, u64>,
    /// Marks removed by reconciliation before playback cleanup has run on a `Deck`.
    pub(crate) pending_vanished_marks: BTreeSet<String>,
    pub(crate) pending_vanished_open_id: Option<String>,
    pub(crate) pending_unarchive: BTreeMap<String, Option<String>>,
    /// Committed disk snapshot and its paired archive token for each pending render (`None` mark when adopted while `marks.json` was unreadable).
    pub(crate) committed_renders: BTreeMap<String, (Option<Mark>, Option<String>)>,
    /// Requested mark snapshot captured when each pending render was scheduled.
    pub(crate) requested_renders: BTreeMap<String, Option<Mark>>,
    /// Archive token of `cards-<id>` captured when each pending render was scheduled.
    pub(crate) queued_archive_tokens: BTreeMap<String, Option<String>>,
    /// Accepted Link `trigger_render` ops queued on this screen but not yet handed off via `take_engine_requests`.
    pub(crate) undispatched_link_renders: BTreeMap<String, Vec<(String, String)>>,
    /// Archive token captured for the render request currently being handed to `Core`.
    pub(crate) rendering_archive_token: Option<Option<String>>,
    /// Mark currently mid-dequeue in `start_render` while `marks_written()` runs.
    pub(crate) starting_render_id: Option<String>,
    pub(crate) ai_marks_waiting: bool,
    pub(crate) deck_needs_sync: bool,
}

impl Default for SongApp {
    fn default() -> Self {
        SongApp::new()
    }
}

impl SongApp {
    /// No song open; the detailed side (자세히 고치기), the spectrogram folded unless asked for, the instruments
    /// shown (the Mac app's defaults in a test run: nothing saved decides them).
    pub fn new() -> SongApp {
        SongApp {
            link_revision: 0,
            files: None,
            root: None,
            meta: None,
            shown_root: None,
            lines: Vec::new(),
            words: Vec::new(),
            line_spans: Vec::new(),
            lyrics_offset: 0.0,
            marks: Vec::new(),
            marks_on_disk: Vec::new(),
            marks_unreadable: false,
            marks_write_failed: false,
            marks_conflict_marks: BTreeMap::new(),
            marks_conflict_taken_ai: BTreeMap::new(),
            marks_dirty: false,
            defer_mark_saves: false,
            taken_ai_marks: BTreeMap::new(),
            taken_ai_marks_on_disk: BTreeMap::new(),
            candidates: Vec::new(),
            numbers: BTreeMap::new(),
            archived: BTreeSet::new(),
            checkup: None,
            dismissed_findings: BTreeSet::new(),
            searches: Vec::new(),
            donor_searches: Vec::new(),
            dismissed_suggestions: BTreeSet::new(),
            settings: AppSettingsFile::default(),
            stems: None,
            melody: None,
            tempo: None,
            master: None,
            codec: None,
            stale_chosen_marks: BTreeSet::new(),
            mcp_requests_seen: BTreeMap::new(),
            selection: None,
            selection_band: None,
            selected_mark_id: None,
            mark_focused: false,
            last_kind: MarkKind::Noise,
            song_easy: false,
            pad_short_loop: true,
            user_disabled_loop: false,
            auto_checkup_tried_root: None,
            strength_baselines: BTreeMap::new(),
            render_generation: BTreeMap::new(),
            rendering_generation: None,
            band_solo: false,
            show_spectrum: false,
            spectrum_pref_rest: false,
            spectrum_pref_marker: true,
            spectrum_at_marker: false,
            show_stems: true,
            note_part: None,
            last_note_part: None,
            picked_note: None,
            takes_folded: false,
            take_fold_choice: BTreeMap::new(),
            take_fold_mark: None,
            take_fold_count: 0,
            active_slot: 0,
            hearing_removed: false,
            last_heard: None,
            slot_owner: None,
            slot_candidate: BTreeMap::new(),
            loading: BTreeMap::new(),
            loaded_files: BTreeMap::new(),
            loaded: BTreeSet::new(),
            spare_loading_id: None,
            spare_listen: None,
            auto_listen: None,
            codec_partner: None,
            loads: Vec::new(),
            engine_requests: Vec::new(),
            scheduled_renders: Vec::new(),
            rendering_mark_id: None,
            render_again: Vec::new(),
            render_after_stop: BTreeSet::new(),
            checking_up: false,
            analyzing_beats: false,
            searching_mark_id: None,
            searching_donors_mark_id: None,
            last_accepted_all: Vec::new(),
            stem_job: None,
            status: None,
            status_serial: 0,
            deleted_mark: None,
            undo: UndoStack::default(),
            session_dirty: false,
            note_words: BTreeMap::new(),
            mark_drag_start: BTreeMap::new(),
            mark_external_epoch: BTreeMap::new(),
            pending_vanished_marks: BTreeSet::new(),
            pending_vanished_open_id: None,
            pending_unarchive: BTreeMap::new(),
            committed_renders: BTreeMap::new(),
            requested_renders: BTreeMap::new(),
            queued_archive_tokens: BTreeMap::new(),
            undispatched_link_renders: BTreeMap::new(),
            rendering_archive_token: None,
            starting_render_id: None,
            ai_marks_waiting: false,
            deck_needs_sync: false,
        }
    }

    // MARK: reading

    pub fn is_open(&self) -> bool {
        self.files.is_some()
    }

    pub fn root(&self) -> Option<&Path> {
        self.root.as_deref()
    }

    pub fn meta(&self) -> Option<&ProjectMeta> {
        self.meta.as_ref()
    }

    pub fn duration(&self) -> f64 {
        self.meta.as_ref().map_or(0.0, |m| m.duration)
    }

    pub fn marks(&self) -> &[Mark] {
        &self.marks
    }

    pub fn candidates(&self) -> &[Candidate] {
        &self.candidates
    }

    pub fn selected_mark_id(&self) -> Option<&str> {
        self.selected_mark_id.as_deref()
    }

    pub fn selected_mark(&self) -> Option<&Mark> {
        let id = self.selected_mark_id.as_deref()?;
        self.marks.iter().find(|m| m.id == id)
    }

    pub fn selection(&self) -> Option<(f64, f64)> {
        self.selection
    }

    pub fn status(&self) -> Option<&Text> {
        self.status.as_ref()
    }

    pub fn active_slot(&self) -> usize {
        self.active_slot
    }

    pub fn hearing_removed(&self) -> bool {
        self.hearing_removed
    }

    pub fn loaded_slots(&self) -> &BTreeSet<usize> {
        &self.loaded
    }

    pub fn archived(&self) -> &BTreeSet<String> {
        &self.archived
    }

    pub fn song_easy(&self) -> bool {
        self.song_easy
    }

    pub fn mark_focused(&self) -> bool {
        self.mark_focused
    }

    pub fn deleted_mark(&self) -> Option<&DeletedMark> {
        self.deleted_mark.as_ref()
    }

    pub fn checkup(&self) -> Option<&CheckupFile> {
        self.checkup.as_ref()
    }

    /// tempo.json as read: none without one, or when it does not read.
    pub fn tempo(&self) -> Option<&TempoFile> {
        self.tempo.as_ref()
    }

    pub fn files(&self) -> Option<&ProjectFiles> {
        self.files.as_ref()
    }

    /// Sets the status line (the toast): a text to show once.
    pub(crate) fn say(&mut self, t: Text) {
        self.status = Some(t);
        self.status_serial += 1;
    }

    pub(crate) fn say_key(&mut self, key: &'static str) {
        self.say(Text::key(key));
    }

    /// The audio the caller is asked to read into slots, oldest first (each is answered with `slot_loaded` or
    /// `slot_failed`).
    pub fn take_loads(&mut self) -> Vec<SlotLoad> {
        std::mem::take(&mut self.loads)
    }

    pub fn pending_loads(&self) -> &[SlotLoad] {
        &self.loads
    }

    // MARK: open and close

    /// Opens a song folder. One that cannot be opened leaves the song on screen as it was.
    pub fn open(&mut self, dir: &Path, deck: &mut dyn Deck) -> Result<()> {
        self.open_with_force(dir, deck, false)
    }

    /// Opens a song folder, flushing any unsaved edits first unless `force` discards them.
    pub fn open_with_force(&mut self, dir: &Path, deck: &mut dyn Deck, force: bool) -> Result<()> {
        let f = ProjectFiles::new(dir);
        let meta: ProjectMeta = f.read_checked("project.json")?.ok_or_else(|| {
            CoreError::io(f.path("project.json"), std::io::Error::new(std::io::ErrorKind::NotFound, "no project.json: not a song folder"))
        })?;
        crate::link::ops::recover_pending_link_commit(dir)?;
        if let Some(files) = self.files.as_ref() {
            let path = files.path("marks.json");
            if !force {
                if !self.flush(deck) {
                    return Err(CoreError::io(path, std::io::Error::other("marks.json을 저장하지 못했어요")));
                }
            } else {
                self.write_session(deck, false);
            }
        }
        let same_root = self.shown_root.as_deref() == Some(dir);
        let prev_unreadable = same_root && self.marks_unreadable;
        let prev_marks = if same_root { self.marks.clone() } else { Vec::new() };
        let prev_on_disk = if same_root { self.marks_on_disk.clone() } else { Vec::new() };
        let prev_taken = if same_root { self.taken_ai_marks.clone() } else { BTreeMap::new() };
        let prev_taken_on_disk = if same_root { self.taken_ai_marks_on_disk.clone() } else { BTreeMap::new() };
        self.files = Some(f);
        self.root = Some(dir.to_path_buf());
        self.meta = Some(meta);
        self.reset_view();
        // a deleted marker belongs to the project it came from: never bring it back into another one
        let another = !same_root;
        if another {
            self.deleted_mark = None;
            self.undo.clear();
            self.mark_external_epoch.clear();
            self.reset_folds();
            self.pad_short_loop = true;
            self.user_disabled_loop = false;
            self.auto_checkup_tried_root = None;
        }
        self.shown_root = Some(dir.to_path_buf());
        if let Some(f) = self.files.as_mut() {
            for name in WATCHED {
                f.changed(name);
            }
        }
        // the song itself: in slot 0 already when the caller opened the player with it, else read like any slot
        let audio = self.meta.as_ref().map(|m| m.audio.clone()).unwrap_or_default();
        if deck.has_audio(0) {
            self.loaded_files.insert(0, audio.clone());
            self.loading.insert(0, audio);
            self.loaded.insert(0);
        } else {
            self.load_source(0, &audio, None);
        }
        self.reload_lyrics();
        if same_root {
            self.marks = if force { prev_on_disk.clone() } else { prev_marks };
            self.marks_on_disk = prev_on_disk;
            self.taken_ai_marks = if force { prev_taken_on_disk.clone() } else { prev_taken };
            self.taken_ai_marks_on_disk = prev_taken_on_disk;
            self.marks_unreadable = prev_unreadable;
            if !force && (self.marks != self.marks_on_disk || self.taken_ai_marks != self.taken_ai_marks_on_disk) {
                self.marks_dirty = true;
            }
            self.reload_marks();
        } else {
            self.reload_marks_inner(true);
        }
        self.reload_settings();
        self.reload_candidates(deck);
        self.reload_checkup();
        self.reload_suggestions();
        self.reload_donors();
        self.reload_stems();
        self.reload_melody();
        self.reload_tempo();
        self.reload_master(deck);
        let title = self.meta.as_ref().map(|m| m.title.clone()).unwrap_or_default();
        if self.marks_unreadable {
            self.say_key("marks.json을 읽지 못해 저장을 멈췄어요");
        } else {
            self.say(Text::with("%@ 열림", vec![Arg::Text(Text::plain(title))]));
        }
        // last: the marks, lyrics (anchors), stems (an AI mark's stem) and fixes are in
        self.reload_ai_marks();
        self.session_dirty = true;
        self.write_session(deck, true);
        Ok(())
    }

    /// Everything about the song left: what is chosen by hand for another song does not carry over.
    fn reset_view(&mut self) {
        self.peaks_reset();
        self.selection = None;
        self.selected_mark_id = None;
        self.mark_focused = false;
        self.active_slot = 0;
        self.hearing_removed = false;
        self.last_heard = None;
        self.slot_owner = None;
        self.stale_chosen_marks.clear();
        self.strength_baselines.clear();
        self.render_generation.clear();
        self.rendering_generation = None;
        self.marks.clear();
        self.lyrics_offset = 0.0;
        self.taken_ai_marks.clear();
        self.taken_ai_marks_on_disk.clear();
        self.marks_unreadable = false;
        self.marks_write_failed = false;
        self.marks_conflict_marks.clear();
        self.marks_conflict_taken_ai.clear();
        self.marks_dirty = false;
        self.marks_on_disk.clear();
        self.numbers.clear();
        self.candidates.clear();
        self.band_solo = false;
        self.selection_band = None;
        self.checkup = None;
        self.dismissed_findings.clear();
        self.searches.clear();
        self.donor_searches.clear();
        self.dismissed_suggestions.clear();
        self.checking_up = false;
        self.analyzing_beats = false;
        self.searching_mark_id = None;
        self.searching_donors_mark_id = None;
        self.last_accepted_all.clear();
        self.stem_job = None;
        self.settings = AppSettingsFile::default();
        self.stems = None;
        self.melody = None;
        self.tempo = None;
        self.note_part = None;
        self.picked_note = None;
        self.master = None;
        self.codec = None;
        self.codec_partner = None;
        self.rendering_mark_id = None;
        self.render_again.clear();
        self.render_after_stop.clear();
        self.scheduled_renders.clear();
        self.engine_requests.clear();
        self.auto_listen = None;
        self.lines.clear();
        self.words.clear();
        self.line_spans.clear();
        self.mark_drag_start.clear();
        self.pending_vanished_marks.clear();
        self.pending_vanished_open_id = None;
        self.pending_unarchive.clear();
        self.committed_renders.clear();
        self.requested_renders.clear();
        self.queued_archive_tokens.clear();
        self.undispatched_link_renders.clear();
        self.rendering_archive_token = None;
        self.starting_render_id = None;
        self.ai_marks_waiting = false;
        self.deck_needs_sync = false;
    }

    fn peaks_reset(&mut self) {
        self.loaded.clear();
        self.loading.clear();
        self.loaded_files.clear();
        self.slot_candidate.clear();
        self.loads.clear();
        self.spare_loading_id = None;
        self.spare_listen = None;
        self.archived.clear();
    }

    /// The player is about to be replaced (the shell opens a song with a player of its own): the song is
    /// saved with the old player's playhead, and what opening the same song again keeps (undo, the deleted
    /// marker, the folds) stays for [`SongApp::open`].
    pub fn release(&mut self, deck: &dyn Deck) -> Result<()> {
        self.release_with_force(deck, false)
    }

    pub fn release_with_force(&mut self, deck: &dyn Deck, force: bool) -> Result<()> {
        if let Some(files) = self.files.as_ref() {
            let path = files.path("marks.json");
            if !force {
                if !self.flush(deck) {
                    return Err(CoreError::io(path, std::io::Error::other("marks.json을 저장하지 못했어요")));
                }
            } else {
                self.write_session(deck, false);
            }
        }
        self.files = None;
        Ok(())
    }

    /// True when the open project has unsaved marker changes in memory.
    pub fn has_unsaved_marks(&self) -> bool {
        self.files.is_some() && (self.marks_dirty || self.marks != self.marks_on_disk)
    }

    /// 곡 목록: the song is saved and let go. Opening it again brings back every marker and fixed version.
    pub fn close_project(&mut self, deck: &mut dyn Deck, force: bool) -> Result<()> {
        if self.root.is_none() {
            return Ok(());
        }
        if let Some(files) = self.files.as_ref() {
            let path = files.path("marks.json");
            if !force {
                if !self.flush(deck) {
                    return Err(CoreError::io(path, std::io::Error::other("marks.json을 저장하지 못했어요")));
                }
            } else {
                self.write_session(deck, false);
            }
        }
        deck.stop();
        self.reset_view();
        self.deleted_mark = None;
        self.reset_folds();
        self.pad_short_loop = true;
        self.user_disabled_loop = false;
        self.auto_checkup_tried_root = None;
        self.undo.clear();
        self.mark_external_epoch.clear();
        self.files = None;
        self.meta = None;
        self.root = None;
        self.shown_root = None;
        self.status = None;
        self.session_dirty = false;
        Ok(())
    }

    /// On quit and on leaving the project: marks.json and session.json (saying it is closed) now.
    pub fn flush(&mut self, deck: &dyn Deck) -> bool {
        if self.marks_unreadable {
            let absent = self.files.as_ref().is_some_and(|f| !f.exists("marks.json"));
            if absent {
                self.marks_unreadable = false;
                self.marks_on_disk.clear();
                self.taken_ai_marks_on_disk.clear();
                self.marks_dirty = true;
                if !self.write_marks() {
                    return false;
                }
                if !self.has_conflict_draft() {
                    self.say_key("marks.json 저장을 다시 시작했어요");
                }
                self.render_waiting();
            }
        }
        if self.has_unsaved_marks() {
            if !self.write_marks() {
                return false;
            }
        } else {
            let _ = self.marks_broke_unseen();
        }
        if self.marks_write_failed || self.has_conflict_draft() {
            return false;
        }
        self.write_session(deck, false);
        true
    }

    // MARK: the project's files

    /// Looks at the project's files and takes in what another process changed (the engine, an AI, the other
    /// app). Returns the names that changed.
    pub fn poll_files(&mut self, deck: &mut dyn Deck) -> Vec<&'static str> {
        let Some(f) = self.files.as_mut() else { return Vec::new() };
        let changed: Vec<&'static str> = WATCHED.into_iter().filter(|name| f.changed(name)).collect();
        let stopped = self.marks_unreadable;
        for name in &changed {
            self.reload(name, deck);
        }
        // last, as on the Mac: AI marks that waited while saving was stopped come in once marks.json reads again
        if !changed.contains(&"ai_marks.json") && (stopped || self.ai_marks_waiting) && !self.marks_unreadable {
            self.reload_ai_marks();
            self.sync_deck(deck);
        }
        if !self.pending_unarchive.is_empty() {
            self.retry_pending_unarchives();
        }
        changed
    }

    /// Takes in one file again (its name as in the project).
    pub fn reload(&mut self, name: &str, deck: &mut dyn Deck) {
        match name {
            "project.json" => self.reload_project_meta(),
            "lyrics.json" => self.reload_lyrics(),
            "candidates.json" => self.reload_candidates(deck),
            "marks.json" => {
                self.reload_marks();
                self.sync_deck(deck);
            }
            "app.json" => self.reload_settings(),
            "checkup.json" => self.reload_checkup(),
            "suggestions.json" => self.reload_suggestions(),
            "donors.json" => self.reload_donors(),
            "stems.json" => {
                let prev = self.stems.clone();
                self.reload_stems();
                if self.stems != prev {
                    deck.clear_stems();
                    self.session_dirty = true;
                }
            }
            "melody.json" => self.reload_melody(),
            "tempo.json" => self.reload_tempo(),
            "master.json" => self.reload_master(deck),
            "codec.json" => self.reload_codec(deck),
            "ai_marks.json" => {
                self.reload_ai_marks();
                self.sync_deck(deck);
            }
            _ => {}
        }
    }

    fn read<T: serde::de::DeserializeOwned>(&mut self, name: &str) -> Option<T> {
        let f = self.files.as_mut()?;
        f.changed(name);
        f.read(name)
    }

    fn reload_project_meta(&mut self) {
        if let Some(m) = self.read::<ProjectMeta>("project.json") {
            self.meta = Some(m);
        }
    }

    fn reload_checkup(&mut self) {
        self.checkup = self.read("checkup.json");
    }

    fn reload_stems(&mut self) {
        self.stems = self.read("stems.json");
    }

    pub(crate) fn stem_matches(&self, index: usize, path: Option<&str>) -> bool {
        match path {
            None => true,
            Some(path) => self
                .stems
                .as_ref()
                .and_then(|s| s.present().into_iter().nth(index))
                .is_some_and(|p| p.file.as_deref() == Some(path)),
        }
    }

    pub(crate) fn chosen_fixes_snapshot(&self) -> Vec<(String, String, Option<String>)> {
        let mut out: Vec<(String, String, Option<String>)> = self
            .marks
            .iter()
            .filter_map(|m| {
                let cid = m.chosen_candidate_id.as_deref()?;
                if cid == "original" {
                    return None;
                }
                Some((
                    m.id.clone(),
                    cid.to_string(),
                    self.candidate(cid).map(|c| c.file.clone()),
                ))
            })
            .collect();
        out.sort();
        out
    }

    pub(crate) fn reload_candidates_if_changed(&mut self, deck: &mut dyn Deck) {
        let changed = self.files.as_mut().is_some_and(|f| f.changed("candidates.json"));
        if changed {
            self.reload_candidates(deck);
        }
    }

    fn reload_melody(&mut self) {
        let had = self.melody.is_some();
        self.melody = self.read("melody.json");
        self.melody_changed(had);
    }

    fn reload_tempo(&mut self) {
        self.tempo = self.read("tempo.json");
    }

    fn reload_lyrics(&mut self) {
        self.link_revision += 1;
        self.lines = self.read::<LyricsFile>("lyrics.json").map(|l| l.lines).unwrap_or_default();
        self.rebuild_words();
    }

    fn reload_settings(&mut self) {
        let s: AppSettingsFile = self.read("app.json").unwrap_or_default();
        self.apply_loaded_settings(s, true);
        if !self.pending_unarchive.is_empty() {
            self.retry_pending_unarchives();
        }
    }

    fn apply_loaded_settings(&mut self, s: AppSettingsFile, force_rebuild: bool) {
        let prev_offset = self.lyrics_offset;
        self.link_revision += 1;
        self.lyrics_offset = s.lyrics_offset;
        self.dismissed_findings = s.dismissed_findings.iter().flatten().cloned().collect();
        self.dismissed_suggestions = s.dismissed_suggestions.iter().flatten().cloned().collect();
        self.archived = s.archived_candidates.iter().flatten().cloned().collect();
        self.settings = s;
        if force_rebuild || (prev_offset - self.lyrics_offset).abs() > 1e-9 {
            self.rebuild_words();
        }
        self.sync_spectrum_preference();
        self.sync_take_fold();
    }

    /// Reads `app.json` under `.app-write.lock`, applies a fallible mutation to only the caller's fields,
    /// publishes conditionally, mirrors the resulting disk document into memory, and returns the exact bytes published.
    pub(crate) fn mutate_settings_checked_capturing(
        &mut self,
        mut mutate: impl FnMut(&mut AppSettingsFile) -> Result<bool>,
    ) -> Result<(bool, Option<file_tx::WriteBytes>)> {
        let Some(root) = self.root.clone() else {
            return Ok((false, None));
        };
        if self.files.is_none() {
            let mut next = self.settings.clone();
            if mutate(&mut next)? {
                self.apply_loaded_settings(next, false);
                return Ok((true, None));
            }
            return Ok((false, None));
        }
        let (wb, disk) = file_tx::update_app_settings_checked_capturing(&root, mutate)?;
        let written = wb.is_some();
        if written {
            if let Some(files_mut) = self.files.as_mut() {
                files_mut.mark_seen("app.json");
            }
        }
        self.apply_loaded_settings(disk, false);
        if !self.pending_unarchive.is_empty() {
            self.retry_pending_unarchives();
        }
        Ok((written, wb))
    }

    /// Reads `app.json` under `.app-write.lock`, applies a fallible mutation to only the caller's fields,
    /// publishes conditionally, and mirrors the resulting disk document into memory.
    pub(crate) fn mutate_settings_checked(
        &mut self,
        mutate: impl FnMut(&mut AppSettingsFile) -> Result<bool>,
    ) -> Result<bool> {
        self.mutate_settings_checked_capturing(mutate).map(|(w, _)| w)
    }

    /// Reads `app.json` under `.app-write.lock`, mutates only the caller's fields,
    /// publishes conditionally, and mirrors the resulting disk document into memory.
    pub(crate) fn mutate_settings(&mut self, mut mutate: impl FnMut(&mut AppSettingsFile) -> bool) -> Result<bool> {
        self.mutate_settings_checked(|disk| Ok(mutate(disk)))
    }

    /// Removes a candidate ID from `archived_candidates` on disk while preserving other fields.
    #[cfg(test)]
    pub(crate) fn unarchive_candidate_for_render(&mut self, candidate_id: &str) -> Result<bool> {
        if self.files.is_none() {
            let removed = self.archived.remove(candidate_id);
            self.pending_unarchive.remove(candidate_id);
            return Ok(removed);
        }
        let Some(root) = self.root.clone() else {
            return Ok(false);
        };
        match file_tx::unarchive_candidate_on_disk(&root, candidate_id) {
            Ok(Some(disk)) => {
                if let Some(files_mut) = self.files.as_mut() {
                    files_mut.mark_seen("app.json");
                }
                self.apply_loaded_settings(disk, false);
                self.pending_unarchive.remove(candidate_id);
                Ok(true)
            }
            Ok(None) => {
                self.pending_unarchive.remove(candidate_id);
                Ok(false)
            }
            Err(e) => {
                let expected = file_tx::archive_token_of(&self.settings, candidate_id);
                self.pending_unarchive.insert(candidate_id.to_string(), expected);
                Err(e)
            }
        }
    }

    pub(crate) fn retry_pending_unarchives(&mut self) {
        if self.pending_unarchive.is_empty() {
            return;
        }
        let Some(root) = self.root.clone() else {
            return;
        };
        let entries: Vec<(String, Option<String>)> = self
            .pending_unarchive
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        for (cid, expected_token) in entries {
            match file_tx::unarchive_candidate_on_disk_if_token(&root, &cid, expected_token.as_deref()) {
                Ok(Some(disk)) => {
                    if let Some(files_mut) = self.files.as_mut() {
                        files_mut.mark_seen("app.json");
                    }
                    self.apply_loaded_settings(disk, false);
                    self.pending_unarchive.remove(&cid);
                }
                Ok(None) => {
                    self.pending_unarchive.remove(&cid);
                }
                Err(_) => {}
            }
        }
    }

    pub(crate) fn take_pending_unarchives(&mut self) -> Vec<(String, Option<String>)> {
        std::mem::take(&mut self.pending_unarchive).into_iter().collect()
    }

    pub(crate) fn adopt_pending_unarchives(&mut self, items: Vec<(String, Option<String>)>) {
        for (cid, token) in items {
            self.pending_unarchive.insert(cid, token);
        }
    }

    pub(crate) fn current_archive_token(&self, candidate_id: &str) -> Option<String> {
        if let (Some(root), true) = (self.root.as_deref(), self.files.is_some()) {
            match ProjectFiles::new(root).read_checked::<AppSettingsFile>("app.json") {
                Ok(Some(disk)) => return file_tx::archive_token_of(&disk, candidate_id),
                Ok(None) => return None,
                Err(_) => return file_tx::archive_token_of(&self.settings, candidate_id),
            }
        }
        file_tx::archive_token_of(&self.settings, candidate_id)
    }

    /// Updates `self.settings.master` atomically against the current `app.json` on disk.
    /// Preserves unrelated fields from disk, never overwrites an unreadable file, and refuses
    /// when `expected` does not match the current master settings or disk changed mid-publish.
    pub(crate) fn set_master_settings_checked(
        &mut self,
        settings: crate::model::MasterSettings,
        expected: Option<&crate::model::MasterSettings>,
    ) -> std::result::Result<(), &'static str> {
        let Some(root) = self.root.clone() else {
            if let Some(exp) = expected {
                if self.master_settings().normalized() != exp.normalized() {
                    return Err("master_settings_changed");
                }
            }
            self.settings.master = Some(settings);
            return Ok(());
        };
        if self.files.is_none() {
            if let Some(exp) = expected {
                if self.master_settings().normalized() != exp.normalized() {
                    return Err("master_settings_changed");
                }
            }
            self.settings.master = Some(settings);
            return Ok(());
        };
        let app_path = self.files.as_ref().expect("checked").path("app.json");
        #[allow(clippy::large_enum_variant)]
        enum SettingsTx {
            Published(AppSettingsFile),
            Conflict,
            Unreadable,
            WriteFailed,
        }
        let outcome = file_tx::with_project_write_lock(&root, || {
            let before = match file_tx::read_raw_optional(&app_path) {
                Ok(b) => b,
                Err(_) => return Ok(SettingsTx::Unreadable),
            };
            let mut disk = match before.as_deref() {
                None => AppSettingsFile::default(),
                Some(bytes) => {
                    if file_tx::check_schema_version_bytes("app.json", bytes).is_err() {
                        return Ok(SettingsTx::WriteFailed);
                    }
                    match serde_json::from_slice::<AppSettingsFile>(bytes) {
                        Ok(d) => d,
                        Err(_) => return Ok(SettingsTx::Unreadable),
                    }
                }
            };
            if let Some(exp) = expected {
                let exp_norm = exp.normalized();
                let disk_master = disk.master.clone().unwrap_or_default().normalized();
                if disk_master != exp_norm {
                    return Ok(SettingsTx::Conflict);
                }
            }
            disk.master = (settings.normalized() != crate::model::MasterSettings::default()).then_some(settings);
            match file_tx::publish_json_if_unchanged(&app_path, "app.json", before.as_deref(), &disk) {
                Ok(file_tx::PublishOutcome::Published) => Ok(SettingsTx::Published(disk)),
                Ok(file_tx::PublishOutcome::Conflict) => Ok(SettingsTx::Conflict),
                Err(_) => Ok(SettingsTx::WriteFailed),
            }
        });
        match outcome {
            Ok(SettingsTx::Published(disk)) => {
                if let Some(files_mut) = self.files.as_mut() {
                    files_mut.mark_seen("app.json");
                }
                self.link_revision += 1;
                self.lyrics_offset = disk.lyrics_offset;
                self.dismissed_findings = disk.dismissed_findings.iter().flatten().cloned().collect();
                self.dismissed_suggestions = disk.dismissed_suggestions.iter().flatten().cloned().collect();
                self.archived = disk.archived_candidates.iter().flatten().cloned().collect();
                self.settings = disk;
                self.rebuild_words();
                self.sync_spectrum_preference();
                self.sync_take_fold();
                Ok(())
            }
            Ok(SettingsTx::Conflict) => {
                self.reload_settings();
                Err("master_settings_changed")
            }
            Ok(SettingsTx::Unreadable) => Err("app_json_unreadable"),
            Ok(SettingsTx::WriteFailed) | Err(_) => Err("app_json_write_failed"),
        }
    }

    /// Verifies that `app.json` master settings match the snapshot the user approved before launching the engine.
    pub(crate) fn verify_master_settings_on_disk(
        &mut self,
        expected: Option<&crate::model::MasterSettings>,
    ) -> std::result::Result<(), &'static str> {
        let Some(files) = self.files.as_ref() else {
            if let Some(exp) = expected {
                if self.master_settings().normalized() != exp.normalized() {
                    return Err("master_settings_changed");
                }
            }
            return Ok(());
        };
        let disk = match files.read_checked::<AppSettingsFile>("app.json") {
            Ok(d) => d,
            Err(_) => return Err("app_json_unreadable"),
        };
        if let Some(exp) = expected {
            let exp_norm = exp.normalized();
            let disk_master = disk
                .as_ref()
                .and_then(|d| d.master.as_ref())
                .cloned()
                .unwrap_or_default()
                .normalized();
            if disk_master != exp_norm || self.master_settings().normalized() != exp_norm {
                self.reload_settings();
                return Err("master_settings_changed");
            }
        }
        Ok(())
    }

    fn rebuild_words(&mut self) {
        let mut out: Vec<FlatWord> = Vec::new();
        let mut spans: Vec<LineSpan> = Vec::new();
        for (li, line) in self.lines.iter().enumerate() {
            let first = out.len();
            for (wi, w) in line.words.iter().enumerate() {
                out.push(FlatWord {
                    id: out.len(),
                    line: li as i64 + 1,
                    index: wi as i64,
                    text: w.w.clone(),
                    s: w.s + self.lyrics_offset,
                    e: w.e + self.lyrics_offset,
                    est: w.est,
                });
            }
            let ws = &out[first..];
            let s = ws.first().map_or(line.start + self.lyrics_offset, |w| w.s);
            let top = ws.iter().map(|w| w.e).fold(f64::NEG_INFINITY, f64::max);
            let e = if ws.is_empty() { line.end + self.lyrics_offset } else { top }.max(s);
            spans.push(LineSpan { index: li, text: line.text.clone(), section: line.section.clone(), s, e, words: first..out.len() });
        }
        self.words = out;
        self.line_spans = spans;
        self.refresh_anchors();
    }

    /// 가사 타이밍: the words move by `delta` seconds (app.json `lyrics_offset`); the marks stay where they are
    /// and only the words they are described by follow.
    pub fn try_nudge_lyrics(&mut self, delta: f64) -> Result<bool> {
        if self.meta.is_none() || !delta.is_finite() {
            return Ok(false);
        }
        let wrote = self.mutate_settings(|disk| {
            disk.lyrics_offset = round_to(disk.lyrics_offset + delta, 3);
            true
        })?;
        if wrote {
            self.say(Text::with("가사 오프셋 %+.2f초", vec![Arg::Float(self.lyrics_offset)]));
        }
        Ok(wrote)
    }

    pub fn nudge_lyrics(&mut self, delta: f64) {
        let _ = self.try_nudge_lyrics(delta);
    }

    pub fn try_reset_lyrics_offset(&mut self) -> Result<bool> {
        if self.meta.is_none() {
            return Ok(false);
        }
        let wrote = self.mutate_settings(|disk| {
            if disk.lyrics_offset == 0.0 {
                return false;
            }
            disk.lyrics_offset = 0.0;
            true
        })?;
        if wrote {
            self.say(Text::with("가사 오프셋 %+.2f초", vec![Arg::Float(self.lyrics_offset)]));
        }
        Ok(wrote)
    }

    pub fn reset_lyrics_offset(&mut self) {
        let _ = self.try_reset_lyrics_offset();
    }

    pub fn lyrics_offset(&self) -> f64 {
        self.lyrics_offset
    }

    /// The lyric lines where they are sung (their words' span), for the timeline's 가사 lane.
    pub fn line_spans(&self) -> &[LineSpan] {
        &self.line_spans
    }

    /// The line sung at a time.
    pub fn line_span(&self, t: f64) -> Option<&LineSpan> {
        self.line_spans.iter().find(|l| l.s <= t && t <= l.e)
    }

    /// Marks describe their place by the nearest word: when the word times change the mark stays where it is
    /// and only that description follows.
    fn refresh_anchors(&mut self) {
        if self.words.is_empty() || self.marks.is_empty() {
            return;
        }
        let mut changed = false;
        for i in 0..self.marks.len() {
            let a = self.anchor_for(self.marks[i].start);
            if a != self.marks[i].anchor {
                self.marks[i].anchor = a;
                changed = true;
            }
        }
        if changed {
            self.save_marks();
        }
    }

    pub(crate) fn word_at(&self, t: f64) -> Option<&FlatWord> {
        self.words.iter().find(|w| w.s <= t && t < w.e)
    }

    /// The word a time is described by: the one sung there, else the next within 1.5 s, else the last before.
    pub fn anchor_for(&self, t: f64) -> Option<crate::model::Anchor> {
        if self.words.is_empty() {
            return None;
        }
        let w = self
            .word_at(t)
            .or_else(|| self.words.iter().find(|w| w.s >= t && w.s - t <= 1.5))
            .or_else(|| self.words.iter().rev().find(|w| w.e <= t))
            .unwrap_or(&self.words[0]);
        Some(crate::model::Anchor {
            line: w.line,
            word: w.index,
            text: w.text.clone(),
            word_start: round_to(w.s, 3),
            offset: round_to(t - w.s, 3),
            est: w.est,
            extra: Default::default(),
        })
    }

    pub(crate) fn mark_external_epoch(&self, id: &str) -> u64 {
        self.mark_external_epoch.get(id).copied().unwrap_or(0)
    }

    pub(crate) fn note_external_mark_changes(&mut self, disk_marks: &[Mark]) {
        let prev_counts = marks::id_counts(&self.marks_on_disk);
        let disk_counts = marks::id_counts(disk_marks);
        let mut prev_by_id: std::collections::HashMap<&str, &Mark> = std::collections::HashMap::new();
        for m in &self.marks_on_disk {
            if prev_counts.get(m.id.as_str()) == Some(&1) {
                prev_by_id.insert(m.id.as_str(), m);
            }
        }
        let mut changed_ids: BTreeSet<String> = BTreeSet::new();
        for (id, &disk_count) in &disk_counts {
            if disk_count > 1 {
                changed_ids.insert((*id).to_string());
                continue;
            }
            let Some(disk_m) = disk_marks.iter().find(|m| m.id == *id) else { continue };
            match prev_by_id.get(id) {
                Some(prev_m) if prev_counts.get(id) == Some(&1) && **prev_m == *disk_m => {}
                _ => {
                    changed_ids.insert((*id).to_string());
                }
            }
        }
        for id in prev_counts.keys() {
            if !disk_counts.contains_key(id) {
                changed_ids.insert((*id).to_string());
            }
        }
        for id in changed_ids {
            if let Some(drag) = self.mark_drag_start.get_mut(&id) {
                drag.invalidated = true;
            }
            let entry = self.mark_external_epoch.entry(id).or_insert(0);
            *entry = entry.wrapping_add(1);
        }
    }

    pub(crate) fn prune_externally_changed_renders(&mut self, skip_ids: &BTreeSet<String>) {
        let disk_counts = marks::id_counts(&self.marks_on_disk);
        let mut all_ids: BTreeSet<String> = BTreeSet::new();
        for id in self
            .committed_renders
            .keys()
            .chain(self.requested_renders.keys())
            .chain(self.queued_archive_tokens.keys())
            .chain(self.render_again.iter())
            .chain(self.scheduled_renders.iter())
            .chain(self.render_after_stop.iter())
        {
            if !skip_ids.contains(id) {
                all_ids.insert(id.clone());
            }
        }
        let mut drop_ids: BTreeSet<String> = BTreeSet::new();
        let mut suppress_live: BTreeSet<String> = BTreeSet::new();
        let mut next_committed = BTreeMap::new();
        for id in skip_ids {
            if let Some(entry) = self.committed_renders.get(id) {
                next_committed.insert(id.clone(), entry.clone());
            }
        }
        for id in all_ids {
            if disk_counts.get(id.as_str()).copied().unwrap_or(0) > 1 {
                drop_ids.insert(id);
                continue;
            }
            let absent_in_mem = !self.marks_unreadable && self.marks.iter().all(|m| m.id != id);
            match self.committed_renders.get(&id).cloned() {
                Some((Some(s), tok)) => {
                    let disk_matches_committed = disk_counts.get(id.as_str()) == Some(&1)
                        && self
                            .marks_on_disk
                            .iter()
                            .any(|d| d.id == id && marks::same_render_input(d, &s));
                    if disk_matches_committed {
                        next_committed.insert(id.clone(), (Some(s), tok));
                        if absent_in_mem {
                            suppress_live.insert(id);
                        }
                    } else if absent_in_mem {
                        drop_ids.insert(id);
                    } else {
                        let mem_matches_disk = self
                            .marks
                            .iter()
                            .find(|m| m.id == id)
                            .is_none_or(|m| {
                                self.marks_on_disk
                                    .iter()
                                    .any(|d| d.id == id && marks::same_render_input(d, m))
                            });
                        if mem_matches_disk {
                            drop_ids.insert(id);
                        }
                    }
                }
                Some((None, tok)) => {
                    if disk_counts.get(id.as_str()) == Some(&1) {
                        if let Some(d) = self.marks_on_disk.iter().find(|d| d.id == id).cloned() {
                            if !absent_in_mem
                                && !matches!(self.requested_renders.get(&id), Some(Some(_)))
                            {
                                self.requested_renders.insert(id.clone(), Some(d.clone()));
                            }
                            next_committed.insert(id.clone(), (Some(d), tok));
                            if absent_in_mem {
                                suppress_live.insert(id);
                            }
                        }
                    } else {
                        drop_ids.insert(id);
                    }
                }
                None => {
                    if absent_in_mem {
                        drop_ids.insert(id);
                    } else if let Some(Some(req)) = self.requested_renders.get(&id) {
                        if !self
                            .marks
                            .iter()
                            .any(|m| m.id == id && marks::same_render_input(m, req))
                        {
                            drop_ids.insert(id);
                        }
                    }
                }
            }
        }
        self.committed_renders = next_committed;
        if !suppress_live.is_empty() {
            for id in &suppress_live {
                self.requested_renders.remove(id);
                self.render_after_stop.remove(id);
            }
            self.render_again.retain(|x| !suppress_live.contains(x));
            self.scheduled_renders.retain(|x| !suppress_live.contains(x));
        }
        if !drop_ids.is_empty() {
            for id in &drop_ids {
                self.requested_renders.remove(id);
                self.queued_archive_tokens.remove(id);
                self.render_after_stop.remove(id);
            }
            self.render_again.retain(|x| !drop_ids.contains(x));
            self.scheduled_renders.retain(|x| !drop_ids.contains(x));
        }
    }

    pub(crate) fn reload_marks(&mut self) {
        self.reload_marks_inner(false);
    }

    fn reload_marks_inner(&mut self, initial: bool) {
        self.link_revision += 1;
        let before_marks = self.marks.clone();
        let had_unsaved = !initial && (self.marks_dirty || self.marks != self.marks_on_disk || self.taken_ai_marks != self.taken_ai_marks_on_disk);
        let Some(f) = self.files.as_mut() else { return };
        f.changed("marks.json");
        let exists = f.exists("marks.json");
        let file: Option<MarksFile> = f.read("marks.json");
        let Some(file) = file else {
            if exists {
                // there but unreadable: keep the marks shown, and write nothing over the file until it reads again
                self.marks_unreadable = true;
                self.say_key("marks.json을 읽지 못해 저장을 멈췄어요");
                return;
            }
            if !self.marks_unreadable {
                if !initial && !self.marks_on_disk.is_empty() {
                    self.note_external_mark_changes(&[]);
                }
                if had_unsaved {
                    let base_marks = self.marks_on_disk.clone();
                    let mem_marks = self.marks.clone();
                    let base_taken = self.taken_ai_marks_on_disk.clone();
                    let mem_taken = self.taken_ai_marks.clone();
                    let merged = merge_after_stop(&base_marks, &mem_marks, &[]);
                    let conflict = self.record_merge_conflicts(
                        &base_marks,
                        &mem_marks,
                        &[],
                        &merged,
                        &base_taken,
                        &mem_taken,
                        &mem_taken,
                    );
                    self.marks = merged;
                    self.marks_dirty = !self.marks.is_empty();
                    if conflict {
                        self.say_key("marks.json을 저장하지 못했어요");
                    } else if !self.marks_dirty {
                        self.marks_write_failed = false;
                    }
                } else {
                    self.marks.clear();
                }
                self.marks_on_disk.clear();
                self.taken_ai_marks_on_disk.clear();
                self.prune_externally_changed_renders(&BTreeSet::new());
                self.note_vanished_marks(&before_marks);
                if !initial && self.marks != before_marks {
                    self.deck_needs_sync = true;
                }
                self.after_marks_changed();
                if self.marks_dirty {
                    self.write_marks();
                }
                return;
            }
            // the file that did not read was moved away: the marks kept meanwhile are the only copy
            self.marks_unreadable = false;
            self.marks_on_disk.clear();
            self.taken_ai_marks_on_disk.clear();
            self.marks_dirty = true;
            if !self.write_marks() {
                return;
            }
            self.say_key("marks.json 저장을 다시 시작했어요");
            self.render_waiting();
            return;
        };
        let recovered = self.marks_unreadable;
        let preserve_dirty = recovered || had_unsaved;
        if !initial && file.marks != self.marks_on_disk {
            self.note_external_mark_changes(&file.marks);
        }
        let base_marks = self.marks_on_disk.clone();
        let mem_marks = self.marks.clone();
        let base_taken = self.taken_ai_marks_on_disk.clone();
        let mem_taken = self.taken_ai_marks.clone();
        let merged = if preserve_dirty {
            merge_after_stop(&base_marks, &mem_marks, &file.marks)
        } else {
            file.marks.clone()
        };
        let disk_taken = file.taken_ai_marks.clone().unwrap_or_default();
        let merged_taken = merge_taken_ai_marks(&base_taken, &mem_taken, &disk_taken);
        let conflict = had_unsaved
            && self.record_merge_conflicts(
                &base_marks,
                &mem_marks,
                &file.marks,
                &merged,
                &base_taken,
                &mem_taken,
                &merged_taken,
            );
        self.marks_unreadable = false;
        self.marks = merged;
        self.marks_on_disk = file.marks.clone();
        self.prune_externally_changed_renders(&BTreeSet::new());
        self.taken_ai_marks = merged_taken;
        self.taken_ai_marks_on_disk = disk_taken.clone();
        self.note_vanished_marks(&before_marks);
        if !initial && self.marks != before_marks {
            self.deck_needs_sync = true;
        }
        if preserve_dirty && (self.marks != file.marks || self.taken_ai_marks != disk_taken) {
            self.marks_dirty = true;
            self.write_marks();
            if conflict {
                self.say_key("marks.json을 저장하지 못했어요");
            }
        } else if had_unsaved {
            self.marks_dirty = false;
            if conflict {
                self.say_key("marks.json을 저장하지 못했어요");
            } else {
                self.marks_write_failed = false;
            }
        }
        self.after_marks_changed();
        if recovered && !self.marks_unreadable && !conflict && !self.marks_write_failed && !self.has_conflict_draft() {
            self.say_key("marks.json 저장을 다시 시작했어요");
            self.render_waiting();
        }
    }

    pub(crate) fn note_vanished_marks(&mut self, before: &[Mark]) {
        for m in before {
            if !self.marks.iter().any(|cur| cur.id == m.id) {
                if self.selected_mark_id.as_deref() == Some(m.id.as_str()) {
                    self.pending_vanished_open_id = Some(m.id.clone());
                }
                self.pending_vanished_marks.insert(m.id.clone());
                self.deck_needs_sync = true;
            }
        }
    }

    /// The open marker may have changed or gone: what follows it (the band, the folds) follows.
    pub(crate) fn after_marks_changed(&mut self) {
        if self.selected_mark_id.as_deref().is_some_and(|id| !self.marks.iter().any(|m| m.id == id)) {
            self.selected_mark_id = None;
            self.mark_focused = false;
            self.deck_needs_sync = true;
        }
        if self.band_solo && self.solo_band().is_none() {
            self.band_solo = false;
            self.deck_needs_sync = true;
        }
        self.sync_spectrum_preference();
        self.sync_take_fold();
    }

    /// marks.json: the marks and the receipts for AI marks, together.
    pub(crate) fn marks_file(&self) -> MarksFile {
        let mut f = MarksFile::new(self.marks.clone());
        f.taken_ai_marks = (!self.taken_ai_marks.is_empty()).then(|| self.taken_ai_marks.clone());
        f
    }

    pub(crate) fn has_conflict_draft(&self) -> bool {
        !self.marks_conflict_marks.is_empty() || !self.marks_conflict_taken_ai.is_empty()
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn record_merge_conflicts(
        &mut self,
        base: &[Mark],
        mine: &[Mark],
        file: &[Mark],
        merged: &[Mark],
        base_taken: &BTreeMap<String, String>,
        mine_taken: &BTreeMap<String, String>,
        merged_taken: &BTreeMap<String, String>,
    ) -> bool {
        let mut any = false;
        if mine != base && file != base {
            let mut ids = BTreeSet::new();
            for m in base.iter().chain(mine).chain(file) {
                ids.insert(m.id.as_str());
            }
            for id in ids {
                let b: Vec<&Mark> = base.iter().filter(|m| m.id == id).collect();
                let m: Vec<Mark> = mine.iter().filter(|m| m.id == id).cloned().collect();
                let m_refs: Vec<&Mark> = m.iter().collect();
                if m_refs != b {
                    let r: Vec<&Mark> = merged.iter().filter(|mk| mk.id == id).collect();
                    if r != m_refs {
                        self.marks_conflict_marks.insert(id.to_string(), m);
                        any = true;
                    }
                }
            }
        }
        for (k, v) in mine_taken {
            if base_taken.get(k) != Some(v) && merged_taken.get(k) != Some(v) {
                self.marks_conflict_taken_ai.insert(k.clone(), v.clone());
                any = true;
            }
        }
        any
    }

    pub(crate) fn recovery_marks_file(&self) -> MarksFile {
        if !self.has_conflict_draft() {
            return self.marks_file();
        }
        let mut out: Vec<Mark> = Vec::new();
        let mut handled_ids: BTreeSet<String> = BTreeSet::new();
        for m in &self.marks {
            if !handled_ids.insert(m.id.clone()) {
                continue;
            }
            if let Some(conflict_rows) = self.marks_conflict_marks.get(&m.id) {
                let live_rows: Vec<&Mark> = self.marks.iter().filter(|x| x.id == m.id).collect();
                let disk_rows: Vec<&Mark> = self.marks_on_disk.iter().filter(|x| x.id == m.id).collect();
                if live_rows == disk_rows {
                    out.extend(conflict_rows.iter().cloned());
                } else {
                    out.extend(live_rows.into_iter().cloned());
                }
            } else {
                out.extend(self.marks.iter().filter(|x| x.id == m.id).cloned());
            }
        }
        for (id, conflict_rows) in &self.marks_conflict_marks {
            if !handled_ids.contains(id) {
                out.extend(conflict_rows.iter().cloned());
            }
        }
        if !out.windows(2).all(|w| w[0].start <= w[1].start) {
            out.sort_by(|a, b| a.start.total_cmp(&b.start));
        }
        let mut taken = self.taken_ai_marks.clone();
        for (k, v) in &self.marks_conflict_taken_ai {
            if self.taken_ai_marks.get(k) == self.taken_ai_marks_on_disk.get(k) {
                taken.insert(k.clone(), v.clone());
            }
        }
        let mut f = MarksFile::new(out);
        f.taken_ai_marks = (!taken.is_empty()).then_some(taken);
        f
    }

    /// Reconcile any unpolled external edits in marks.json into memory before mutating or replaying steps.
    pub(crate) fn reconcile_marks_from_disk(&mut self) {
        if self.files.is_none() || self.marks_unreadable {
            return;
        }
        let disk = match self.files.as_ref().expect("checked").read_checked::<MarksFile>("marks.json") {
            Ok(file) => file,
            Err(_) => {
                self.reload_marks();
                return;
            }
        };
        let before_marks = self.marks.clone();
        let base_marks = self.marks_on_disk.clone();
        let base_taken = self.taken_ai_marks_on_disk.clone();
        let mem_taken = self.taken_ai_marks.clone();
        let had_unsaved = self.marks_dirty || self.marks != self.marks_on_disk || self.taken_ai_marks != self.taken_ai_marks_on_disk;
        match disk {
            Some(disk) => {
                let mut changed = false;
                let disk_taken = disk.taken_ai_marks.unwrap_or_default();
                let merged_taken = merge_taken_ai_marks(&base_taken, &mem_taken, &disk_taken);
                if disk.marks != base_marks {
                    let merged = merge_after_stop(&base_marks, &before_marks, &disk.marks);
                    if had_unsaved {
                        self.record_merge_conflicts(&base_marks, &before_marks, &disk.marks, &merged, &base_taken, &mem_taken, &merged_taken);
                    }
                    self.note_external_mark_changes(&disk.marks);
                    self.marks = merged;
                    self.marks_on_disk = disk.marks;
                    self.prune_externally_changed_renders(&BTreeSet::new());
                    changed = true;
                } else if had_unsaved {
                    self.record_merge_conflicts(&base_marks, &before_marks, &disk.marks, &before_marks, &base_taken, &mem_taken, &merged_taken);
                }
                self.taken_ai_marks = merged_taken;
                self.taken_ai_marks_on_disk = disk_taken;
                if changed {
                    self.note_vanished_marks(&before_marks);
                    if self.marks != before_marks {
                        self.deck_needs_sync = true;
                    }
                    self.after_marks_changed();
                }
            }
            None => {
                if !base_marks.is_empty() {
                    let merged = merge_after_stop(&base_marks, &before_marks, &[]);
                    if had_unsaved {
                        self.record_merge_conflicts(&base_marks, &before_marks, &[], &merged, &base_taken, &mem_taken, &mem_taken);
                    }
                    self.note_external_mark_changes(&[]);
                    self.marks = merged;
                    self.marks_on_disk.clear();
                    self.prune_externally_changed_renders(&BTreeSet::new());
                    self.note_vanished_marks(&before_marks);
                    if self.marks != before_marks {
                        self.deck_needs_sync = true;
                    }
                    self.after_marks_changed();
                }
                self.taken_ai_marks_on_disk.clear();
            }
        }
    }

    /// Saves the marks (the Mac app waits 0.25 s; here it is written at once, which the next read sees the same).
    pub(crate) fn save_marks(&mut self) {
        self.marks_dirty = true;
        if !self.defer_mark_saves {
            self.write_marks();
        }
        self.session_dirty = true;
    }

    /// Writes marks.json now. False when nothing was written (saving stopped: the file there does not read).
    pub(crate) fn write_marks(&mut self) -> bool {
        self.write_marks_capturing().is_ok()
    }

    pub(crate) fn record_undispatched_link_render(&mut self, mark_id: &str, client_id: &str, op_id: &str) {
        self.undispatched_link_renders
            .entry(mark_id.to_string())
            .or_default()
            .push((client_id.to_string(), op_id.to_string()));
    }

    pub(crate) fn take_undispatched_link_renders(&mut self) -> Vec<(String, String)> {
        std::mem::take(&mut self.undispatched_link_renders)
            .into_values()
            .flatten()
            .collect()
    }

    /// Prepares `marks.json` bytes while the caller already holds `.app-write.lock`, without publishing yet.
    pub(crate) fn prepare_marks_write_under_lock(&mut self, force_write: bool) -> PreparedMarksWrite {
        let Some(files) = self.files.as_ref() else {
            return PreparedMarksWrite::WriteError;
        };
        if self.marks_unreadable {
            return PreparedMarksWrite::DecodeError;
        }
        let marks_path = files.path("marks.json");
        let before = match file_tx::read_raw_optional(&marks_path) {
            Ok(b) => b,
            Err(_) => return PreparedMarksWrite::DecodeError,
        };
        let before_marks = self.marks.clone();
        let mut extra = Default::default();
        match before.as_deref() {
            Some(bytes) => {
                if file_tx::check_schema_version_bytes("marks.json", bytes).is_err() {
                    return PreparedMarksWrite::WriteError;
                }
                let disk = match serde_json::from_slice::<MarksFile>(bytes) {
                    Ok(file) => file,
                    Err(_) => return PreparedMarksWrite::DecodeError,
                };
                let had_unsaved = self.marks_dirty || self.marks != self.marks_on_disk || self.taken_ai_marks != self.taken_ai_marks_on_disk;
                let base_marks = self.marks_on_disk.clone();
                let base_taken = self.taken_ai_marks_on_disk.clone();
                let mem_taken = self.taken_ai_marks.clone();
                let disk_taken = disk.taken_ai_marks.unwrap_or_default();
                let merged_taken = merge_taken_ai_marks(&base_taken, &mem_taken, &disk_taken);
                if disk.marks != base_marks {
                    let merged = merge_after_stop(&base_marks, &before_marks, &disk.marks);
                    if had_unsaved {
                        self.record_merge_conflicts(&base_marks, &before_marks, &disk.marks, &merged, &base_taken, &mem_taken, &merged_taken);
                    }
                    self.note_external_mark_changes(&disk.marks);
                    self.marks = merged;
                    self.marks_on_disk = disk.marks;
                    self.prune_externally_changed_renders(&BTreeSet::new());
                    self.note_vanished_marks(&before_marks);
                    if self.marks != before_marks {
                        self.deck_needs_sync = true;
                        self.link_revision += 1;
                    }
                    self.after_marks_changed();
                } else if had_unsaved {
                    self.record_merge_conflicts(&base_marks, &before_marks, &disk.marks, &before_marks, &base_taken, &mem_taken, &merged_taken);
                }
                self.taken_ai_marks = merged_taken;
                self.taken_ai_marks_on_disk = disk_taken;
                extra = disk.extra;
                if !force_write && self.marks == self.marks_on_disk && self.taken_ai_marks == self.taken_ai_marks_on_disk {
                    return PreparedMarksWrite::NoChange;
                }
            }
            None => {
                let had_unsaved = self.marks_dirty || self.marks != self.marks_on_disk || self.taken_ai_marks != self.taken_ai_marks_on_disk;
                if !self.marks_on_disk.is_empty() {
                    let base_marks = self.marks_on_disk.clone();
                    let base_taken = self.taken_ai_marks_on_disk.clone();
                    let mem_taken = self.taken_ai_marks.clone();
                    let merged = merge_after_stop(&base_marks, &before_marks, &[]);
                    if had_unsaved {
                        self.record_merge_conflicts(&base_marks, &before_marks, &[], &merged, &base_taken, &mem_taken, &mem_taken);
                    }
                    self.note_external_mark_changes(&[]);
                    self.marks = merged;
                    self.marks_on_disk.clear();
                    self.prune_externally_changed_renders(&BTreeSet::new());
                    self.note_vanished_marks(&before_marks);
                    if self.marks != before_marks {
                        self.deck_needs_sync = true;
                        self.link_revision += 1;
                    }
                    self.after_marks_changed();
                }
                self.taken_ai_marks_on_disk.clear();
                if !force_write && self.marks.is_empty() && self.taken_ai_marks.is_empty() {
                    return PreparedMarksWrite::NoChange;
                }
            }
        }
        let mut file = self.marks_file();
        file.extra = extra;
        let text = match crate::files::atomic::to_json_text("marks.json", &file) {
            Ok(t) => t,
            Err(_) => return PreparedMarksWrite::WriteError,
        };
        PreparedMarksWrite::Ready(file_tx::WriteBytes {
            before,
            published: text.into_bytes(),
        })
    }

    pub(crate) fn finish_prepared_marks_write(&mut self) {
        self.marks_on_disk = self.marks.clone();
        self.taken_ai_marks_on_disk = self.taken_ai_marks.clone();
        self.marks_dirty = false;
        self.marks_write_failed = false;
        self.link_revision += 1;
        if let Some(f) = self.files.as_mut() {
            f.mark_seen("marks.json");
        }
        self.record_committed_pending_renders();
        self.render_waiting();
    }

    /// Writes marks.json now, returning the exact before/published bytes when a publish occurred.
    pub(crate) fn write_marks_capturing(&mut self) -> std::result::Result<Option<file_tx::WriteBytes>, ()> {
        if self.files.is_none() { return Err(()); }
        if self.marks_unreadable {
            self.reload_marks();
            if self.marks_unreadable { return Err(()); }
            if !self.marks_dirty && self.marks == self.marks_on_disk { return Ok(None); }
        }
        let Some(root) = self.root.clone() else { return Err(()) };
        let marks_path = self.files.as_ref().expect("checked").path("marks.json");
        enum WriteTx {
            Written(file_tx::WriteBytes),
            PublishedWithConflict(file_tx::WriteBytes),
            NoChange,
            Conflict,
            DecodeError,
            WriteError,
        }
        let mut conflict_detected = false;
        let tx = file_tx::with_project_write_lock(&root, || {
            for _ in 0..3 {
                let before = match file_tx::read_raw_optional(&marks_path) {
                    Ok(b) => b,
                    Err(_) => return Ok(WriteTx::DecodeError),
                };
                let before_marks = self.marks.clone();
                let had_unsaved = self.marks_dirty || self.marks != self.marks_on_disk || self.taken_ai_marks != self.taken_ai_marks_on_disk;
                let mut extra = Default::default();
                match before.as_deref() {
                    Some(bytes) => {
                        if file_tx::check_schema_version_bytes("marks.json", bytes).is_err() {
                            return Ok(WriteTx::WriteError);
                        }
                        let disk = match serde_json::from_slice::<MarksFile>(bytes) {
                            Ok(file) => file,
                            Err(_) => return Ok(WriteTx::DecodeError),
                        };
                        let base_marks = self.marks_on_disk.clone();
                        let base_taken = self.taken_ai_marks_on_disk.clone();
                        let mem_taken = self.taken_ai_marks.clone();
                        let disk_taken = disk.taken_ai_marks.unwrap_or_default();
                        let merged_taken = merge_taken_ai_marks(&base_taken, &mem_taken, &disk_taken);
                        if disk.marks != base_marks {
                            let merged = merge_after_stop(&base_marks, &before_marks, &disk.marks);
                            if had_unsaved && self.record_merge_conflicts(&base_marks, &before_marks, &disk.marks, &merged, &base_taken, &mem_taken, &merged_taken) {
                                conflict_detected = true;
                            }
                            self.note_external_mark_changes(&disk.marks);
                            self.marks = merged;
                            self.marks_on_disk = disk.marks;
                            self.prune_externally_changed_renders(&BTreeSet::new());
                            self.note_vanished_marks(&before_marks);
                            if self.marks != before_marks {
                                self.deck_needs_sync = true;
                                self.link_revision += 1;
                            }
                            self.after_marks_changed();
                        } else if had_unsaved && self.record_merge_conflicts(&base_marks, &before_marks, &disk.marks, &before_marks, &base_taken, &mem_taken, &merged_taken) {
                            conflict_detected = true;
                        }
                        self.taken_ai_marks = merged_taken;
                        self.taken_ai_marks_on_disk = disk_taken;
                        extra = disk.extra;
                    }
                    None => {
                        if !self.marks_on_disk.is_empty() {
                            let base_marks = self.marks_on_disk.clone();
                            let base_taken = self.taken_ai_marks_on_disk.clone();
                            let mem_taken = self.taken_ai_marks.clone();
                            let merged = merge_after_stop(&base_marks, &before_marks, &[]);
                            if had_unsaved && self.record_merge_conflicts(&base_marks, &before_marks, &[], &merged, &base_taken, &mem_taken, &mem_taken) {
                                conflict_detected = true;
                            }
                            self.note_external_mark_changes(&[]);
                            self.marks = merged;
                            self.marks_on_disk.clear();
                            self.prune_externally_changed_renders(&BTreeSet::new());
                            self.note_vanished_marks(&before_marks);
                            if self.marks != before_marks {
                                self.deck_needs_sync = true;
                                self.link_revision += 1;
                            }
                            self.after_marks_changed();
                        }
                        self.taken_ai_marks_on_disk.clear();
                    }
                }
                if conflict_detected && self.marks == self.marks_on_disk && self.taken_ai_marks == self.taken_ai_marks_on_disk {
                    self.marks_dirty = false;
                    if let Some(f) = self.files.as_mut() {
                        f.mark_seen("marks.json");
                    }
                    return Ok(WriteTx::Conflict);
                }
                if self.marks == self.marks_on_disk && self.taken_ai_marks == self.taken_ai_marks_on_disk && before.is_some() {
                    self.marks_dirty = false;
                    if let Some(f) = self.files.as_mut() {
                        f.mark_seen("marks.json");
                    }
                    return Ok(WriteTx::NoChange);
                }
                let mut file = self.marks_file();
                file.extra = extra;
                let text = match crate::files::atomic::to_json_text("marks.json", &file) {
                    Ok(t) => t,
                    Err(_) => return Ok(WriteTx::WriteError),
                };
                let published = text.into_bytes();
                match file_tx::publish_bytes_if_unchanged(&marks_path, before.as_deref(), &published) {
                    Ok(file_tx::PublishOutcome::Published) => {
                        self.marks_on_disk = self.marks.clone();
                        self.taken_ai_marks_on_disk = self.taken_ai_marks.clone();
                        self.marks_dirty = false;
                        self.link_revision += 1;
                        if let Some(f) = self.files.as_mut() {
                            f.mark_seen("marks.json");
                        }
                        let wb = file_tx::WriteBytes { before, published };
                        return Ok(if conflict_detected {
                            WriteTx::PublishedWithConflict(wb)
                        } else {
                            WriteTx::Written(wb)
                        });
                    }
                    Ok(file_tx::PublishOutcome::Conflict) => continue,
                    Err(_) => return Ok(WriteTx::WriteError),
                }
            }
            Ok(WriteTx::WriteError)
        });
        match tx {
            Ok(WriteTx::Written(wb)) => {
                self.marks_write_failed = false;
                self.record_committed_pending_renders();
                self.render_waiting();
                Ok(Some(wb))
            }
            Ok(WriteTx::NoChange) => {
                self.marks_write_failed = false;
                Ok(None)
            }
            Ok(WriteTx::Conflict) => {
                self.marks_write_failed = false;
                self.say_key("marks.json을 저장하지 못했어요");
                Ok(None)
            }
            Ok(WriteTx::PublishedWithConflict(wb)) => {
                self.marks_write_failed = false;
                self.record_committed_pending_renders();
                self.render_waiting();
                self.say_key("marks.json을 저장하지 못했어요");
                Ok(Some(wb))
            }
            Ok(WriteTx::DecodeError) => {
                // Reload outside `.app-write.lock` so recovery writes cannot re-enter the lock.
                self.reload_marks();
                Err(())
            }
            Ok(WriteTx::WriteError) | Err(_) => {
                self.marks_write_failed = true;
                self.say_key("marks.json을 저장하지 못했어요");
                Err(())
            }
        }
    }

    /// marks.json broke since the last look: a write now would go over it unseen, so saving stops.
    fn marks_broke_unseen(&mut self) -> bool {
        let Some(f) = self.files.as_ref() else { return false };
        if !f.exists("marks.json") || f.read::<MarksFile>("marks.json").is_some() {
            return false;
        }
        self.reload_marks();
        true
    }

    /// Before an engine run that reads marks.json: write it, or say why the run does not start.
    pub(crate) fn marks_written(&mut self) -> bool {
        self.marks_written_capturing().is_ok()
    }

    /// Flush marks.json before archiving/exporting without closing `session.json` or accepting conflicts.
    pub(crate) fn flush_for_export(&mut self) -> bool {
        if self.marks_unreadable && !self.write_marks() {
            return false;
        }
        if self.has_unsaved_marks() {
            if !self.write_marks() {
                return false;
            }
        } else {
            let _ = self.marks_broke_unseen();
        }
        !(self.marks_write_failed || self.marks_unreadable || self.has_conflict_draft())
    }

    pub(crate) fn marks_written_capturing(&mut self) -> std::result::Result<Option<file_tx::WriteBytes>, ()> {
        if !self.marks_unreadable && !self.has_unsaved_marks() {
            if let Some(files) = self.files.as_ref() {
                if let Ok(Some(d)) = files.read_checked::<MarksFile>("marks.json") {
                    if d.marks == self.marks && d.taken_ai_marks.unwrap_or_default() == self.taken_ai_marks {
                        return Ok(None);
                    }
                }
            }
        }
        match self.write_marks_capturing() {
            Ok(wb) => Ok(wb),
            Err(()) => {
                let key = if self.marks_unreadable { "marks.json을 읽지 못해 저장을 멈췄어요" } else { "marks.json을 저장하지 못했어요" };
                self.say_key(key);
                Err(())
            }
        }
    }

    pub(crate) fn has_deferred_renders(&self) -> bool {
        !self.render_after_stop.is_empty()
    }

    pub(crate) fn retry_deferred_renders(&mut self, deck: &mut dyn Deck) -> bool {
        if self.render_after_stop.is_empty() {
            return false;
        }
        let mut recovered = false;
        if self.marks_unreadable {
            let can_retry = self
                .files
                .as_ref()
                .is_some_and(|f| !f.exists("marks.json") || f.read::<MarksFile>("marks.json").is_some());
            if !can_retry {
                return false;
            }
            self.reload_marks();
            if self.marks_unreadable {
                return false;
            }
            recovered = true;
            let (lyrics_changed, stems_changed, candidates_changed) = self.files.as_mut().map_or((false, false, false), |f| {
                (f.changed("lyrics.json"), f.changed("stems.json"), f.changed("candidates.json"))
            });
            if lyrics_changed {
                self.reload_lyrics();
            }
            if stems_changed {
                self.reload_stems();
            }
            if candidates_changed {
                self.reload_candidates(deck);
            }
            if self.ai_marks_waiting || self.files.as_ref().is_some_and(|f| f.exists("ai_marks.json")) {
                self.reload_ai_marks();
            }
            self.sync_deck(deck);
        }
        if !self.render_after_stop.is_empty() {
            if self.has_unsaved_marks() {
                let (prev_status, prev_serial) = (self.status.clone(), self.status_serial);
                if !self.write_marks() {
                    self.status = prev_status;
                    self.status_serial = prev_serial;
                    return recovered;
                }
            }
            self.render_waiting();
        }
        recovered
    }

    pub(crate) fn reload_candidates(&mut self, deck: &mut dyn Deck) {
        self.link_revision += 1;
        let Some(f) = self.files.as_mut() else { return };
        f.changed("candidates.json");
        let file: Option<CandidatesFile> = f.read("candidates.json");
        // numbered over the whole list as written: a fix whose audio is missing still holds its number
        self.numbers = file.as_ref().map(CandidatesFile::numbers).unwrap_or_default();
        let f = self.files.as_ref().expect("checked above");
        // only fixes whose audio is already on disk (the engine writes the WAV before the JSON)
        self.candidates = file.map(|c| c.candidates).unwrap_or_default().into_iter().filter(|c| f.path(&c.file).exists()).collect();
        let owner = self.slot_owner.clone();
        self.fill_slots(owner.as_deref(), deck);
        self.sync_spectrum_preference();
        self.sync_take_fold();
    }

    // MARK: session.json

    /// session.json: what the app is doing now, for an AI (`get_selection`). `open` false once the app left.
    pub fn write_session(&mut self, deck: &dyn Deck, open: bool) {
        if self.files.is_none() {
            return;
        }
        let selection = self.selection.map(|(a, b)| SessionRange {
            start: round_to(a, 4),
            end: round_to(b, 4),
            fmin: self.selection_band.map(|(lo, _)| lo.round()),
            fmax: self.selection_band.map(|(_, hi)| hi.round()),
            extra: Default::default(),
        });
        let active = self.active_slot;
        let source = if active == 0 {
            "original".to_string()
        } else if active == MASTER_SLOT {
            "master".to_string()
        } else if let Some(v) = self.codec_version(active) {
            format!("codec:{}", v.preset)
        } else {
            self.candidate_in(active).map_or_else(|| "original".to_string(), |c| c.id.clone())
        };
        let stem_names = |indices: Vec<usize>| -> Option<Vec<String>> {
            let parts = self.stems.as_ref()?.present();
            let mut names: Vec<String> = indices
                .into_iter()
                .filter_map(|i| parts.get(i).map(|p| p.part.clone()))
                .collect();
            names.sort();
            (!names.is_empty()).then_some(names)
        };
        let solo_stems = stem_names(deck.soloed_stem_indices());
        let muted_stems = stem_names(deck.muted_stem_indices());
        let session = SessionFile {
            schema_version: crate::model::SCHEMA_VERSION,
            pid: std::process::id() as i32,
            playhead: round_to(deck.cursor(), 4),
            selection,
            active_source: source,
            active_label: self.active_label().korean(),
            residual: Some(self.hearing_removed && active != 0),
            looping: deck.looping(),
            open_mark: self.selected_mark_id.clone(),
            open: Some(open),
            caps: Some(SessionFile::CAPS.iter().map(|s| s.to_string()).collect()),
            solo_stems,
            muted_stems,
            open_mark_chain: self.selected_mark().map(marks::cards_for),
            updated: iso::now(),
            extra: Default::default(),
        };
        if let Some(f) = self.files.as_mut() {
            self.session_dirty = f.write("session.json", &session).is_err();
        }
    }

    /// Writes session.json when something it says changed since the last write.
    pub fn write_session_if_needed(&mut self, deck: &dyn Deck) {
        if self.session_dirty {
            self.write_session(deck, true);
        }
    }

    // MARK: the band

    /// The band 이 대역만 듣기 plays: a box being selected, else the open mark's band.
    pub fn solo_band(&self) -> Option<(f64, f64)> {
        self.selection_band.or_else(|| self.selected_mark().and_then(Mark::band))
    }

    pub(crate) fn apply_band(&mut self, deck: &mut dyn Deck) {
        if self.band_solo && self.solo_band().is_none() {
            self.band_solo = false;
        }
        deck.set_band(if self.band_solo { self.solo_band() } else { None });
    }

    pub fn sync_deck(&mut self, deck: &mut dyn Deck) {
        if !self.pending_vanished_marks.is_empty() || self.pending_vanished_open_id.is_some() {
            let vanished = std::mem::take(&mut self.pending_vanished_marks);
            let was_open_id = std::mem::take(&mut self.pending_vanished_open_id);
            self.cleanup_deleted_playback(&vanished, was_open_id.as_deref(), deck);
        }
        self.push_mark_to_deck(deck);
        self.apply_band(deck);
        self.deck_needs_sync = false;
    }

    pub fn sync_deck_if_needed(&mut self, deck: &mut dyn Deck) {
        if self.deck_needs_sync || !self.pending_vanished_marks.is_empty() || self.pending_vanished_open_id.is_some() {
            self.sync_deck(deck);
        }
    }

    /// The selection on the timeline (a drag), or none. A new range lets a picked note go unless it is its span.
    pub fn set_selection(&mut self, range: Option<(f64, f64)>, deck: &mut dyn Deck) {
        self.selection = range.filter(|(a, b)| a.is_finite() && b.is_finite()).map(|(a, b)| (a.min(b), a.max(b)));
        if self.selection.is_none() {
            self.selection_band = None;
        }
        deck.set_selection(self.selection);
        self.apply_band(deck);
        self.session_dirty = true;
    }

    /// A box dragged on the frequency view: the selection's band (Hz). M makes a mark with it.
    pub fn set_selection_band(&mut self, band: Option<(f64, f64)>, deck: &mut dyn Deck) {
        self.selection_band = band.filter(|(lo, hi)| lo.is_finite() && hi.is_finite() && hi > lo);
        self.apply_band(deck);
        self.session_dirty = true;
    }

    /// B: only the band of the selection or the open mark.
    pub fn toggle_band_solo(&mut self, deck: &mut dyn Deck) {
        if self.band_solo {
            self.band_solo = false;
            self.apply_band(deck);
            self.say_key("전체 대역 재생");
            return;
        }
        let Some((lo, hi)) = self.solo_band() else {
            self.say_key("대역이 있는 마커나 스펙트로그램에서 그린 네모에서 쓸 수 있어요");
            return;
        };
        self.band_solo = true;
        self.apply_band(deck);
        self.say(Text::with("%@만 재생 중 (B로 해제)", vec![Arg::Text(Text::plain(text::fmt::band(lo, hi)))]));
    }

    /// The selected mark's span goes to the deck (its loop), and short-loop padding state.
    pub(crate) fn push_mark_to_deck(&self, deck: &mut dyn Deck) {
        deck.set_easy(self.song_easy);
        deck.set_pad_short_loop(self.pad_short_loop);
        deck.set_mark(self.selected_mark().map(|m| (m.start, m.end)));
    }

    /// The range that repeats: the selection, else the open marker (a point ±0.2 s; a short range marker
    /// padded out to 3 s when `pad_short_loop` is enabled).
    pub fn loop_range(&self) -> Option<(f64, f64)> {
        if let Some((a, b)) = self.selection {
            if b - a > 0.02 {
                return Some((a, b));
            }
        }
        let m = self.selected_mark()?;
        if m.is_point() {
            return Some(((m.start - 0.2).max(0.0), m.start + 0.2));
        }
        if self.pad_short_loop && m.end - m.start < easy::EASY_LOOP {
            let pad = (easy::EASY_LOOP - (m.end - m.start)) / 2.0;
            let lo = (m.start - pad).max(0.0);
            let d = self.duration();
            return Some((lo, if d > 0.0 { d.min(m.end + pad) } else { m.end + pad }));
        }
        Some((m.start, m.end))
    }

    pub fn pad_short_loop(&self) -> bool {
        self.pad_short_loop
    }

    pub fn user_disabled_loop(&self) -> bool {
        self.user_disabled_loop
    }

    pub fn can_toggle_loop_padding(&self) -> bool {
        if self.selection.is_some_and(|(a, b)| b - a > 0.02) {
            return false;
        }
        self.selected_mark().is_some_and(|m| !m.is_point() && m.end - m.start < easy::EASY_LOOP)
    }

    pub fn set_pad_short_loop(&mut self, on: bool, deck: &mut dyn Deck) {
        if self.pad_short_loop == on {
            return;
        }
        self.pad_short_loop = on;
        deck.set_pad_short_loop(on);
        self.session_dirty = true;
    }

    /// The range the top bar spells out: the selection (also while dragging), else the open marker.
    pub fn shown_range(&self) -> Option<(Option<usize>, (f64, f64))> {
        if let Some((a, b)) = self.selection {
            if b - a > 0.005 {
                return Some((None, (a, b)));
            }
        }
        let m = self.selected_mark()?;
        Some((Some(self.number_of_mark(m)), (m.start, m.end)))
    }

    /// While looping, the range that really repeats, else `shown_range`.
    pub fn readout_range(&self, deck: &dyn Deck) -> Option<(Option<usize>, (f64, f64))> {
        if !deck.looping() {
            return self.shown_range();
        }
        let r = self.loop_range()?;
        let from_selection = self.selection.is_some_and(|(a, b)| b - a > 0.02);
        Some((if from_selection { None } else { self.selected_mark().map(|m| self.number_of_mark(m)) }, r))
    }

    /// Turns the loop on or off (a loop with no range turns itself off), recording user-off intent for the song session.
    pub fn set_looping(&mut self, on: bool, deck: &mut dyn Deck) {
        if on {
            self.user_disabled_loop = false;
            deck.set_looping(self.loop_range().is_some());
        } else {
            self.user_disabled_loop = true;
            deck.set_looping(false);
        }
        self.session_dirty = true;
    }

    pub fn seek(&mut self, t: f64, deck: &mut dyn Deck) {
        deck.seek(t);
        self.session_dirty = true;
    }

    /// A plain click on the timeline: the selection goes, the open marker stays open but loses the keys.
    pub fn click_to(&mut self, t: f64, deck: &mut dyn Deck) {
        self.selection = None;
        self.selection_band = None;
        self.mark_focused = false;
        deck.set_selection(None);
        deck.seek(t);
        self.apply_band(deck);
        self.session_dirty = true;
    }

    /// Play or pause (a fix still loading into the spare slot does not take over once it is in).
    pub fn toggle_play(&mut self, deck: &mut dyn Deck) {
        self.spare_listen = None;
        deck.toggle_play();
        self.session_dirty = true;
    }

    pub fn stop(&mut self, deck: &mut dyn Deck) {
        self.spare_listen = None;
        deck.stop();
    }

    pub(crate) fn play_if_stopped(&mut self, deck: &mut dyn Deck) {
        if !deck.is_playing() {
            self.toggle_play(deck);
        }
    }
}

/// The files the song screen reads, in the order a look takes them in (ai_marks.json last: the marks, stems
/// and fixes of the same look are in first).
pub const WATCHED: [&str; 14] = [
    "project.json",
    "lyrics.json",
    "candidates.json",
    "marks.json",
    "app.json",
    "checkup.json",
    "suggestions.json",
    "donors.json",
    "stems.json",
    "melody.json",
    "tempo.json",
    "master.json",
    "codec.json",
    "ai_marks.json",
];

/// `x` to `places` decimals, halves away from zero (Swift `rounded(toPlaces:)`).
pub fn round_to(x: f64, places: i32) -> f64 {
    let p = 10f64.powi(places);
    (x * p).round() / p
}

/// The marks after marks.json reads again, worked out three ways from `base`, the marks it held when it last
/// read or was written (`AppModel.mergeAfterStop`). A mark the file changed since (or added) is taken as the
/// file has it; one the file left as it was is the app's (its edit, or gone when the app deleted it); marks the
/// app added keep their place in time unless the file has one with that id or on that spot.
pub(crate) fn merge_taken_ai_marks(
    base: &BTreeMap<String, String>,
    mine: &BTreeMap<String, String>,
    disk: &BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    let mut out = mine.clone();
    for (k, disk_v) in disk {
        let should_take = !mine.contains_key(k)
            || base.get(k) == mine.get(k)
            || base.get(k).is_some_and(|bv| bv != disk_v);
        if should_take {
            out.insert(k.clone(), disk_v.clone());
        }
    }
    out
}

pub fn merge_after_stop(base: &[Mark], mine: &[Mark], file: &[Mark]) -> Vec<Mark> {
    if file == base {
        return mine.to_vec();
    }
    let base_counts = marks::id_counts(base);
    let mine_counts = marks::id_counts(mine);
    let file_counts = marks::id_counts(file);
    let mut before: BTreeMap<&str, &Mark> = BTreeMap::new();
    for m in base {
        before.entry(m.id.as_str()).or_insert(m);
    }
    let mut now: BTreeMap<&str, &Mark> = BTreeMap::new();
    for m in mine {
        now.entry(m.id.as_str()).or_insert(m);
    }
    let mut out: Vec<Mark> = Vec::new();
    for f in file {
        if file_counts.get(f.id.as_str()).copied().unwrap_or(0) > 1
            || base_counts.get(f.id.as_str()).copied().unwrap_or(0) > 1
            || mine_counts.get(f.id.as_str()).copied().unwrap_or(0) > 1
        {
            out.push(f.clone());
            continue;
        }
        match before.get(f.id.as_str()) {
            Some(b) if *b == f => {
                if let Some(m) = now.get(f.id.as_str()) {
                    out.push((*m).clone());
                }
            }
            _ => out.push(f.clone()),
        }
    }
    let external_additions: Vec<&Mark> = file
        .iter()
        .filter(|f| !before.contains_key(f.id.as_str()))
        .collect();
    for m in mine {
        if before.contains_key(m.id.as_str())
            || file_counts.contains_key(m.id.as_str())
            || out.iter().any(|o| o.id == m.id)
            || external_additions.iter().any(|ext| marks::is_same_spot(ext, m))
        {
            continue;
        }
        let at = out.iter().position(|o| o.start > m.start).unwrap_or(out.len());
        out.insert(at, m.clone());
    }
    if !out.windows(2).all(|w| w[0].start <= w[1].start) {
        out.sort_by(|a, b| a.start.total_cmp(&b.start));
    }
    out
}

/// The codec slot of a preset, in `CODEC_PRESETS` order.
pub const CODEC_PRESETS: [&str; 3] = ["apple", "youtube", "spotify"];

pub(crate) fn codec_slot_of(preset: &str) -> Option<usize> {
    CODEC_PRESETS.iter().position(|p| *p == preset).map(|i| *CODEC_SLOTS.start() + i)
}

pub(crate) const SPARE: usize = SPARE_SLOT;
