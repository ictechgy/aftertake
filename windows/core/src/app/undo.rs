//! ⌘Z / Ctrl+Z within one run: the steps the Mac app registers with its window's `UndoManager`, as data.
//!
//! As with `UndoManager`, a step names what brings the state back, and doing it registers its own opposite: on
//! the redo stack while undoing, on the undo stack while redoing; a new step made by hand clears the redo stack.
//! The marker steps belong to the project they were made in: opening another project clears them, reopening
//! the same one keeps them (`AppModel.shownRoot`).
//!
//! One step goes beyond the Mac app: 보관 and 꺼내기 (the Mac app puts fixes away and takes them out without
//! an undo step; the Windows port was asked for one).

use std::collections::{BTreeMap, BTreeSet};

use crate::model::text::Text;
use crate::model::{ChainCard, Mark, MarkAmount, MarkKind};

/// The marker just deleted, for the panel's 되돌리기 (the same as Ctrl+Z) while it shows.
#[derive(Debug, Clone, PartialEq)]
pub struct DeletedMark {
    pub mark: Mark,
    /// its number when it was deleted (1-based)
    pub number: usize,
    pub title: Text,
    pub was_open: bool,
    /// Exact ID of the deleted marker that was open (single or batch), if any.
    pub open_id: Option<String>,
    /// which delete this is (the panel dismisses only its own)
    pub token: u64,
    /// Ctrl+Z still brings it back first. False once something else was done after it (AI marks came in, a
    /// field changed): Ctrl+Z takes that back first.
    pub command_z: bool,
    /// All `(1-based number, Mark)` pairs when 2+ markers were deleted together; empty for a single delete.
    pub batch: Vec<(usize, Mark)>,
    /// Markers that had a queued, scheduled, or active render when deleted so Undo re-schedules them.
    pub pending_renders: BTreeSet<String>,
}

impl DeletedMark {
    pub fn count(&self) -> usize {
        if self.batch.is_empty() { 1 } else { self.batch.len() }
    }
}

/// What a step does when it is undone (or redone): the state it brings back.
#[derive(Debug, Clone, PartialEq)]
#[allow(clippy::large_enum_variant)]
pub enum Step {
    /// a marker's start and end
    Timing {
        id: String,
        start: f64,
        end: f64,
        expected_start: f64,
        expected_end: f64,
        expected_epoch: u64,
    },
    Kind {
        id: String,
        kind: MarkKind,
        expected_kind: MarkKind,
        expected_epoch: u64,
    },
    /// a choice (`status`, `chosen_candidate_id`), with the toast the change back says
    Choice {
        id: String,
        status: String,
        chosen: Option<String>,
        toast: Option<Text>,
        expected_status: String,
        expected_chosen: Option<String>,
        expected_epoch: u64,
    },
    Band {
        id: String,
        fmin: Option<f64>,
        fmax: Option<f64>,
        toast: Option<Text>,
        expected_fmin: Option<f64>,
        expected_fmax: Option<f64>,
        expected_epoch: u64,
    },
    Chain {
        id: String,
        chain: Option<Vec<ChainCard>>,
        expected_chain: Option<Vec<ChainCard>>,
        expected_epoch: u64,
    },
    /// one 곡 점검 place dismissed or shown again
    FindingDismissed { id: String, dismissed: bool },
    /// delta of dismissed 곡 점검 places (제외한 항목 다시 보기 / undo / redo)
    FindingsDelta { ids: BTreeSet<String>, dismissed: bool },
    /// a deleted marker comes back
    Restore(Box<DeletedMark>),
    /// a batch of deleted markers comes back together
    RestoreBatch {
        items: Vec<(usize, Mark)>,
        was_open_id: Option<String>,
        token: u64,
        pending_renders: BTreeSet<String>,
    },
    /// a marker put back goes again if it still matches the restored snapshot and external epoch
    Delete { snapshot: Mark, expected_epoch: u64 },
    /// markers put back by a batch undo go again together when unchanged from the restored snapshots
    DeleteBatch { snapshots: Vec<(Mark, u64)> },
    /// AI marks that came in go if they still match their imported snapshot and epoch (their receipts stay)
    RemoveAIMarks { snapshots: Vec<(Mark, u64)> },
    /// AI marks taken back come in again
    PutBackAIMarks { marks: Vec<Mark> },
    /// fixes put away (`archive` true) or taken out, with the archive token issued when this step was recorded
    Archive {
        ids: Vec<String>,
        archive: bool,
        expected_tokens: BTreeMap<String, Option<String>>,
    },
    /// Easy preset/strength snapshot restored in one undo/redo step
    EasyMark {
        id: String,
        kind: MarkKind,
        amount: MarkAmount,
        chain: Option<Vec<ChainCard>>,
        note: String,
        baseline: Option<super::StrengthBaseline>,
        render: bool,
        expected_kind: MarkKind,
        expected_amount: MarkAmount,
        expected_chain: Option<Vec<ChainCard>>,
        expected_note: String,
        expected_epoch: u64,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Entry {
    /// The catalogue key of the step's name ("마커 이동", "수정본 선택", …).
    pub name: &'static str,
    pub step: Step,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum Mode {
    #[default]
    Normal,
    Undoing,
    Redoing,
}

#[derive(Debug, Default, Clone)]
pub struct UndoStack {
    undo: Vec<Entry>,
    redo: Vec<Entry>,
    pub(crate) mode: Mode,
}

impl UndoStack {
    /// The Mac app keeps the window's default; this many steps is far more than a session makes.
    pub const LIMIT: usize = 200;

    pub fn register(&mut self, name: &'static str, step: Step) {
        let e = Entry { name, step };
        match self.mode {
            Mode::Normal => {
                self.undo.push(e);
                self.redo.clear();
            }
            Mode::Undoing => self.redo.push(e),
            Mode::Redoing => self.undo.push(e),
        }
        if self.undo.len() > Self::LIMIT {
            self.undo.remove(0);
        }
    }

    pub fn can_undo(&self) -> bool {
        !self.undo.is_empty()
    }

    pub fn can_redo(&self) -> bool {
        !self.redo.is_empty()
    }

    /// The name of the step Ctrl+Z takes back.
    pub fn undo_name(&self) -> Option<&'static str> {
        self.undo.last().map(|e| e.name)
    }

    pub fn redo_name(&self) -> Option<&'static str> {
        self.redo.last().map(|e| e.name)
    }

    pub(crate) fn is_replaying(&self) -> bool {
        self.mode != Mode::Normal
    }

    pub(crate) fn pop_undo(&mut self) -> Option<Entry> {
        self.undo.pop()
    }

    pub(crate) fn pop_redo(&mut self) -> Option<Entry> {
        self.redo.pop()
    }

    pub(crate) fn restore_popped_undo(&mut self, entry: Entry) {
        self.undo.push(entry);
    }

    pub(crate) fn restore_popped_redo(&mut self, entry: Entry) {
        self.redo.push(entry);
    }

    fn entry_matches_restore_token(e: &Entry, token: u64) -> bool {
        match &e.step {
            Step::Restore(d) => d.token == token,
            Step::RestoreBatch { token: t, .. } => *t == token,
            _ => false,
        }
    }

    pub(crate) fn top_is_restore_token(&self, token: u64) -> bool {
        self.undo.last().is_some_and(|e| Self::entry_matches_restore_token(e, token))
    }

    pub(crate) fn retire_restore_token(&mut self, token: u64) {
        self.undo.retain(|e| !Self::entry_matches_restore_token(e, token));
        self.redo.retain(|e| !Self::entry_matches_restore_token(e, token));
    }

    pub fn clear(&mut self) {
        self.undo.clear();
        self.redo.clear();
        self.mode = Mode::Normal;
    }
}
