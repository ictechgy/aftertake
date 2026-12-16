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

use std::collections::BTreeSet;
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

/// A batch for a project that is not open in the app: its files are read, changed and written here. None
/// when the folder holds no project.
pub fn apply_closed(dir: &Path, request: &LinkOpBatchRequest) -> Result<Option<LinkOpBatchResponse>> {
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
    let (mut any_applied, mut marks_changed, mut settings_changed) = (false, false, false);
    for op in &request.ops {
        if let Some(dup) = receipts.duplicate(op) {
            out.push(dup);
            continue;
        }
        let r = apply_closed_op(op, &mut marks_file.marks, lyrics.as_ref(), lyrics_offset, &candidates, max_dur, nyquist);
        if r.status == "applied" {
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

fn apply_closed_op(op: &LinkOp, marks: &mut Vec<Mark>, lyrics: Option<&LyricsFile>, lyrics_offset: f64, candidates: &[Candidate], max_dur: f64, nyquist: f64) -> LinkOpReceipt {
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
                    Some(cid) => cid.to_string(),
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
    let rollback = (app.marks.clone(), app.selected_mark_id.clone(), app.stale_chosen_marks.clone());

    let mut receipts = Receipts::new(receipts_file, &request.client_id);
    let mut out = Vec::new();
    let (mut applied_count, mut needs_flush, mut master_requested) = (0usize, false, false);
    for op in &request.ops {
        if let Some(dup) = receipts.duplicate(op) {
            out.push(dup);
            continue;
        }
        if app.marks_unreadable && op.op_type != LinkOpType::TriggerMaster {
            out.push(rejected(op, op.mark_id.as_deref(), "marks_unreadable"));
            continue;
        }
        let r = apply_open_op(app, deck, op, dir, max_dur, nyquist, master_busy || master_requested);
        if r.status == "applied" {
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
        let (marks, selected, stale) = rollback;
        app.marks = marks;
        app.selected_mark_id = selected;
        app.stale_chosen_marks = stale;
        app.after_marks_changed();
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

fn apply_open_op(app: &mut SongApp, deck: &mut dyn Deck, op: &LinkOp, dir: &Path, max_dur: f64, nyquist: f64, master_busy: bool) -> LinkOpReceipt {
    let id = op.mark_id.clone().filter(|id| app.mark(id).is_some());
    let not_found = || rejected(op, op.mark_id.as_deref(), "mark_not_found");
    match op.op_type {
        LinkOpType::AddMark => {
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
            app.update_mark(&id, |m| update_fields(m, op, max_dur));
            applied(op, Some(&id))
        }
        LinkOpType::DeleteMark => {
            let Some(id) = id else { return not_found() };
            app.delete_mark(&id, deck);
            applied(op, Some(&id))
        }
        LinkOpType::ChooseCandidate => {
            let Some(id) = id else { return not_found() };
            if op.keep_original == Some(true) {
                app.choose(None, Some(&id));
                return applied(op, Some(&id));
            }
            let fits = op.candidate_id.as_deref().and_then(|cid| app.candidates.iter().find(|c| c.id == cid && c.mark_id.as_deref() == Some(id.as_str())));
            match fits.filter(|c| ProjectFiles::new(dir).path(&c.file).exists()).map(|c| c.id.clone()) {
                Some(cid) => {
                    app.choose(Some(&cid), Some(&id));
                    applied(op, Some(&id))
                }
                None => rejected(op, Some(&id), "candidate_not_found"),
            }
        }
        LinkOpType::ReopenMark => {
            let Some(id) = id else { return not_found() };
            app.clear_choice(&id);
            applied(op, Some(&id))
        }
        LinkOpType::ArchiveCandidate => {
            let Some(id) = id else { return not_found() };
            let Some(cid) = op.candidate_id.clone().filter(|cid| app.candidates.iter().any(|c| &c.id == cid && c.mark_id.as_deref() == Some(id.as_str()))) else {
                return rejected(op, Some(&id), "candidate_not_found");
            };
            if app.mark(&id).and_then(|m| m.chosen_candidate_id.as_deref()) == Some(cid.as_str()) {
                return rejected(op, Some(&id), "candidate_chosen");
            }
            app.archive(&[cid]);
            applied(op, Some(&id))
        }
        LinkOpType::RequestAI => {
            let Some(id) = id else { return not_found() };
            if op.requested == Some(false) {
                app.cancel_request(&id);
            } else {
                app.request(&id);
            }
            applied(op, Some(&id))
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
            app.write_marks();
            app.schedule_render(&id);
            applied(op, Some(&id))
        }
        LinkOpType::TriggerMaster => {
            if master_busy {
                return rejected(op, None, "busy");
            }
            app.write_marks();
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
}
