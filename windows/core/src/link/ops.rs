//! What the phone asks the app to do (`AppModel+Link.swift` `applyMobileOps`), op by op as on the Mac.
//!
//! - **Once only.** Each applied op is recorded in the project's `.mobile_receipts.json` under
//!   `<client_id>:<op_id>`; sent again it is answered `duplicate` with the marker it made.
//! - **One writer per file.** A project open in the app is changed through its song screen ([`SongApp`]),
//!   which writes `marks.json` and `app.json` as it does for the person at the keyboard (and keeps its undo).
//!   Any other project is changed in its files here; the app is not looking at them.
//! - **Nothing unreadable is written over.** A `marks.json` (or `.mobile_receipts.json`) that is there and
//!   does not read refuses the whole batch (`marks_unreadable`, `receipts_unreadable`) and stays as it is:
//!   never replaced by an empty list. An `app.json` that does not read refuses a batch that would rewrite it.
//! - **What is not sane is refused.** A start or end that is not a number, a band outside 20 Hz..Nyquist, a
//!   marker id that is not `[a-z0-9][a-z0-9_-]{0,31}` (a new one is made), a fix of another marker.

use std::collections::{BTreeSet, HashMap};
use std::path::Path;

use super::project::{state_of_folder, state_of_open};
use crate::app::marks::{is_same_spot, new_mark_id};
use crate::app::{round_to, Deck, SongApp};
use crate::error::{CoreError, Result};
use crate::files::ProjectFiles;
use crate::model::link::{anchor_for, is_valid_mark_id, LinkOp, LinkOpBatchRequest, LinkOpBatchResponse, LinkOpReceipt, LinkOpType, MobileReceiptsFile};
use crate::model::text::{Arg, Text};
use crate::model::{iso, AppSettingsFile, Candidate, CandidatesFile, Extra, LyricsFile, Mark, MarkAmount, MarkKind, MarksFile, ProjectMeta};

/// The receipts file in the project folder.
pub const RECEIPTS: &str = ".mobile_receipts.json";
/// The most receipts kept, evicted in insertion order across batches.
const MAX_RECEIPTS: usize = 2000;
const MAX_NOTE_CHARS: usize = 2000;

fn receipt(op: &LinkOp, status: &str, mark_id: Option<&str>, reason: Option<&str>) -> LinkOpReceipt {
    LinkOpReceipt { op_id: op.op_id.clone(), status: status.into(), mark_id: mark_id.map(str::to_string), reason: reason.map(str::to_string), extra: Extra::new() }
}

fn applied(op: &LinkOp, mark_id: Option<&str>) -> LinkOpReceipt {
    receipt(op, "applied", mark_id, None)
}

fn rejected(op: &LinkOp, mark_id: Option<&str>, reason: &str) -> LinkOpReceipt {
    receipt(op, "rejected", mark_id, Some(reason))
}

fn refuse_all(request: &LinkOpBatchRequest, reason: &str, revision: String) -> LinkOpBatchResponse {
    let receipts = request.ops.iter().map(|op| rejected(op, op.mark_id.as_deref(), reason)).collect();
    LinkOpBatchResponse { receipts, revision, extra: Extra::new() }
}

/// A band the phone gave: none (both left out), or 20 Hz <= fmin < fmax <= Nyquist, rounded to whole Hz.
/// `Err` when it is not one of these.
fn validated_band(fmin: Option<f64>, fmax: Option<f64>, nyquist: f64) -> std::result::Result<Option<(f64, f64)>, ()> {
    match (fmin, fmax) {
        (None, None) => Ok(None),
        (Some(a), Some(b)) if a.is_finite() && b.is_finite() && a >= 20.0 && b > a && b <= nyquist => Ok(Some((a.round(), b.round()))),
        _ => Err(()),
    }
}

fn note_of(op: &LinkOp) -> String {
    op.note.as_deref().unwrap_or("").chars().take(MAX_NOTE_CHARS).collect()
}

/// The receipts, or None when the file is there and does not read.
fn read_receipts(f: &ProjectFiles) -> Option<MobileReceiptsFile> {
    if f.exists(RECEIPTS) {
        f.read(RECEIPTS)
    } else {
        Some(MobileReceiptsFile::default())
    }
}

struct Receipts<'a> {
    file: MobileReceiptsFile,
    client: &'a str,
}

impl<'a> Receipts<'a> {
    fn new(mut file: MobileReceiptsFile, client: &'a str) -> Self {
        // Unordered legacy keys predate the tracked queue. Repair gaps, duplicates and
        // stale keys left by a client that only updates the lookup map.
        let mut missing: BTreeSet<_> = file.applied_ops.keys().cloned().collect();
        file.applied_order.retain(|key| missing.remove(key));
        for key in missing.into_iter().rev() { file.applied_order.push_front(key); }
        Self { file, client }
    }

    /// The marker an op already applied made ("" for none): looked up under the client's name, then as the
    /// bare op id an older app wrote.
    fn lookup(&self, op_id: &str) -> Option<&String> {
        self.file.applied_ops.get(&format!("{}:{op_id}", self.client)).or_else(|| self.file.applied_ops.get(op_id))
    }

    fn record(&mut self, op_id: &str, mark_id: Option<&str>) {
        let key = format!("{}:{op_id}", self.client);
        if self.file.applied_ops.insert(key.clone(), mark_id.unwrap_or("").to_string()).is_none() {
            self.file.applied_order.push_back(key);
        }
        while self.file.applied_ops.len() > MAX_RECEIPTS {
            let oldest = self.file.applied_order.pop_front().expect("one key per receipt");
            self.file.applied_ops.remove(&oldest);
        }
    }

    fn duplicate(&self, op: &LinkOp) -> Option<LinkOpReceipt> {
        self.lookup(&op.op_id).map(|prior| receipt(op, "duplicate", (!prior.is_empty()).then_some(prior.as_str()), None))
    }
}

fn write_failed(f: &ProjectFiles, name: &str, e: CoreError) -> CoreError {
    match e {
        e @ CoreError::Io { .. } => e,
        other => CoreError::io(f.path(name), std::io::Error::other(other.to_string())),
    }
}

fn remap_op(op: &LinkOp, id_map: &HashMap<String, String>) -> LinkOp {
    let mut copy = op.clone();
    if copy.op_type != LinkOpType::AddMark {
        if let Some(mid) = copy.mark_id.as_deref().and_then(|id| id_map.get(id)) {
            copy.mark_id = Some(mid.clone());
        }
    }
    copy
}

fn record_id_remap(raw_op: &LinkOp, canonical: Option<&str>, id_map: &mut HashMap<String, String>) {
    if raw_op.op_type == LinkOpType::AddMark {
        if let (Some(prov), Some(canon)) = (raw_op.mark_id.as_deref(), canonical) {
            if prov != canon {
                id_map.insert(prov.to_string(), canon.to_string());
            }
        }
    }
}

/// A batch for a project that is not open in the app: its files are read, changed and written here. None
/// when the folder holds no project.
pub fn apply_closed(dir: &Path, request: &LinkOpBatchRequest) -> Result<Option<LinkOpBatchResponse>> {
    crate::app::file_tx::with_project_write_lock(dir, || apply_closed_inner(dir, request))
}

fn apply_closed_inner(dir: &Path, request: &LinkOpBatchRequest) -> Result<Option<LinkOpBatchResponse>> {
    let mut f = ProjectFiles::new(dir);
    let revision = || state_of_folder(dir).map(|s| s.revision).unwrap_or_default();
    let Some(receipts_file) = read_receipts(&f) else {
        return Ok(Some(refuse_all(request, "receipts_unreadable", revision())));
    };
    let Some(meta) = f.read::<ProjectMeta>("project.json") else { return Ok(None) };
    let mut marks_file = if f.exists("marks.json") {
        match f.read::<MarksFile>("marks.json") {
            Some(m) => m,
            // there and unreadable: refused, and the file stays as it is (never replaced by an empty list)
            None => return Ok(Some(refuse_all(request, "marks_unreadable", revision()))),
        }
    } else {
        MarksFile::new(Vec::new())
    };
    let lyrics: Option<LyricsFile> = f.read("lyrics.json");
    let mut settings: Option<AppSettingsFile> = f.read("app.json");
    let lyrics_offset = settings.as_ref().map_or(0.0, |s| s.lyrics_offset);
    let candidates: Vec<Candidate> = f.read::<CandidatesFile>("candidates.json").map(|c| c.candidates).unwrap_or_default().into_iter().filter(|c| f.path(&c.file).exists()).collect();
    let max_dur = if meta.duration > 0.0 { meta.duration } else { f64::MAX };
    let nyquist = meta.sample_rate as f64 / 2.0;
    // unreadable settings are never replaced by defaults: a batch that would rewrite them is refused
    if settings.is_none() && f.exists("app.json") && request.ops.iter().any(|op| op.op_type == LinkOpType::ArchiveCandidate) {
        return Ok(Some(refuse_all(request, "settings_unreadable", revision())));
    }

    let mut receipts = Receipts::new(receipts_file, &request.client_id);
    let mut out = Vec::new();
    let mut id_map: HashMap<String, String> = HashMap::new();
    let (mut any_applied, mut marks_changed, mut settings_changed) = (false, false, false);
    let project = ClosedProject { files: &f, lyrics: lyrics.as_ref(), lyrics_offset, candidates: &candidates, max_dur, nyquist };
    for raw_op in &request.ops {
        if let Some(dup) = receipts.duplicate(raw_op) {
            record_id_remap(raw_op, dup.mark_id.as_deref(), &mut id_map);
            out.push(dup);
            continue;
        }
        let op = remap_op(raw_op, &id_map);
        let r = apply_closed_op(&op, &project, &mut marks_file.marks);
        if r.status == "applied" {
            record_id_remap(raw_op, r.mark_id.as_deref(), &mut id_map);
            receipts.record(&op.op_id, r.mark_id.as_deref());
            any_applied = true;
            match (op.op_type, &op.candidate_id) {
                (LinkOpType::ArchiveCandidate, Some(cid)) => {
                    // 보관 of a project that is not open goes into its app.json (the app's own file)
                    let s = settings.get_or_insert_with(AppSettingsFile::default);
                    let put = s.archived_candidates.get_or_insert_with(Vec::new);
                    if !put.contains(cid) {
                        put.push(cid.clone());
                    }
                    settings_changed = true;
                }
                _ => marks_changed = true,
            }
        }
        out.push(r);
    }
    if marks_changed {
        f.write("marks.json", &marks_file).map_err(|e| write_failed(&f, "marks.json", e))?;
    }
    if settings_changed {
        if let Some(s) = &settings {
            f.write("app.json", s).map_err(|e| write_failed(&f, "app.json", e))?;
        }
    }
    if any_applied {
        f.write(RECEIPTS, &receipts.file).map_err(|e| write_failed(&f, RECEIPTS, e))?;
    }
    Ok(Some(LinkOpBatchResponse { receipts: out, revision: revision(), extra: Extra::new() }))
}

fn new_mark(op: &LinkOp, existing: &[Mark], lo: f64, hi: f64, kind: MarkKind) -> Mark {
    let id = match op.mark_id.as_deref() {
        Some(id) if is_valid_mark_id(id) && !existing.iter().any(|m| m.id == id) => id.to_string(),
        _ => new_mark_id(),
    };
    let now = iso::now();
    Mark {
        id,
        start: round_to(lo, 4),
        end: round_to(hi, 4),
        kind,
        note: note_of(op),
        amount: op.amount.unwrap_or(MarkAmount::Normal),
        keep: vec!["melody".into(), "timing".into()],
        anchor: None,
        status: "open".into(),
        chosen_candidate_id: None,
        created: now.clone(),
        updated: now,
        requested: None,
        fmin: None,
        fmax: None,
        chain: None,
        stem: None,
        pitch: None,
        pitch_part: None,
        harmonics: None,
        source: Some("ios".into()),
        extra: Extra::new(),
    }
}

/// The span an add_mark gives, inside the song and in order; `Err(reason)` when it is not numbers.
fn span_of(op: &LinkOp, max_dur: f64) -> std::result::Result<(f64, f64), &'static str> {
    let start = op.start.filter(|s| s.is_finite()).ok_or("invalid_start")?;
    let end = op.end.unwrap_or(start);
    if !end.is_finite() {
        return Err("invalid_end");
    }
    let lo = start.min(end).min(max_dur).max(0.0);
    let hi = start.max(end).min(max_dur).max(0.0);
    Ok(if hi < lo { (hi, lo) } else { (lo, hi) })
}

/// The changes an update_mark makes to a marker's span and fields (the caller keeps it in order).
fn update_fields(m: &mut Mark, op: &LinkOp, max_dur: f64) {
    if let Some(s) = op.start.filter(|s| s.is_finite()) {
        m.start = round_to(s.min(max_dur).max(0.0), 4);
        if op.end.is_none() && m.end < m.start {
            m.end = m.start;
        }
    }
    if let Some(e) = op.end.filter(|e| e.is_finite()) {
        m.end = round_to(e.min(max_dur).max(0.0), 4);
    }
    if let Some(k) = op.kind {
        m.kind = k;
    }
    if let Some(note) = &op.note {
        m.note = note.chars().take(MAX_NOTE_CHARS).collect();
    }
    if let Some(a) = op.amount {
        m.amount = a;
    }
    if op.clear_band == Some(true) {
        m.fmin = None;
        m.fmax = None;
    } else if let (Some(a), Some(b)) = (op.fmin, op.fmax) {
        m.fmin = Some(a.round());
        m.fmax = Some(b.round());
    }
}

/// choose_candidate with the `cache_key` the phone heard: false when the fix's file is another version now (made
/// again since). No key (an older phone) passes (Mac `linkCandidateVersionMatches`).
fn candidate_version_matches(op: &LinkOp, c: &Candidate, f: &ProjectFiles) -> bool {
    match op.expected_cache_key.as_deref().filter(|k| !k.is_empty()) {
        None => true,
        Some(expected) => super::project::file_stats(f, &c.file).is_some_and(|(_, key, _)| key == expected),
    }
}

/// What a batch for a project that is not open reads and never changes while its ops are applied.
struct ClosedProject<'a> {
    files: &'a ProjectFiles,
    lyrics: Option<&'a LyricsFile>,
    lyrics_offset: f64,
    candidates: &'a [Candidate],
    max_dur: f64,
    nyquist: f64,
}

fn apply_closed_op(op: &LinkOp, project: &ClosedProject<'_>, marks: &mut Vec<Mark>) -> LinkOpReceipt {
    let ClosedProject { files: f, lyrics, lyrics_offset, candidates, max_dur, nyquist } = *project;
    let found = |marks: &[Mark]| op.mark_id.as_deref().and_then(|id| marks.iter().position(|m| m.id == id));
    let not_found = || rejected(op, op.mark_id.as_deref(), "mark_not_found");
    let of_mark = |cid: &str, id: &str| candidates.iter().any(|c| c.id == cid && c.mark_id.as_deref() == Some(id));
    match op.op_type {
        LinkOpType::AddMark => {
            let (lo, hi) = match span_of(op, max_dur) {
                Ok(span) => span,
                Err(why) => return rejected(op, None, why),
            };
            let Ok(band) = validated_band(op.fmin, op.fmax, nyquist) else { return rejected(op, None, "invalid_band") };
            let mut m = new_mark(op, marks, lo, hi, op.kind.unwrap_or(MarkKind::Noise));
            m.anchor = anchor_for(lo, lyrics, lyrics_offset);
            m.fmin = band.map(|b| b.0);
            m.fmax = band.map(|b| b.1);
            if let Some(same) = marks.iter().find(|x| is_same_spot(x, &m)) {
                return applied(op, Some(&same.id));
            }
            let id = m.id.clone();
            marks.push(m);
            marks.sort_by(|a, b| a.start.total_cmp(&b.start));
            applied(op, Some(&id))
        }
        LinkOpType::UpdateMark => {
            let Some(i) = found(marks) else { return not_found() };
            let id = marks[i].id.clone();
            if op.clear_band != Some(true) && validated_band(op.fmin, op.fmax, nyquist).is_err() {
                return rejected(op, Some(&id), "invalid_band");
            }
            let mut m = marks[i].clone();
            update_fields(&mut m, op, max_dur);
            if m.end < m.start {
                std::mem::swap(&mut m.start, &mut m.end);
            }
            m.anchor = anchor_for(m.start, lyrics, lyrics_offset);
            m.updated = iso::now();
            marks[i] = m;
            marks.sort_by(|a, b| a.start.total_cmp(&b.start));
            applied(op, Some(&id))
        }
        LinkOpType::DeleteMark => {
            let Some(i) = found(marks) else { return not_found() };
            let m = marks.remove(i);
            applied(op, Some(&m.id))
        }
        LinkOpType::ChooseCandidate => {
            let Some(i) = found(marks) else { return not_found() };
            let id = marks[i].id.clone();
            let chosen = if op.keep_original == Some(true) {
                "original".to_string()
            } else {
                match op.candidate_id.as_deref().filter(|cid| of_mark(cid, &id)) {
                    Some(cid) => {
                        let c = candidates.iter().find(|c| c.id == cid && c.mark_id.as_deref() == Some(id.as_str()));
                        if c.is_some_and(|c| !candidate_version_matches(op, c, f)) {
                            return rejected(op, Some(&id), "candidate_version_changed");
                        }
                        cid.to_string()
                    }
                    None => return rejected(op, Some(&id), "candidate_not_found"),
                }
            };
            let m = &mut marks[i];
            m.status = "resolved".into();
            m.chosen_candidate_id = Some(chosen);
            m.updated = iso::now();
            applied(op, Some(&id))
        }
        LinkOpType::ReopenMark => {
            let Some(i) = found(marks) else { return not_found() };
            let m = &mut marks[i];
            m.status = "open".into();
            m.chosen_candidate_id = None;
            m.updated = iso::now();
            applied(op, Some(&m.id.clone()))
        }
        LinkOpType::RequestAI => {
            let Some(i) = found(marks) else { return not_found() };
            let m = &mut marks[i];
            m.requested = (op.requested != Some(false)).then(iso::now);
            m.updated = iso::now();
            applied(op, Some(&m.id.clone()))
        }
        LinkOpType::ArchiveCandidate => {
            let Some(i) = found(marks) else { return not_found() };
            let m = &marks[i];
            let Some(cid) = op.candidate_id.as_deref().filter(|cid| of_mark(cid, &m.id)) else {
                return rejected(op, Some(&m.id), "candidate_not_found");
            };
            if m.chosen_candidate_id.as_deref() == Some(cid) {
                return rejected(op, Some(&m.id), "candidate_chosen");
            }
            applied(op, Some(&m.id)) // the caller keeps it in app.json
        }
        LinkOpType::TriggerRender | LinkOpType::TriggerMaster => rejected(op, op.mark_id.as_deref(), "project_not_open"),
    }
}

/// What a batch for the open project did.
#[derive(Debug)]
pub struct OpenOutcome {
    pub response: LinkOpBatchResponse,
    /// a trigger_master was applied: the app makes the 완성본 (`buildMaster`)
    pub master_requested: bool,
    /// how many ops were applied
    pub applied: usize,
}

/// A batch for the project open in the app, through its song screen. `master_busy`: a 완성본 is being made
/// (a trigger_master is then `busy`). Marker changes are written by the screen as it makes them; if the last
/// write fails, the screen's markers go back to what they were before the batch and the batch fails (500).
pub fn apply_open(app: &mut SongApp, deck: &mut dyn Deck, dir: &Path, request: &LinkOpBatchRequest, master_busy: bool) -> Result<OpenOutcome> {
    let mut f = ProjectFiles::new(dir);
    let revision = |app: &SongApp| state_of_open(dir, app, None).map(|s| s.revision).unwrap_or_default();
    let Some(receipts_file) = read_receipts(&f) else {
        return Ok(OpenOutcome { response: refuse_all(request, "receipts_unreadable", revision(app)), master_requested: false, applied: 0 });
    };
    let max_dur = if app.duration() > 0.0 { app.duration() } else { f64::MAX };
    let nyquist = app.meta().map_or(48000.0, |m| m.sample_rate as f64) / 2.0;
    let rollback = (
        app.marks.clone(),
        app.marks_on_disk.clone(),
        app.marks_dirty,
        app.taken_ai_marks.clone(),
        app.taken_ai_marks_on_disk.clone(),
        app.selected_mark_id.clone(),
        app.stale_chosen_marks.clone(),
        app.mark_external_epoch.clone(),
        app.pending_vanished_marks.clone(),
        app.pending_vanished_open_id.clone(),
        app.deck_needs_sync,
        app.render_generation.clone(),
        app.deleted_mark.clone(),
        app.undo.clone(),
    );
    let batch_start_epochs: HashMap<String, u64> = app
        .marks
        .iter()
        .map(|m| (m.id.clone(), app.mark_external_epoch(&m.id)))
        .collect();

    let mut receipts = Receipts::new(receipts_file, &request.client_id);
    let mut out = Vec::new();
    let mut id_map: HashMap<String, String> = HashMap::new();
    let (mut applied_count, mut needs_flush, mut master_requested) = (0usize, false, false);
    for raw_op in &request.ops {
        if let Some(dup) = receipts.duplicate(raw_op) {
            record_id_remap(raw_op, dup.mark_id.as_deref(), &mut id_map);
            out.push(dup);
            continue;
        }
        let op = remap_op(raw_op, &id_map);
        if app.marks_unreadable {
            out.push(rejected(&op, op.mark_id.as_deref(), "marks_unreadable"));
            continue;
        }
        let r = apply_open_op(app, deck, &op, dir, max_dur, nyquist, master_busy || master_requested, &batch_start_epochs);
        if r.status == "applied" {
            record_id_remap(raw_op, r.mark_id.as_deref(), &mut id_map);
            receipts.record(&op.op_id, r.mark_id.as_deref());
            applied_count += 1;
            match op.op_type {
                LinkOpType::TriggerMaster => master_requested = true,
                LinkOpType::TriggerRender => {}
                _ => needs_flush = true,
            }
        }
        out.push(r);
    }
    if needs_flush && !app.write_marks() {
        let (
            marks,
            marks_on_disk,
            marks_dirty,
            taken_ai_marks,
            taken_ai_marks_on_disk,
            selected,
            stale,
            mark_external_epoch,
            pending_vanished_marks,
            pending_vanished_open_id,
            deck_needs_sync,
            render_generation,
            deleted_mark,
            undo,
        ) = rollback;
        app.marks = marks;
        app.marks_on_disk = marks_on_disk;
        app.marks_dirty = marks_dirty;
        app.taken_ai_marks = taken_ai_marks;
        app.taken_ai_marks_on_disk = taken_ai_marks_on_disk;
        app.selected_mark_id = selected;
        app.stale_chosen_marks = stale;
        app.mark_external_epoch = mark_external_epoch;
        app.pending_vanished_marks = pending_vanished_marks;
        app.pending_vanished_open_id = pending_vanished_open_id;
        app.deck_needs_sync = deck_needs_sync;
        app.render_generation = render_generation;
        app.deleted_mark = deleted_mark;
        app.undo = undo;
        app.reconcile_marks_from_disk();
        app.after_marks_changed();
        app.sync_deck_if_needed(deck);
        return Err(CoreError::io(f.path("marks.json"), std::io::Error::other("marks.json was not written: the phone's changes were taken back")));
    }
    if applied_count > 0 {
        f.write(RECEIPTS, &receipts.file).map_err(|e| write_failed(&f, RECEIPTS, e))?;
    }
    Ok(OpenOutcome { response: LinkOpBatchResponse { receipts: out, revision: revision(app), extra: Extra::new() }, master_requested, applied: applied_count })
}

/// `addMarkFromMobile`: the same spot marked again is the marker already there.
fn add_mark_from_mobile(app: &mut SongApp, m: Mark) -> String {
    if let Some(same) = app.marks.iter().find(|x| is_same_spot(x, &m)) {
        return same.id.clone();
    }
    let id = m.id.clone();
    let d = app.describe(&m);
    app.marks.push(m);
    app.marks.sort_by(|a, b| a.start.total_cmp(&b.start));
    app.save_marks();
    app.after_marks_changed();
    app.say(Text::with("iPhone에서 마커 추가됨: %@", vec![Arg::Text(d)]));
    id
}

fn apply_open_op(
    app: &mut SongApp,
    deck: &mut dyn Deck,
    op: &LinkOp,
    dir: &Path,
    max_dur: f64,
    nyquist: f64,
    master_busy: bool,
    batch_start_epochs: &HashMap<String, u64>,
) -> LinkOpReceipt {
    let id = op.mark_id.clone().filter(|id| app.mark(id).is_some());
    let not_found = || rejected(op, op.mark_id.as_deref(), "mark_not_found");
    match op.op_type {
        LinkOpType::AddMark => {
            app.reconcile_marks_from_disk();
            let (lo, hi) = match span_of(op, max_dur) {
                Ok(span) => span,
                Err(why) => return rejected(op, None, why),
            };
            let Ok(band) = validated_band(op.fmin, op.fmax, nyquist) else { return rejected(op, None, "invalid_band") };
            let mut m = new_mark(op, &app.marks, lo, hi, op.kind.unwrap_or(app.last_kind));
            m.anchor = app.anchor_for(lo);
            m.fmin = band.map(|b| b.0);
            m.fmax = band.map(|b| b.1);
            let saved = add_mark_from_mobile(app, m);
            applied(op, Some(&saved))
        }
        LinkOpType::UpdateMark => {
            let Some(id) = id else { return not_found() };
            if op.clear_band != Some(true) && validated_band(op.fmin, op.fmax, nyquist).is_err() {
                return rejected(op, Some(&id), "invalid_band");
            }
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            app.reconcile_marks_from_disk();
            if app.mark(&id).is_none() {
                return not_found();
            }
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            app.update_mark(&id, |m| update_fields(m, op, max_dur));
            if app.mark_external_epoch(&id) != epoch_before {
                return rejected(op, Some(&id), "mark_changed");
            }
            applied(op, Some(&id))
        }
        LinkOpType::DeleteMark => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            app.reconcile_marks_from_disk();
            if app.mark(&id).is_none() {
                return not_found();
            }
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            if app.delete_mark(&id, deck).is_some() {
                applied(op, Some(&id))
            } else if app.mark(&id).is_none() {
                not_found()
            } else {
                rejected(op, Some(&id), "mark_changed")
            }
        }
        LinkOpType::ChooseCandidate => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            app.reconcile_marks_from_disk();
            if app.mark(&id).is_none() {
                return not_found();
            }
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            if op.keep_original == Some(true) {
                app.choose(None, Some(&id));
                return if app.mark_external_epoch(&id) == epoch_before {
                    applied(op, Some(&id))
                } else {
                    rejected(op, Some(&id), "mark_changed")
                };
            }
            let fits = op.candidate_id.as_deref().and_then(|cid| app.candidates.iter().find(|c| c.id == cid && c.mark_id.as_deref() == Some(id.as_str())));
            let files = ProjectFiles::new(dir);
            match fits.filter(|c| files.path(&c.file).exists()) {
                // the phone heard another version of this fix (made again since): it has to listen again
                Some(c) if !candidate_version_matches(op, c, &files) => rejected(op, Some(&id), "candidate_version_changed"),
                Some(c) => {
                    let cid = c.id.clone();
                    app.choose(Some(&cid), Some(&id));
                    if app.mark_external_epoch(&id) == epoch_before {
                        applied(op, Some(&id))
                    } else {
                        rejected(op, Some(&id), "mark_changed")
                    }
                }
                None => rejected(op, Some(&id), "candidate_not_found"),
            }
        }
        LinkOpType::ReopenMark => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            app.reconcile_marks_from_disk();
            if app.mark(&id).is_none() {
                return not_found();
            }
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            app.clear_choice(&id);
            if app.mark_external_epoch(&id) == epoch_before {
                applied(op, Some(&id))
            } else {
                rejected(op, Some(&id), "mark_changed")
            }
        }
        LinkOpType::ArchiveCandidate => {
            let Some(id) = id else { return not_found() };
            let Some(cid) = op.candidate_id.clone().filter(|cid| app.candidates.iter().any(|c| &c.id == cid && c.mark_id.as_deref() == Some(id.as_str()))) else {
                return rejected(op, Some(&id), "candidate_not_found");
            };
            if app.mark(&id).and_then(|m| m.chosen_candidate_id.as_deref()) == Some(cid.as_str()) {
                return rejected(op, Some(&id), "candidate_chosen");
            }
            match app.try_archive(&[cid]) {
                Ok(_) => applied(op, Some(&id)),
                Err(_) => rejected(op, Some(&id), "settings_write_failed"),
            }
        }
        LinkOpType::RequestAI => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            app.reconcile_marks_from_disk();
            if app.mark(&id).is_none() {
                return not_found();
            }
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            if op.requested == Some(false) {
                app.cancel_request(&id);
            } else {
                app.request(&id);
            }
            if app.mark_external_epoch(&id) == epoch_before {
                applied(op, Some(&id))
            } else {
                rejected(op, Some(&id), "mark_changed")
            }
        }
        LinkOpType::TriggerRender => {
            let Some(id) = id else { return not_found() };
            if app.rendering_mark_id().is_some() {
                return rejected(op, Some(&id), "busy");
            }
            let m = app.mark(&id).cloned().expect("found above");
            if !app.cards(&m).iter().any(|c| c.is_active()) && app.card_candidate(&id).is_none() {
                return rejected(op, Some(&id), "no_active_effects");
            }
            if !app.write_marks() {
                return rejected(op, Some(&id), if app.marks_unreadable { "marks_unreadable" } else { "save_failed" });
            }
            app.schedule_render(&id);
            applied(op, Some(&id))
        }
        LinkOpType::TriggerMaster => {
            if master_busy || app.has_pending_renders() {
                return rejected(op, None, "busy");
            }
            if !app.write_marks() {
                return rejected(op, None, if app.marks_unreadable { "marks_unreadable" } else { "save_failed" });
            }
            applied(op, None)
        }
    }
}

/// The ids of the fixes that are put away in a project's app.json (for a test that reads them back).
pub fn archived_in(dir: &Path) -> BTreeSet<String> {
    ProjectFiles::new(dir).read::<AppSettingsFile>("app.json").and_then(|s| s.archived_candidates).unwrap_or_default().into_iter().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn receipts_evict_oldest_across_reloads_even_for_reverse_sorted_ids() {
        let mut receipts = Receipts::new(MobileReceiptsFile::default(), "phone");
        for i in (5..2005).rev() {
            receipts.record(&format!("op-{i:04}"), None);
        }
        let bytes = serde_json::to_vec(&receipts.file).unwrap();
        let mut reloaded = Receipts::new(serde_json::from_slice(&bytes).unwrap(), "phone");
        for i in (0..5).rev() {
            reloaded.record(&format!("op-{i:04}"), Some("m1"));
        }
        assert_eq!(reloaded.file.applied_ops.len(), MAX_RECEIPTS);
        assert_eq!(reloaded.file.applied_order.len(), MAX_RECEIPTS);
        for i in 0..2005 {
            assert_eq!(reloaded.lookup(&format!("op-{i:04}")).is_some(), i < 2000);
        }
        assert_eq!(reloaded.lookup("op-0000").unwrap(), "m1");
    }

    #[test]
    fn same_batch_merge_remaps_subsequent_ops_and_resends_in_open_and_closed_projects() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-remap");
        let root = temp.path().join("song");
        std::fs::create_dir_all(&root).unwrap();
        let meta = ProjectMeta {
            title: "Song".into(),
            slug: "song".into(),
            audio: "audio.wav".into(),
            sample_rate: 48_000,
            channels: 2,
            duration: 120.0,
            audio_sha256: None,
            kind: None,
            linked_beat: None,
            source: None,
            schema_version: Some(1),
            extra: Extra::new(),
        };
        let mut f = ProjectFiles::new(&root);
        f.write("project.json", &meta).unwrap();
        let existing = Mark {
            id: "canon-1".into(),
            start: 5.0,
            end: 5.5,
            kind: MarkKind::Noise,
            note: "orig".into(),
            amount: MarkAmount::Normal,
            keep: vec!["melody".into(), "timing".into()],
            anchor: None,
            status: "open".into(),
            chosen_candidate_id: None,
            created: iso::now(),
            updated: iso::now(),
            requested: None,
            fmin: None,
            fmax: None,
            chain: None,
            stem: None,
            pitch: None,
            pitch_part: None,
            harmonics: None,
            source: None,
            extra: Extra::new(),
        };
        f.write("marks.json", &MarksFile::new(vec![existing])).unwrap();

        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };

        // 1. Closed project: provisional id merges onto canon-1 and subsequent update uses canon-1.
        let closed1 = apply_closed(
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "c-add", "type": "add_mark", "mark_id": "prov-1", "start": 5.002, "end": 5.502, "kind": "noise"}),
                serde_json::json!({"op_id": "c-upd", "type": "update_mark", "mark_id": "prov-1", "note": "closed-edit"}),
            ]),
        )
        .unwrap()
        .unwrap();
        assert_eq!(closed1.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
        assert_eq!(closed1.receipts.iter().map(|r| r.mark_id.as_deref()).collect::<Vec<_>>(), [Some("canon-1"), Some("canon-1")]);
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks[0].note, "closed-edit");

        // Resending c-add (duplicate) still propagates prov-1 -> canon-1 to new ops in the batch.
        let closed2 = apply_closed(
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "c-add", "type": "add_mark", "mark_id": "prov-1", "start": 5.002, "end": 5.502}),
                serde_json::json!({"op_id": "c-upd-2", "type": "update_mark", "mark_id": "prov-1", "note": "closed-edit-2"}),
            ]),
        )
        .unwrap()
        .unwrap();
        assert_eq!(closed2.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["duplicate", "applied"]);
        assert_eq!(closed2.receipts.iter().map(|r| r.mark_id.as_deref()).collect::<Vec<_>>(), [Some("canon-1"), Some("canon-1")]);

        // 2. Open project: sequential merge and trigger_master guards.
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        let open1 = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "o-add", "type": "add_mark", "mark_id": "prov-open", "start": 5.003, "end": 5.503}),
                serde_json::json!({"op_id": "o-upd", "type": "update_mark", "mark_id": "prov-open", "note": "open-edit"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(open1.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
        assert_eq!(app.mark("canon-1").unwrap().note, "open-edit");

        app.rendering_mark_id = Some("canon-1".into());
        let busy_master = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![serde_json::json!({"op_id": "op-m-busy", "type": "trigger_master"})]),
            false,
        )
        .unwrap();
        assert_eq!(busy_master.response.receipts[0].status, "rejected");
        assert_eq!(busy_master.response.receipts[0].reason.as_deref(), Some("busy"));
        assert!(!busy_master.master_requested);
        app.rendering_mark_id = None;

        app.marks_unreadable = true;
        let bad_master = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![serde_json::json!({"op_id": "op-m-unreadable", "type": "trigger_master"})]),
            false,
        )
        .unwrap();
        assert_eq!(bad_master.response.receipts[0].status, "rejected");
        assert_eq!(bad_master.response.receipts[0].reason.as_deref(), Some("marks_unreadable"));
        assert!(!bad_master.master_requested);
        app.marks_unreadable = false;

        // Neither rejected trigger_master recorded a receipt, so retrying succeeds.
        let receipts_on_disk = read_receipts(&f).unwrap();
        assert!(!receipts_on_disk.applied_ops.contains_key("phone:op-m-busy"));
        assert!(!receipts_on_disk.applied_ops.contains_key("phone:op-m-unreadable"));
    }

    #[test]
    fn archive_candidate_failure_is_rejected_without_receipt_so_retry_applies() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-archive-fail");
        let root = temp.path().join("song");
        std::fs::create_dir_all(&root).unwrap();
        let meta = ProjectMeta {
            title: "Song".into(),
            slug: "song".into(),
            audio: "audio.wav".into(),
            sample_rate: 48_000,
            channels: 2,
            duration: 120.0,
            audio_sha256: None,
            kind: None,
            linked_beat: None,
            source: None,
            schema_version: Some(1),
            extra: Extra::new(),
        };
        let mut f = ProjectFiles::new(&root);
        f.write("project.json", &meta).unwrap();
        let m = Mark {
            id: "m1".into(),
            start: 1.0,
            end: 2.0,
            kind: MarkKind::Noise,
            note: String::new(),
            amount: MarkAmount::Normal,
            keep: vec!["melody".into()],
            anchor: None,
            status: "open".into(),
            chosen_candidate_id: None,
            created: iso::now(),
            updated: iso::now(),
            requested: None,
            fmin: None,
            fmax: None,
            chain: None,
            stem: None,
            pitch: None,
            pitch_part: None,
            harmonics: None,
            source: None,
            extra: Extra::new(),
        };
        f.write("marks.json", &MarksFile::new(vec![m])).unwrap();
        std::fs::create_dir_all(root.join("candidates")).unwrap();
        std::fs::write(root.join("candidates/c1.wav"), b"wav").unwrap();
        f.write(
            "candidates.json",
            &serde_json::json!({"schema_version":1,"candidates":[{"id":"c1","mark_id":"m1","file":"candidates/c1.wav","label":"Fix","created":iso::now()}]}),
        )
        .unwrap();
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();

        std::fs::write(root.join("app.json"), b"{broken").unwrap();
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "arch-1", "type": "archive_candidate", "mark_id": "m1", "candidate_id": "c1"}]
        }))
        .unwrap();
        let failed = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
        assert_eq!(failed.response.receipts[0].status, "rejected");
        assert_eq!(failed.response.receipts[0].reason.as_deref(), Some("settings_write_failed"));
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:arch-1"));

        // Repair app.json and replay the same op_id: now it applies cleanly.
        std::fs::write(root.join("app.json"), br#"{"schema_version":1,"lyrics_offset":0.0}"#).unwrap();
        let ok = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
        assert_eq!(ok.response.receipts[0].status, "applied");
        assert!(archived_in(&root).contains("c1"));
    }

    fn make_link_test_mark(id: &str, start: f64, end: f64, note: &str) -> Mark {
        Mark {
            id: id.into(),
            start,
            end,
            kind: MarkKind::Noise,
            note: note.into(),
            amount: MarkAmount::Normal,
            keep: vec!["melody".into()],
            anchor: None,
            status: "open".into(),
            chosen_candidate_id: None,
            created: iso::now(),
            updated: iso::now(),
            requested: None,
            fmin: None,
            fmax: None,
            chain: None,
            stem: None,
            pitch: None,
            pitch_part: None,
            harmonics: None,
            source: None,
            extra: Extra::new(),
        }
    }

    fn write_link_project(root: &Path, marks: Vec<Mark>) -> ProjectFiles {
        std::fs::create_dir_all(root).unwrap();
        let meta = ProjectMeta {
            title: "Song".into(),
            slug: "song".into(),
            audio: "audio.wav".into(),
            sample_rate: 48_000,
            channels: 2,
            duration: 120.0,
            audio_sha256: None,
            kind: None,
            linked_beat: None,
            source: None,
            schema_version: Some(1),
            extra: Extra::new(),
        };
        let mut f = ProjectFiles::new(root);
        f.write("project.json", &meta).unwrap();
        f.write("marks.json", &MarksFile::new(marks)).unwrap();
        f
    }

    #[cfg(unix)]
    #[test]
    fn failed_link_batch_rollback_preserves_unpolled_external_edits_on_close() {
        use std::os::unix::fs::PermissionsExt;
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-rollback-baseline");
        let root = temp.path().join("song");
        let f = write_link_project(
            &root,
            vec![make_link_test_mark("a", 0.1, 0.2, ""), make_link_test_mark("b", 0.5, 0.6, "")],
        );
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        // Ensure .app-write.lock exists before making directory read-only.
        assert!(app.write_marks());

        // External edit updates B before the handle polls.
        let mut disk: MarksFile = f.read("marks.json").unwrap();
        disk.marks.iter_mut().find(|m| m.id == "b").unwrap().note = "external".into();
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk).unwrap()).unwrap();

        // Deny creating sibling temp files inside root while keeping marks.json readable.
        let orig_mode = std::fs::metadata(&root).unwrap().permissions().mode();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o555)).unwrap();

        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "upd-a", "type": "update_mark", "mark_id": "a", "note": "phone"}]
        }))
        .unwrap();
        let err = apply_open(&mut app, &mut deck, &root, &req, false);
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(orig_mode)).unwrap();
        assert!(err.is_err(), "blocked write must fail apply_open");

        app.close_project(&mut deck, false).unwrap();
        let after: MarksFile = f.read("marks.json").unwrap();
        assert_eq!(after.marks.iter().find(|m| m.id == "a").unwrap().note, "");
        assert_eq!(after.marks.iter().find(|m| m.id == "b").unwrap().note, "external");
    }

    #[test]
    fn link_delete_and_update_reject_externally_modified_mark_without_receipt() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-conflict-receipt");
        let root = temp.path().join("song");
        let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();

        // Externally modify A before polling.
        let mut disk: MarksFile = f.read("marks.json").unwrap();
        disk.marks[0].note = "external".into();
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk).unwrap()).unwrap();

        let del_req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "del-a", "type": "delete_mark", "mark_id": "a"}]
        }))
        .unwrap();
        let del_res = apply_open(&mut app, &mut deck, &root, &del_req, false).unwrap();
        assert_eq!(del_res.response.receipts[0].status, "rejected");
        assert_eq!(del_res.response.receipts[0].reason.as_deref(), Some("mark_changed"));
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:del-a"));
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks[0].note, "external");

        // Fresh handle with stale A again: update_mark must also reject without receipt.
        let mut app2 = SongApp::new();
        let mut deck2 = crate::app::test_support::deck();
        let mut orig_disk: MarksFile = f.read("marks.json").unwrap();
        orig_disk.marks[0].note = "".into();
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&orig_disk).unwrap()).unwrap();
        app2.open(&root, &mut deck2).unwrap();
        orig_disk.marks[0].note = "external".into();
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&orig_disk).unwrap()).unwrap();

        let upd_req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "upd-a-stale", "type": "update_mark", "mark_id": "a", "note": "phone"}]
        }))
        .unwrap();
        let upd_res = apply_open(&mut app2, &mut deck2, &root, &upd_req, false).unwrap();
        assert_eq!(upd_res.response.receipts[0].status, "rejected");
        assert_eq!(upd_res.response.receipts[0].reason.as_deref(), Some("mark_changed"));
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:upd-a-stale"));
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks[0].note, "external");

        // 2-op batch [update(B), update(A)] after external edit to A: B applies, A rejects against batch-start epoch.
        let batch_root1 = temp.path().join("song-batch-upd");
        let fb1 = write_link_project(
            &batch_root1,
            vec![make_link_test_mark("a", 0.1, 0.2, ""), make_link_test_mark("b", 0.5, 0.6, "")],
        );
        let mut app_b1 = SongApp::new();
        let mut deck_b1 = crate::app::test_support::deck();
        app_b1.open(&batch_root1, &mut deck_b1).unwrap();
        let mut disk_b1: MarksFile = fb1.read("marks.json").unwrap();
        disk_b1.marks.iter_mut().find(|m| m.id == "a").unwrap().note = "external".into();
        std::fs::write(batch_root1.join("marks.json"), serde_json::to_vec(&disk_b1).unwrap()).unwrap();

        let batch_upd_req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [
                {"op_id": "b1-upd-b", "type": "update_mark", "mark_id": "b", "note": "phoneB"},
                {"op_id": "b1-upd-a", "type": "update_mark", "mark_id": "a", "note": "phoneA"}
            ]
        }))
        .unwrap();
        let batch_upd_res = apply_open(&mut app_b1, &mut deck_b1, &batch_root1, &batch_upd_req, false).unwrap();
        assert_eq!(batch_upd_res.response.receipts[0].status, "applied");
        assert_eq!(batch_upd_res.response.receipts[1].status, "rejected");
        assert_eq!(batch_upd_res.response.receipts[1].reason.as_deref(), Some("mark_changed"));
        let r1 = read_receipts(&fb1).unwrap();
        assert!(r1.applied_ops.contains_key("phone:b1-upd-b"));
        assert!(!r1.applied_ops.contains_key("phone:b1-upd-a"));
        let after_b1 = fb1.read::<MarksFile>("marks.json").unwrap();
        assert_eq!(after_b1.marks.iter().find(|m| m.id == "b").unwrap().note, "phoneB");
        assert_eq!(after_b1.marks.iter().find(|m| m.id == "a").unwrap().note, "external");

        // 2-op batch [update(B), delete(A)] after external edit to A: B applies, A rejects against batch-start epoch.
        let batch_root2 = temp.path().join("song-batch-del");
        let fb2 = write_link_project(
            &batch_root2,
            vec![make_link_test_mark("a", 0.1, 0.2, ""), make_link_test_mark("b", 0.5, 0.6, "")],
        );
        let mut app_b2 = SongApp::new();
        let mut deck_b2 = crate::app::test_support::deck();
        app_b2.open(&batch_root2, &mut deck_b2).unwrap();
        let mut disk_b2: MarksFile = fb2.read("marks.json").unwrap();
        disk_b2.marks.iter_mut().find(|m| m.id == "a").unwrap().note = "external".into();
        std::fs::write(batch_root2.join("marks.json"), serde_json::to_vec(&disk_b2).unwrap()).unwrap();

        let batch_del_req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [
                {"op_id": "b2-upd-b", "type": "update_mark", "mark_id": "b", "note": "phoneB2"},
                {"op_id": "b2-del-a", "type": "delete_mark", "mark_id": "a"}
            ]
        }))
        .unwrap();
        let batch_del_res = apply_open(&mut app_b2, &mut deck_b2, &batch_root2, &batch_del_req, false).unwrap();
        assert_eq!(batch_del_res.response.receipts[0].status, "applied");
        assert_eq!(batch_del_res.response.receipts[1].status, "rejected");
        assert_eq!(batch_del_res.response.receipts[1].reason.as_deref(), Some("mark_changed"));
        let r2 = read_receipts(&fb2).unwrap();
        assert!(r2.applied_ops.contains_key("phone:b2-upd-b"));
        assert!(!r2.applied_ops.contains_key("phone:b2-del-a"));
        let after_b2 = fb2.read::<MarksFile>("marks.json").unwrap();
        assert_eq!(after_b2.marks.iter().find(|m| m.id == "b").unwrap().note, "phoneB2");
        assert_eq!(after_b2.marks.iter().find(|m| m.id == "a").unwrap().note, "external");
    }
}
