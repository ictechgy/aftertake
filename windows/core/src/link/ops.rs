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
use std::sync::atomic::{AtomicI64, Ordering};

use serde::{Deserialize, Serialize};
use serde_json::Value;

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

const OP_META_KEY: &str = "op_meta";
const MARK_GENS_KEY: &str = "mark_gens";
const NEXT_SEQ_KEY: &str = "next_seq";

#[derive(Debug, Clone, Serialize, Deserialize)]
struct OpMeta {
    op_type: LinkOpType,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prov_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    created: Option<String>,
    #[serde(default)]
    mark_gen: u64,
    seq: u64,
}

struct AppliedReceipt {
    op_id: String,
    mark_id: Option<String>,
    op_type: LinkOpType,
    prov_id: Option<String>,
    created: Option<String>,
}

#[derive(Debug, Clone)]
enum AliasBinding {
    Bound { canon: String, seq: u64 },
    Ambiguous { seq: u64 },
}

type AliasMap = HashMap<String, AliasBinding>;

fn unique_iso_now() -> String {
    static LAST_MS: AtomicI64 = AtomicI64::new(0);
    let now = iso::now();
    let cur_ms = iso::parse(&now).unwrap_or(0);
    let mut prev = LAST_MS.load(Ordering::Relaxed);
    loop {
        let next = if cur_ms > prev { cur_ms } else { prev + 1 };
        match LAST_MS.compare_exchange_weak(prev, next, Ordering::Relaxed, Ordering::Relaxed) {
            Ok(_) => {
                return if next == cur_ms { now } else { iso::format(next, 0) };
            }
            Err(actual) => prev = actual,
        }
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

    fn key_for(&self, op_id: &str) -> Option<String> {
        let scoped = format!("{}:{op_id}", self.client);
        if self.file.applied_ops.contains_key(&scoped) {
            Some(scoped)
        } else if self.file.applied_ops.contains_key(op_id) {
            Some(op_id.to_string())
        } else {
            None
        }
    }

    /// The marker an op already applied made ("" for none): looked up under the client's name, then as the
    /// bare op id an older app wrote.
    fn lookup(&self, op_id: &str) -> Option<&String> {
        self.file.applied_ops.get(&format!("{}:{op_id}", self.client)).or_else(|| self.file.applied_ops.get(op_id))
    }

    fn lookup_meta(&self, op_id: &str) -> Option<OpMeta> {
        let key = self.key_for(op_id)?;
        let val = self.file.extra.get(OP_META_KEY)?.as_object()?.get(&key)?;
        serde_json::from_value(val.clone()).ok()
    }

    fn next_seq(&self) -> u64 {
        self.file.extra.get(NEXT_SEQ_KEY).and_then(Value::as_u64).unwrap_or(1)
    }

    fn mark_gen(&self, mark_id: &str) -> u64 {
        self.file
            .extra
            .get(MARK_GENS_KEY)
            .and_then(Value::as_object)
            .and_then(|m| m.get(mark_id))
            .and_then(Value::as_u64)
            .unwrap_or(0)
    }

    fn bump_mark_gen(&mut self, mark_id: &str) {
        let cur = self.mark_gen(mark_id);
        let gens = self
            .file
            .extra
            .entry(MARK_GENS_KEY.to_string())
            .or_insert_with(|| Value::Object(serde_json::Map::new()));
        if !gens.is_object() {
            *gens = Value::Object(serde_json::Map::new());
        }
        gens.as_object_mut()
            .expect("object above")
            .insert(mark_id.to_string(), Value::from(cur.saturating_add(1)));
    }

    fn record_with_meta(&mut self, entry: &AppliedReceipt) {
        let key = format!("{}:{}", self.client, entry.op_id);
        let seq = self.next_seq();
        self.file.extra.insert(NEXT_SEQ_KEY.to_string(), Value::from(seq.saturating_add(1)));
        let mark_gen = entry.mark_id.as_deref().map_or(0, |id| self.mark_gen(id));
        if self
            .file
            .applied_ops
            .insert(key.clone(), entry.mark_id.as_deref().unwrap_or("").to_string())
            .is_none()
        {
            self.file.applied_order.push_back(key.clone());
        }
        let meta = OpMeta {
            op_type: entry.op_type,
            prov_id: entry.prov_id.clone(),
            created: entry.created.clone(),
            mark_gen,
            seq,
        };
        if let Ok(meta_val) = serde_json::to_value(meta) {
            let metas = self
                .file
                .extra
                .entry(OP_META_KEY.to_string())
                .or_insert_with(|| Value::Object(serde_json::Map::new()));
            if !metas.is_object() {
                *metas = Value::Object(serde_json::Map::new());
            }
            metas.as_object_mut().expect("object above").insert(key, meta_val);
        }
        if entry.op_type == LinkOpType::DeleteMark {
            if let Some(id) = entry.mark_id.as_deref() {
                self.bump_mark_gen(id);
            }
        }
        while self.file.applied_ops.len() > MAX_RECEIPTS {
            let oldest = self.file.applied_order.pop_front().expect("one key per receipt");
            self.file.applied_ops.remove(&oldest);
            let remove_meta_key = match self.file.extra.get_mut(OP_META_KEY).and_then(Value::as_object_mut) {
                Some(map) => {
                    map.remove(&oldest);
                    map.is_empty()
                }
                None => false,
            };
            if remove_meta_key {
                self.file.extra.remove(OP_META_KEY);
            }
        }
    }

    #[cfg(test)]
    fn record(&mut self, op_id: &str, mark_id: Option<&str>) {
        self.record_with_meta(&AppliedReceipt {
            op_id: op_id.to_string(),
            mark_id: mark_id.map(str::to_string),
            op_type: LinkOpType::UpdateMark,
            prov_id: None,
            created: None,
        });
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

fn remap_op(op: &LinkOp, aliases: &AliasMap) -> LinkOp {
    let mut copy = op.clone();
    if copy.op_type != LinkOpType::AddMark {
        if let Some(AliasBinding::Bound { canon, .. }) = copy.mark_id.as_deref().and_then(|id| aliases.get(id)) {
            copy.mark_id = Some(canon.clone());
        }
    }
    copy
}

fn is_ambiguous_delete(raw_op: &LinkOp, aliases: &AliasMap) -> bool {
    raw_op.op_type == LinkOpType::DeleteMark
        && raw_op
            .mark_id
            .as_deref()
            .and_then(|id| aliases.get(id))
            .is_some_and(|b| matches!(b, AliasBinding::Ambiguous { .. }))
}

fn record_fresh_add_alias(
    raw_op: &LinkOp,
    canonical: Option<&str>,
    seq: u64,
    existing_marks: &[Mark],
    aliases: &mut AliasMap,
) {
    if raw_op.op_type != LinkOpType::AddMark {
        return;
    }
    let (Some(prov), Some(canon)) = (raw_op.mark_id.as_deref(), canonical) else {
        return;
    };
    if prov == canon {
        aliases.remove(prov);
        return;
    }
    if existing_marks.iter().any(|m| m.id == prov) {
        return;
    }
    aliases.insert(prov.to_string(), AliasBinding::Bound { canon: canon.to_string(), seq });
}

fn record_duplicate_add_alias(
    raw_op: &LinkOp,
    prior_canon: Option<&str>,
    meta: Option<&OpMeta>,
    current_gen: impl Fn(&str) -> u64,
    existing_marks: &[Mark],
    aliases: &mut AliasMap,
) {
    if raw_op.op_type != LinkOpType::AddMark {
        return;
    }
    let Some(prov) = raw_op.mark_id.as_deref() else {
        return;
    };
    if existing_marks.iter().any(|m| m.id == prov) {
        return;
    }
    let valid = meta.and_then(|m| {
        let canon = prior_canon?;
        let matches = m.op_type == LinkOpType::AddMark
            && m.prov_id.as_deref() == Some(prov)
            && prov != canon
            && m.mark_gen == current_gen(canon)
            && existing_marks.iter().filter(|x| x.id == canon).count() == 1
            && existing_marks
                .iter()
                .find(|x| x.id == canon)
                .is_some_and(|x| m.created.as_deref() == Some(x.created.as_str()));
        matches.then_some((canon, m.seq))
    });
    if let Some((canon, seq)) = valid {
        let should_update = match aliases.get(prov) {
            None => true,
            Some(AliasBinding::Bound { seq: existing_seq, .. }) => seq >= *existing_seq,
            Some(AliasBinding::Ambiguous { seq: existing_seq }) => seq > *existing_seq,
        };
        if should_update {
            aliases.insert(prov.to_string(), AliasBinding::Bound { canon: canon.to_string(), seq });
        }
    } else {
        let inv_seq = meta
            .filter(|m| m.op_type == LinkOpType::AddMark && m.prov_id.as_deref() == Some(prov))
            .map_or(u64::MAX, |m| m.seq);
        let should_update = match aliases.get(prov) {
            None => true,
            Some(AliasBinding::Bound { seq: existing_seq, .. }) => inv_seq >= *existing_seq,
            Some(AliasBinding::Ambiguous { seq: existing_seq }) => inv_seq >= *existing_seq,
        };
        if should_update {
            aliases.insert(prov.to_string(), AliasBinding::Ambiguous { seq: inv_seq });
        }
    }
}

fn persist_receipts_locked(dir: &Path, client_id: &str, applied_ops: &[AppliedReceipt]) -> Result<()> {
    let path = dir.join(RECEIPTS);
    crate::app::file_tx::with_project_write_lock(dir, || {
        for _ in 0..3 {
            let before = crate::app::file_tx::read_raw_optional(&path)?;
            let file = match before.as_deref() {
                None => MobileReceiptsFile::default(),
                Some(bytes) => {
                    crate::app::file_tx::check_schema_version_bytes(RECEIPTS, bytes)?;
                    serde_json::from_slice::<MobileReceiptsFile>(bytes).map_err(|e| CoreError::Decode {
                        file: RECEIPTS.to_string(),
                        message: e.to_string(),
                    })?
                }
            };
            let mut receipts = Receipts::new(file, client_id);
            for entry in applied_ops {
                receipts.record_with_meta(entry);
            }
            match crate::app::file_tx::publish_json_if_unchanged(&path, RECEIPTS, before.as_deref(), &receipts.file)? {
                crate::app::file_tx::PublishOutcome::Published => return Ok(()),
                crate::app::file_tx::PublishOutcome::Conflict => continue,
            }
        }
        Err(CoreError::io(&path, std::io::Error::other("receipts changed concurrently")))
    })
}

/// A batch for a project that is not open in the app: its files are read, changed and written here. None
/// when the folder holds no project.
pub fn apply_closed(dir: &Path, request: &LinkOpBatchRequest) -> Result<Option<LinkOpBatchResponse>> {
    crate::app::file_tx::with_link_batch_lock(dir, || {
        crate::app::file_tx::with_project_write_lock(dir, || apply_closed_inner(dir, request))
    })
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
    let mut aliases: AliasMap = HashMap::new();
    let (mut any_applied, mut marks_changed, mut settings_changed) = (false, false, false);
    let project = ClosedProject { files: &f, lyrics: lyrics.as_ref(), lyrics_offset, candidates: &candidates, max_dur, nyquist };
    for raw_op in &request.ops {
        if let Some(dup) = receipts.duplicate(raw_op) {
            let meta = receipts.lookup_meta(&raw_op.op_id);
            record_duplicate_add_alias(
                raw_op,
                dup.mark_id.as_deref(),
                meta.as_ref(),
                |id| receipts.mark_gen(id),
                &marks_file.marks,
                &mut aliases,
            );
            out.push(dup);
            continue;
        }
        if is_ambiguous_delete(raw_op, &aliases) {
            out.push(rejected(raw_op, raw_op.mark_id.as_deref(), "mark_changed"));
            continue;
        }
        let op = remap_op(raw_op, &aliases);
        let r = apply_closed_op(&op, &project, &mut marks_file.marks);
        if r.status == "applied" {
            let seq = receipts.next_seq();
            let created = (raw_op.op_type == LinkOpType::AddMark).then(|| {
                marks_file
                    .marks
                    .iter()
                    .find(|m| Some(m.id.as_str()) == r.mark_id.as_deref())
                    .map(|m| m.created.clone())
            }).flatten();
            record_fresh_add_alias(raw_op, r.mark_id.as_deref(), seq, &marks_file.marks, &mut aliases);
            receipts.record_with_meta(&AppliedReceipt {
                op_id: op.op_id.clone(),
                mark_id: r.mark_id.clone(),
                op_type: raw_op.op_type,
                prov_id: (raw_op.op_type == LinkOpType::AddMark).then(|| raw_op.mark_id.clone()).flatten(),
                created,
            });
            any_applied = true;
            match (op.op_type, &op.candidate_id) {
                (LinkOpType::ArchiveCandidate, Some(cid)) => {
                    // 보관 of a project that is not open goes into its app.json (the app's own file)
                    let s = settings.get_or_insert_with(AppSettingsFile::default);
                    let put = s.archived_candidates.get_or_insert_with(Vec::new);
                    if !put.contains(cid) {
                        put.push(cid.clone());
                    }
                    crate::app::file_tx::set_archive_token(s, cid);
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

fn new_mark(
    op: &LinkOp,
    existing: &[Mark],
    reserved_ids: &BTreeSet<String>,
    lo: f64,
    hi: f64,
    kind: MarkKind,
) -> Mark {
    let id = match op.mark_id.as_deref() {
        Some(id)
            if is_valid_mark_id(id)
                && !existing.iter().any(|m| m.id == id)
                && !reserved_ids.contains(id) =>
        {
            id.to_string()
        }
        _ => {
            let mut fresh = new_mark_id();
            while existing.iter().any(|m| m.id == fresh) || reserved_ids.contains(&fresh) {
                fresh = new_mark_id();
            }
            fresh
        }
    };
    let now = unique_iso_now();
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
            let mut m = new_mark(op, marks, &BTreeSet::new(), lo, hi, op.kind.unwrap_or(MarkKind::Noise));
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
            if marks.iter().any(|x| x.chosen_candidate_id.as_deref() == Some(cid)) {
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
    crate::app::file_tx::with_link_batch_lock(dir, || apply_open_inner(app, deck, dir, request, master_busy))
}

fn apply_open_inner(app: &mut SongApp, deck: &mut dyn Deck, dir: &Path, request: &LinkOpBatchRequest, master_busy: bool) -> Result<OpenOutcome> {
    let f = ProjectFiles::new(dir);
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
        app.mark_focused,
        app.band_solo,
        app.status.clone(),
        app.status_serial,
        app.session_dirty,
        app.scheduled_renders.clone(),
        app.render_again.clone(),
        app.render_after_stop.clone(),
        app.committed_renders.clone(),
        app.requested_renders.clone(),
        app.queued_archive_tokens.clone(),
        app.strength_baselines.clone(),
    );
    let mut batch_start_epochs: HashMap<String, u64> = app
        .marks
        .iter()
        .map(|m| (m.id.clone(), app.mark_external_epoch(&m.id)))
        .collect();
    app.reconcile_marks_from_disk();
    let batch_start_numbers: HashMap<String, usize> = app
        .marks
        .iter()
        .enumerate()
        .map(|(i, m)| (m.id.clone(), i + 1))
        .collect();

    let receipts = Receipts::new(receipts_file, &request.client_id);
    let mut in_batch_next_seq = receipts.next_seq();
    let mut in_batch_gens: HashMap<String, u64> = HashMap::new();
    let current_gen = |id: &str, gens: &HashMap<String, u64>| -> u64 {
        gens.get(id).copied().unwrap_or_else(|| receipts.mark_gen(id))
    };
    let mut out = Vec::new();
    let mut aliases: AliasMap = HashMap::new();
    let mut provisional: HashMap<String, (usize, OpMeta, Option<String>)> = HashMap::new();
    let mut provisional_dups: Vec<(usize, usize)> = Vec::new();
    let mut staged_created: HashMap<usize, Option<String>> = HashMap::new();
    let mut reserved_ids: BTreeSet<String> = BTreeSet::new();
    let mut staged_adds: Vec<(usize, String, bool, u64)> = Vec::new();
    let mut staged_mark_ops: Vec<(usize, String, u64)> = Vec::new();
    let mut deferred_deletes: Vec<(usize, usize, Mark)> = Vec::new();
    let mut deferred_delete_open_id: Option<String> = None;
    let mut staged_archives: Vec<(usize, String, String)> = Vec::new();
    let mut staged_renders: Vec<(usize, String, u64)> = Vec::new();
    let mut staged_master: Option<usize> = None;
    let mut needs_flush = false;
    app.defer_mark_saves = true;
    for raw_op in &request.ops {
        if let Some(dup) = receipts.duplicate(raw_op) {
            let meta = receipts.lookup_meta(&raw_op.op_id);
            record_duplicate_add_alias(
                raw_op,
                dup.mark_id.as_deref(),
                meta.as_ref(),
                |id| current_gen(id, &in_batch_gens),
                &app.marks,
                &mut aliases,
            );
            out.push(dup);
            continue;
        }
        if let Some((first_idx, first_meta, prior_mid)) = provisional.get(&raw_op.op_id) {
            record_duplicate_add_alias(
                raw_op,
                prior_mid.as_deref(),
                Some(first_meta),
                |id| current_gen(id, &in_batch_gens),
                &app.marks,
                &mut aliases,
            );
            provisional_dups.push((out.len(), *first_idx));
            out.push(receipt(raw_op, "duplicate", prior_mid.as_deref(), None));
            continue;
        }
        if is_ambiguous_delete(raw_op, &aliases) {
            out.push(rejected(raw_op, raw_op.mark_id.as_deref(), "mark_changed"));
            continue;
        }
        let op = remap_op(raw_op, &aliases);
        if app.marks_unreadable {
            out.push(rejected(&op, op.mark_id.as_deref(), "marks_unreadable"));
            continue;
        }
        let out_idx = out.len();
        let mut stage = OpenStage {
            out_idx,
            reserved_ids: &mut reserved_ids,
            staged_adds: &mut staged_adds,
            staged_mark_ops: &mut staged_mark_ops,
            batch_start_numbers: &batch_start_numbers,
            deferred_deletes: &mut deferred_deletes,
            deferred_delete_open_id: &mut deferred_delete_open_id,
            staged_archives: &mut staged_archives,
            staged_renders: &mut staged_renders,
            staged_master: &mut staged_master,
        };
        let r = apply_open_op(
            app,
            &op,
            dir,
            max_dur,
            nyquist,
            master_busy,
            &mut batch_start_epochs,
            &mut stage,
        );
        if r.status == "applied" {
            let seq = in_batch_next_seq;
            in_batch_next_seq = in_batch_next_seq.saturating_add(1);
            let created = (raw_op.op_type == LinkOpType::AddMark).then(|| {
                app.marks
                    .iter()
                    .find(|m| Some(m.id.as_str()) == r.mark_id.as_deref())
                    .map(|m| m.created.clone())
            }).flatten();
            let mark_gen = r.mark_id.as_deref().map_or(0, |id| current_gen(id, &in_batch_gens));
            let op_meta = OpMeta {
                op_type: raw_op.op_type,
                prov_id: (raw_op.op_type == LinkOpType::AddMark).then(|| raw_op.mark_id.clone()).flatten(),
                created: created.clone(),
                mark_gen,
                seq,
            };
            staged_created.insert(out_idx, created);
            provisional.insert(raw_op.op_id.clone(), (out_idx, op_meta, r.mark_id.clone()));
            record_fresh_add_alias(raw_op, r.mark_id.as_deref(), seq, &app.marks, &mut aliases);
            if raw_op.op_type == LinkOpType::DeleteMark {
                if let Some(id) = r.mark_id.as_deref() {
                    let g = current_gen(id, &in_batch_gens);
                    in_batch_gens.insert(id.to_string(), g.saturating_add(1));
                }
            }
            match op.op_type {
                LinkOpType::TriggerMaster | LinkOpType::TriggerRender | LinkOpType::ArchiveCandidate => {}
                _ => needs_flush = true,
            }
        }
        out.push(r);
    }
    app.defer_mark_saves = false;
    let staged_final: HashMap<String, Mark> = app.marks.iter().map(|m| (m.id.clone(), m.clone())).collect();
    if needs_flush {
        if !app.write_marks() {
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
                mark_focused,
                band_solo,
                status,
                status_serial,
                session_dirty,
                scheduled_renders,
                render_again,
                render_after_stop,
                committed_renders,
                requested_renders,
                queued_archive_tokens,
                strength_baselines,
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
            app.mark_focused = mark_focused;
            app.band_solo = band_solo;
            app.status = status;
            app.status_serial = status_serial;
            app.session_dirty = session_dirty;
            app.scheduled_renders = scheduled_renders;
            app.render_again = render_again;
            app.render_after_stop = render_after_stop;
            app.committed_renders = committed_renders;
            app.requested_renders = requested_renders;
            app.queued_archive_tokens = queued_archive_tokens;
            app.strength_baselines = strength_baselines;
            app.reconcile_marks_from_disk();
            app.after_marks_changed();
            app.sync_deck_if_needed(deck);
            return Err(CoreError::io(f.path("marks.json"), std::io::Error::other("marks.json was not written: the phone's changes were taken back")));
        }
    } else if !staged_renders.is_empty() || staged_master.is_some() {
        if !app.write_marks() {
            let reason = if app.marks_unreadable { "marks_unreadable" } else { "save_failed" };
            for (out_idx, mid, _) in staged_renders.drain(..) {
                out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), reason);
            }
            if let Some(out_idx) = staged_master.take() {
                out[out_idx] = rejected(&request.ops[out_idx], None, reason);
            }
        }
    }
    for (out_idx, id, _was_new, epoch_at_add) in staged_adds {
        let missing_or_dup = !reserved_ids.contains(&id)
            && (app.mark(&id).is_none() || app.marks.iter().filter(|m| m.id == id).count() != 1);
        let content_lost = !reserved_ids.contains(&id)
            && !app
                .mark(&id)
                .zip(staged_final.get(&id))
                .is_some_and(|(cur, expected)| crate::app::marks::same_mark_content(cur, expected));
        if app.mark_external_epoch(&id) != epoch_at_add || missing_or_dup || content_lost {
            out[out_idx] = rejected(&request.ops[out_idx], Some(&id), "mark_changed");
        }
    }
    for (out_idx, id, epoch_before) in staged_mark_ops {
        let missing_or_dup = !reserved_ids.contains(&id)
            && (app.mark(&id).is_none() || app.marks.iter().filter(|m| m.id == id).count() != 1);
        let content_lost = !reserved_ids.contains(&id)
            && !app
                .mark(&id)
                .zip(staged_final.get(&id))
                .is_some_and(|(cur, expected)| crate::app::marks::same_mark_content(cur, expected));
        if app.mark_external_epoch(&id) != epoch_before || missing_or_dup || content_lost {
            out[out_idx] = rejected(&request.ops[out_idx], Some(&id), "mark_changed");
        }
    }
    if !deferred_deletes.is_empty() {
        let mut actual_deletes: Vec<(usize, Mark)> = Vec::new();
        for (out_idx, num, snap) in deferred_deletes {
            if app.marks.iter().any(|cur| cur.id == snap.id) {
                out[out_idx] = rejected(&request.ops[out_idx], Some(&snap.id), "mark_changed");
            } else {
                actual_deletes.push((num, snap));
            }
        }
        if !actual_deletes.is_empty() {
            app.finish_deleted_marks(actual_deletes, deferred_delete_open_id, deck);
            app.after_marks_changed();
            app.sync_deck_if_needed(deck);
        }
    }
    if !staged_archives.is_empty() {
        let cids: Vec<String> = staged_archives.iter().map(|(_, _, cid)| cid.clone()).collect();
        match app.try_archive_link_batch(&cids) {
            Ok(rejections) => {
                for (out_idx, mid, cid) in staged_archives {
                    if let Some(reason) = rejections.get(&cid) {
                        out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), reason);
                    }
                }
            }
            Err(reason) => {
                for (out_idx, mid, _) in staged_archives {
                    out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), reason);
                }
            }
        }
    }
    for (out_idx, mid, epoch_before) in staged_renders {
        if master_busy || staged_master.is_some() {
            out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), "busy");
        } else if app.mark(&mid).is_none() {
            out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), "mark_not_found");
        } else if app.mark_external_epoch(&mid) != epoch_before || app.marks.iter().filter(|m| m.id == mid).count() != 1 {
            out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), "mark_changed");
        } else if app.rendering_mark_id().is_some() {
            out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), "busy");
        } else {
            let m = app.mark(&mid).cloned().expect("checked above");
            if !app.cards(&m).iter().any(|c| c.is_active()) && app.card_candidate(&mid).is_none() {
                out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), "no_active_effects");
            } else {
                app.schedule_render(&mid);
            }
        }
    }
    let mut master_requested = false;
    if let Some(out_idx) = staged_master {
        if master_busy || app.has_pending_renders() {
            out[out_idx] = rejected(&request.ops[out_idx], None, "busy");
        } else {
            master_requested = true;
        }
    }
    for (dup_idx, first_idx) in provisional_dups {
        if out[first_idx].status != "applied" {
            out[dup_idx] = receipt(
                &request.ops[dup_idx],
                "rejected",
                out[first_idx].mark_id.as_deref(),
                out[first_idx].reason.as_deref(),
            );
        }
    }
    let mut applied_entries: Vec<AppliedReceipt> = Vec::new();
    for (out_idx, (raw_op, r)) in request.ops.iter().zip(out.iter()).enumerate() {
        if r.status == "applied" {
            applied_entries.push(AppliedReceipt {
                op_id: raw_op.op_id.clone(),
                mark_id: r.mark_id.clone(),
                op_type: raw_op.op_type,
                prov_id: (raw_op.op_type == LinkOpType::AddMark).then(|| raw_op.mark_id.clone()).flatten(),
                created: staged_created.remove(&out_idx).flatten(),
            });
        }
    }
    let applied_count = applied_entries.len();
    if applied_count > 0 {
        persist_receipts_locked(dir, &request.client_id, &applied_entries)
            .map_err(|e| write_failed(&f, RECEIPTS, e))?;
    }
    Ok(OpenOutcome { response: LinkOpBatchResponse { receipts: out, revision: revision(app), extra: Extra::new() }, master_requested, applied: applied_count })
}

struct OpenStage<'a> {
    out_idx: usize,
    reserved_ids: &'a mut BTreeSet<String>,
    staged_adds: &'a mut Vec<(usize, String, bool, u64)>,
    staged_mark_ops: &'a mut Vec<(usize, String, u64)>,
    batch_start_numbers: &'a HashMap<String, usize>,
    deferred_deletes: &'a mut Vec<(usize, usize, Mark)>,
    deferred_delete_open_id: &'a mut Option<String>,
    staged_archives: &'a mut Vec<(usize, String, String)>,
    staged_renders: &'a mut Vec<(usize, String, u64)>,
    staged_master: &'a mut Option<usize>,
}

/// `addMarkFromMobile`: the same spot marked again is the marker already there.
fn add_mark_from_mobile(app: &mut SongApp, m: Mark) -> (String, bool) {
    if let Some(same) = app.marks.iter().find(|x| is_same_spot(x, &m)) {
        return (same.id.clone(), false);
    }
    let id = m.id.clone();
    let d = app.describe(&m);
    app.marks.push(m);
    app.marks.sort_by(|a, b| a.start.total_cmp(&b.start));
    app.save_marks();
    app.after_marks_changed();
    app.say(Text::with("iPhone에서 마커 추가됨: %@", vec![Arg::Text(d)]));
    (id, true)
}

fn apply_open_op(
    app: &mut SongApp,
    op: &LinkOp,
    dir: &Path,
    max_dur: f64,
    nyquist: f64,
    master_busy: bool,
    batch_start_epochs: &mut HashMap<String, u64>,
    stage: &mut OpenStage<'_>,
) -> LinkOpReceipt {
    let id = op.mark_id.clone().filter(|id| app.mark(id).is_some());
    let not_found = || rejected(op, op.mark_id.as_deref(), "mark_not_found");
    match op.op_type {
        LinkOpType::AddMark => {
            let (lo, hi) = match span_of(op, max_dur) {
                Ok(span) => span,
                Err(why) => return rejected(op, None, why),
            };
            let Ok(band) = validated_band(op.fmin, op.fmax, nyquist) else { return rejected(op, None, "invalid_band") };
            let mut m = new_mark(op, &app.marks, stage.reserved_ids, lo, hi, op.kind.unwrap_or(app.last_kind));
            m.anchor = app.anchor_for(lo);
            m.fmin = band.map(|b| b.0);
            m.fmax = band.map(|b| b.1);
            let (saved, was_new) = add_mark_from_mobile(app, m);
            let epoch_at_add = app.mark_external_epoch(&saved);
            batch_start_epochs.entry(saved.clone()).or_insert(epoch_at_add);
            stage.staged_adds.push((stage.out_idx, saved.clone(), was_new, epoch_at_add));
            applied(op, Some(&saved))
        }
        LinkOpType::UpdateMark => {
            let Some(id) = id else { return not_found() };
            if op.clear_band != Some(true) && validated_band(op.fmin, op.fmax, nyquist).is_err() {
                return rejected(op, Some(&id), "invalid_band");
            }
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            app.update_mark(&id, |m| update_fields(m, op, max_dur));
            stage.staged_mark_ops.push((stage.out_idx, id.clone(), epoch_before));
            applied(op, Some(&id))
        }
        LinkOpType::DeleteMark => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            let Some(pos) = app.marks.iter().position(|m| m.id == id) else {
                return not_found();
            };
            if app.selected_mark_id.as_deref() == Some(id.as_str()) {
                *stage.deferred_delete_open_id = Some(id.clone());
            }
            let snap = app.marks.remove(pos);
            let orig_num = stage.batch_start_numbers.get(&id).copied().unwrap_or_else(|| {
                let mut rank = pos + 1;
                for &(_, prev_rank, _) in stage.deferred_deletes.iter() {
                    if prev_rank <= rank {
                        rank += 1;
                    }
                }
                rank
            });
            app.marks_dirty = true;
            app.session_dirty = true;
            stage.reserved_ids.insert(id.clone());
            stage.deferred_deletes.push((stage.out_idx, orig_num, snap));
            applied(op, Some(&id))
        }
        LinkOpType::ChooseCandidate => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            if op.keep_original == Some(true) {
                app.choose(None, Some(&id));
                stage.staged_mark_ops.push((stage.out_idx, id.clone(), epoch_before));
                return applied(op, Some(&id));
            }
            let fits = op.candidate_id.as_deref().and_then(|cid| app.candidates.iter().find(|c| c.id == cid && c.mark_id.as_deref() == Some(id.as_str())));
            let files = ProjectFiles::new(dir);
            match fits.filter(|c| files.path(&c.file).exists()) {
                // the phone heard another version of this fix (made again since): it has to listen again
                Some(c) if !candidate_version_matches(op, c, &files) => rejected(op, Some(&id), "candidate_version_changed"),
                Some(c) => {
                    let cid = c.id.clone();
                    app.choose(Some(&cid), Some(&id));
                    stage.staged_mark_ops.push((stage.out_idx, id.clone(), epoch_before));
                    applied(op, Some(&id))
                }
                None => rejected(op, Some(&id), "candidate_not_found"),
            }
        }
        LinkOpType::ReopenMark => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            app.clear_choice(&id);
            stage.staged_mark_ops.push((stage.out_idx, id.clone(), epoch_before));
            applied(op, Some(&id))
        }
        LinkOpType::ArchiveCandidate => {
            let Some(id) = id else { return not_found() };
            if app.marks_unreadable {
                return rejected(op, Some(&id), "marks_unreadable");
            }
            if app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            let Some(cid) = op.candidate_id.clone().filter(|cid| app.candidates.iter().any(|c| &c.id == cid && c.mark_id.as_deref() == Some(id.as_str()))) else {
                return rejected(op, Some(&id), "candidate_not_found");
            };
            if app.marks.iter().any(|m| m.chosen_candidate_id.as_deref() == Some(cid.as_str())) {
                return rejected(op, Some(&id), "candidate_chosen");
            }
            stage.staged_archives.push((stage.out_idx, id.clone(), cid));
            applied(op, Some(&id))
        }
        LinkOpType::RequestAI => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            if op.requested == Some(false) {
                app.cancel_request(&id);
            } else {
                app.request(&id);
            }
            stage.staged_mark_ops.push((stage.out_idx, id.clone(), epoch_before));
            applied(op, Some(&id))
        }
        LinkOpType::TriggerRender => {
            let Some(id) = id else { return not_found() };
            let epoch_before = batch_start_epochs.get(&id).copied().unwrap_or(0);
            if app.marks_unreadable {
                return rejected(op, Some(&id), "marks_unreadable");
            }
            if app.mark_external_epoch(&id) != epoch_before || app.marks.iter().filter(|m| m.id == id).count() != 1 {
                return rejected(op, Some(&id), "mark_changed");
            }
            if master_busy || stage.staged_master.is_some() || app.rendering_mark_id().is_some() {
                return rejected(op, Some(&id), "busy");
            }
            let m = app.mark(&id).cloned().expect("checked above");
            if !app.cards(&m).iter().any(|c| c.is_active()) && app.card_candidate(&id).is_none() {
                return rejected(op, Some(&id), "no_active_effects");
            }
            stage.staged_renders.push((stage.out_idx, id.clone(), epoch_before));
            applied(op, Some(&id))
        }
        LinkOpType::TriggerMaster => {
            if master_busy || stage.staged_master.is_some() || app.has_pending_renders() || !stage.staged_renders.is_empty() {
                return rejected(op, None, "busy");
            }
            *stage.staged_master = Some(stage.out_idx);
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
        // Ensure .app-write.lock and .link-batch.lock exist before making directory read-only.
        assert!(app.write_marks());
        std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(root.join(".link-batch.lock")).unwrap();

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

    #[cfg(unix)]
    #[test]
    fn failed_link_delete_preserves_looping_and_queued_render() {
        use std::os::unix::fs::PermissionsExt;
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-failed-del-render");
        let root = temp.path().join("song");
        let f = write_link_project(
            &root,
            vec![make_link_test_mark("a", 0.1, 0.2, ""), make_link_test_mark("b", 0.5, 0.6, "")],
        );
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        let on = crate::app::marks::CardChange { on: Some(true), amount: Some(0.5), ..Default::default() };
        app.set_card("a", crate::model::CardKind::Denoise, &on, true);
        app.set_card("b", crate::model::CardKind::Denoise, &on, true);
        assert_eq!(app.take_engine_requests().len(), 1);
        app.select_mark(Some("b"), &mut deck);
        app.set_looping(true, &mut deck);
        assert!(deck.looping());

        let orig_mode = std::fs::metadata(&root).unwrap().permissions().mode();
        std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(root.join(".link-batch.lock")).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o555)).unwrap();
        let del_req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "del-b-fail", "type": "delete_mark", "mark_id": "b"}]
        }))
        .unwrap();
        let res = apply_open(&mut app, &mut deck, &root, &del_req, false);
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(orig_mode)).unwrap();
        assert!(res.is_err());
        assert!(app.mark("b").is_some());
        assert!(!app.marks_dirty);
        assert!(deck.looping());
        assert_eq!(app.selected_mark_id(), Some("b"));
        assert!(f.read::<MarksFile>("marks.json").unwrap().marks.iter().any(|m| m.id == "b"));

        app.render_finished("a", true, "ok", &mut deck);
        let next = app.take_engine_requests();
        assert_eq!(next.len(), 1);
        assert!(matches!(&next[0], crate::app::EngineRequest::Render { mark_id, .. } if mark_id == "b"));
    }

    #[test]
    fn link_archive_validates_authoritative_marks_and_stages_mixed_batches() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-archive-stage");
        let root = temp.path().join("song");
        let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        std::fs::create_dir_all(root.join("candidates")).unwrap();
        std::fs::write(root.join("candidates/ca.wav"), b"wav").unwrap();
        let mut fc = ProjectFiles::new(&root);
        fc.write(
            "candidates.json",
            &serde_json::json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":"a","file":"candidates/ca.wav","label":"Fix","created":iso::now()}]}),
        )
        .unwrap();
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        assert!(app.write_marks());

        // (a) External choose before polling rejects ArchiveCandidate without touching app.json.
        let mut chosen_disk: MarksFile = f.read("marks.json").unwrap();
        chosen_disk.marks[0].status = "resolved".into();
        chosen_disk.marks[0].chosen_candidate_id = Some("ca".into());
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&chosen_disk).unwrap()).unwrap();
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "arch-chosen", "type": "archive_candidate", "mark_id": "a", "candidate_id": "ca"}]
        }))
        .unwrap();
        let res = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
        assert_eq!(res.response.receipts[0].status, "rejected");
        assert_eq!(res.response.receipts[0].reason.as_deref(), Some("candidate_chosen"));
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:arch-chosen"));
        assert!(archived_in(&root).is_empty());

        // (b) Malformed marks.json rejects ArchiveCandidate without writing app.json.
        let root2 = temp.path().join("song-corrupt");
        write_link_project(&root2, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        std::fs::create_dir_all(root2.join("candidates")).unwrap();
        std::fs::write(root2.join("candidates/ca.wav"), b"wav").unwrap();
        ProjectFiles::new(&root2)
            .write(
                "candidates.json",
                &serde_json::json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":"a","file":"candidates/ca.wav","label":"Fix","created":iso::now()}]}),
            )
            .unwrap();
        let mut app2 = SongApp::new();
        let mut deck2 = crate::app::test_support::deck();
        app2.open(&root2, &mut deck2).unwrap();
        std::fs::write(root2.join("marks.json"), b"{broken").unwrap();
        let res2 = apply_open(&mut app2, &mut deck2, &root2, &req, false).unwrap();
        assert_eq!(res2.response.receipts[0].status, "rejected");
        assert_eq!(res2.response.receipts[0].reason.as_deref(), Some("marks_unreadable"));
        assert!(archived_in(&root2).is_empty());

        // (c) Mixed batch [ArchiveCandidate, UpdateMark] under blocked marks write leaves app.json untouched.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let root3 = temp.path().join("song-mixed-ro");
            write_link_project(&root3, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
            std::fs::create_dir_all(root3.join("candidates")).unwrap();
            std::fs::write(root3.join("candidates/ca.wav"), b"wav").unwrap();
            ProjectFiles::new(&root3)
                .write(
                    "candidates.json",
                    &serde_json::json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":"a","file":"candidates/ca.wav","label":"Fix","created":iso::now()}]}),
                )
                .unwrap();
            let mut app3 = SongApp::new();
            let mut deck3 = crate::app::test_support::deck();
            app3.open(&root3, &mut deck3).unwrap();
            assert!(app3.write_marks());
            let orig_mode = std::fs::metadata(&root3).unwrap().permissions().mode();
            std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(root3.join(".link-batch.lock")).unwrap();
            std::fs::set_permissions(&root3, std::fs::Permissions::from_mode(0o555)).unwrap();
            let mixed: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
                "client_id": "phone",
                "ops": [
                    {"op_id": "mix-arch", "type": "archive_candidate", "mark_id": "a", "candidate_id": "ca"},
                    {"op_id": "mix-upd", "type": "update_mark", "mark_id": "a", "note": "phone"}
                ]
            }))
            .unwrap();
            let res3 = apply_open(&mut app3, &mut deck3, &root3, &mixed, false);
            std::fs::set_permissions(&root3, std::fs::Permissions::from_mode(orig_mode)).unwrap();
            assert!(res3.is_err());
            assert!(archived_in(&root3).is_empty());
        }

        // (d) Already-archived candidate with a pending unarchive retry: explicit Link archive bumps token,
        // retires the retry before trailing retries run, and keeps the candidate archived.
        let root4 = temp.path().join("song-idempotent-archive");
        write_link_project(&root4, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        std::fs::create_dir_all(root4.join("candidates")).unwrap();
        std::fs::write(root4.join("candidates/ca.wav"), b"wav").unwrap();
        ProjectFiles::new(&root4)
            .write(
                "candidates.json",
                &serde_json::json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":"a","file":"candidates/ca.wav","label":"Fix","created":iso::now()}]}),
            )
            .unwrap();
        std::fs::write(
            root4.join("app.json"),
            br#"{"schema_version":1,"lyrics_offset":0.0,"archived_candidates":["ca"],"archive_tokens":{"ca":"old-tok"}}"#,
        )
        .unwrap();
        let mut app4 = SongApp::new();
        let mut deck4 = crate::app::test_support::deck();
        app4.open(&root4, &mut deck4).unwrap();
        app4.pending_unarchive.insert("ca".into(), Some("old-tok".into()));
        let req4: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "arch-idemp", "type": "archive_candidate", "mark_id": "a", "candidate_id": "ca"}]
        }))
        .unwrap();
        let res4 = apply_open(&mut app4, &mut deck4, &root4, &req4, false).unwrap();
        assert_eq!(res4.response.receipts[0].status, "applied");
        assert!(!app4.pending_unarchive.contains_key("ca"));
        assert!(archived_in(&root4).contains("ca"));
        let disk4: AppSettingsFile = ProjectFiles::new(&root4).read("app.json").unwrap();
        let tok4 = crate::app::file_tx::archive_token_of(&disk4, "ca");
        assert!(tok4.is_some() && tok4.as_deref() != Some("old-tok"), "expected fresh archive token: {tok4:?}");
    }

    #[test]
    fn link_trigger_render_rejects_externally_deleted_or_modified_mark() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-trigger-render");
        let root = temp.path().join("song-del");
        let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        let on = crate::app::marks::CardChange { on: Some(true), amount: Some(0.5), ..Default::default() };
        app.set_card("a", crate::model::CardKind::Denoise, &on, false);
        assert!(app.write_marks());

        // Externally delete A before polling -> TriggerRender rejects mark_not_found without receipt or render.
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&MarksFile::new(vec![])).unwrap()).unwrap();
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "trig-del", "type": "trigger_render", "mark_id": "a"}]
        }))
        .unwrap();
        let res = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
        assert_eq!(res.response.receipts[0].status, "rejected");
        assert_eq!(res.response.receipts[0].reason.as_deref(), Some("mark_not_found"));
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:trig-del"));
        assert!(!app.has_pending_renders());
        assert!(app.take_engine_requests().is_empty());

        // Externally modify A before polling -> TriggerRender rejects mark_changed without receipt or render.
        let root2 = temp.path().join("song-mod");
        let f2 = write_link_project(&root2, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        let mut app2 = SongApp::new();
        let mut deck2 = crate::app::test_support::deck();
        app2.open(&root2, &mut deck2).unwrap();
        app2.set_card("a", crate::model::CardKind::Denoise, &on, false);
        assert!(app2.write_marks());
        let mut disk2: MarksFile = f2.read("marks.json").unwrap();
        disk2.marks[0].note = "external".into();
        std::fs::write(root2.join("marks.json"), serde_json::to_vec(&disk2).unwrap()).unwrap();
        let req2: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "trig-mod", "type": "trigger_render", "mark_id": "a"}]
        }))
        .unwrap();
        let res2 = apply_open(&mut app2, &mut deck2, &root2, &req2, false).unwrap();
        assert_eq!(res2.response.receipts[0].status, "rejected");
        assert_eq!(res2.response.receipts[0].reason.as_deref(), Some("mark_changed"));
        assert!(!read_receipts(&f2).unwrap().applied_ops.contains_key("phone:trig-mod"));
        assert!(!app2.has_pending_renders());
        assert!(app2.take_engine_requests().is_empty());
    }

    #[test]
    fn open_link_batch_deduplicates_same_batch_op_ids() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-same-batch-dup");
        let root = temp.path().join("song-upd");
        let f = write_link_project(
            &root,
            vec![
                make_link_test_mark("a", 0.1, 0.2, "orig"),
                make_link_test_mark("b", 0.5, 0.6, ""),
                make_link_test_mark("c", 1.0, 1.1, ""),
            ],
        );
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };

        // [x:update A=first, y:update A=second, x:update A=first] -> second wins, replay is duplicate.
        let r1 = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "x", "type": "update_mark", "mark_id": "a", "note": "first"}),
                serde_json::json!({"op_id": "y", "type": "update_mark", "mark_id": "a", "note": "second"}),
                serde_json::json!({"op_id": "x", "type": "update_mark", "mark_id": "a", "note": "first"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(r1.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied", "duplicate"]);
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks.iter().find(|m| m.id == "a").unwrap().note, "second");
        let rc1 = read_receipts(&f).unwrap();
        assert_eq!(rc1.applied_ops.get("phone:x").map(String::as_str), Some("a"));
        assert_eq!(rc1.applied_ops.get("phone:y").map(String::as_str), Some("a"));

        // [d:delete A, d:delete B] -> only A deleted, second d is duplicate with mark_id=A.
        let r2 = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "d", "type": "delete_mark", "mark_id": "a"}),
                serde_json::json!({"op_id": "d", "type": "delete_mark", "mark_id": "b"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(r2.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "duplicate"]);
        assert_eq!(r2.response.receipts.iter().map(|r| r.mark_id.as_deref()).collect::<Vec<_>>(), [Some("a"), Some("a")]);
        let ids2: Vec<String> = f.read::<MarksFile>("marks.json").unwrap().marks.into_iter().map(|m| m.id).collect();
        assert_eq!(ids2, vec!["b", "c"]);
        assert_eq!(read_receipts(&f).unwrap().applied_ops.get("phone:d").map(String::as_str), Some("a"));

        // [d2:delete B, d2:delete B] -> applied, duplicate.
        let r3 = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "d2", "type": "delete_mark", "mark_id": "b"}),
                serde_json::json!({"op_id": "d2", "type": "delete_mark", "mark_id": "b"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(r3.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "duplicate"]);
        assert_eq!(r3.response.receipts[1].mark_id.as_deref(), Some("b"));

        // Post-flush downgrade mirror: [rx:trigger_render C, uy:update C kind=other, rx:trigger_render C].
        let r4 = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "rx", "type": "trigger_render", "mark_id": "c"}),
                serde_json::json!({"op_id": "uy", "type": "update_mark", "mark_id": "c", "kind": "other"}),
                serde_json::json!({"op_id": "rx", "type": "trigger_render", "mark_id": "c"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(r4.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["rejected", "applied", "rejected"]);
        assert_eq!(r4.response.receipts[0].reason.as_deref(), Some("no_active_effects"));
        assert_eq!(r4.response.receipts[2].reason.as_deref(), Some("no_active_effects"));
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:rx"));
    }

    #[test]
    fn open_link_mixed_delete_and_update_publishes_once_and_rolls_back_cleanly() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-mixed-single-publish");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let root = temp.path().join("song-ro");
            let f = write_link_project(
                &root,
                vec![
                    make_link_test_mark("a", 0.1, 0.2, "keep"),
                    make_link_test_mark("b", 0.5, 0.6, ""),
                    make_link_test_mark("c", 1.0, 1.1, ""),
                ],
            );
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            app.open(&root, &mut deck).unwrap();
            assert!(app.write_marks());

            let orig_mode = std::fs::metadata(&root).unwrap().permissions().mode();
            std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(root.join(".link-batch.lock")).unwrap();
            std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o555)).unwrap();
            let err = apply_open(
                &mut app,
                &mut deck,
                &root,
                &mk_req(vec![
                    serde_json::json!({"op_id": "del-a", "type": "delete_mark", "mark_id": "a"}),
                    serde_json::json!({"op_id": "upd-b", "type": "update_mark", "mark_id": "b", "note": "ph-one"}),
                ]),
                false,
            );
            std::fs::set_permissions(&root, std::fs::Permissions::from_mode(orig_mode)).unwrap();
            assert!(err.is_err());
            let disk = f.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(disk.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "b", "c"]);
            assert_eq!(disk.marks.iter().find(|m| m.id == "b").unwrap().note, "");
            assert!(app.mark("a").is_some());
            assert!(!app.marks_dirty);
            assert!(read_receipts(&f).unwrap().applied_ops.is_empty());
        }

        // Cross-platform success path: delete A + update B publish together and Undo restores A.
        let root_ok = temp.path().join("song-ok");
        let f_ok = write_link_project(
            &root_ok,
            vec![
                make_link_test_mark("a", 0.1, 0.2, "keep"),
                make_link_test_mark("b", 0.5, 0.6, ""),
                make_link_test_mark("c", 1.0, 1.1, ""),
            ],
        );
        let mut app_ok = SongApp::new();
        let mut deck_ok = crate::app::test_support::deck();
        app_ok.open(&root_ok, &mut deck_ok).unwrap();
        let res = apply_open(
            &mut app_ok,
            &mut deck_ok,
            &root_ok,
            &mk_req(vec![
                serde_json::json!({"op_id": "del-a", "type": "delete_mark", "mark_id": "a"}),
                serde_json::json!({"op_id": "upd-b", "type": "update_mark", "mark_id": "b", "note": "ph-one"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(res.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
        let disk_ok = f_ok.read::<MarksFile>("marks.json").unwrap();
        assert_eq!(disk_ok.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["b", "c"]);
        assert_eq!(disk_ok.marks.iter().find(|m| m.id == "b").unwrap().note, "ph-one");
        let rc = read_receipts(&f_ok).unwrap();
        assert!(rc.applied_ops.contains_key("phone:del-a") && rc.applied_ops.contains_key("phone:upd-b"));
        assert!(app_ok.undo_step(&mut deck_ok));
        assert_eq!(app_ok.mark("a").unwrap().note, "keep");
        assert_eq!(app_ok.mark("b").unwrap().note, "ph-one");
    }

    #[test]
    fn open_link_delete_then_add_same_id_reserves_id_and_protects_replacement() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-reserve-deleted-id");
        let root = temp.path().join("song");
        let f = write_link_project(
            &root,
            vec![
                make_link_test_mark("a", 0.1, 0.2, "save me"),
                make_link_test_mark("b", 0.5, 0.6, ""),
                make_link_test_mark("c", 1.0, 1.1, ""),
            ],
        );
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };

        let res = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "x", "type": "delete_mark", "mark_id": "a"}),
                serde_json::json!({"op_id": "z", "type": "add_mark", "mark_id": "a", "start": 1.6, "end": 1.7, "note": "replacement"}),
                serde_json::json!({"op_id": "w", "type": "update_mark", "mark_id": "a", "note": "edited-replacement"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(res.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied", "applied"]);
        let fresh_id = res.response.receipts[1].mark_id.as_deref().unwrap().to_string();
        assert_ne!(fresh_id, "a");
        assert_eq!(res.response.receipts[2].mark_id.as_deref(), Some(fresh_id.as_str()));
        let disk = f.read::<MarksFile>("marks.json").unwrap();
        assert!(disk.marks.iter().all(|m| m.id != "a"));
        assert_eq!(disk.marks.iter().find(|m| m.id == fresh_id).unwrap().note, "edited-replacement");
        let rc = read_receipts(&f).unwrap();
        assert_eq!(rc.applied_ops.get("phone:x").map(String::as_str), Some("a"));
        assert_eq!(rc.applied_ops.get("phone:z").map(String::as_str), Some(fresh_id.as_str()));
        assert_eq!(rc.applied_ops.get("phone:w").map(String::as_str), Some(fresh_id.as_str()));

        // Resending x must return duplicate and keep the replacement mark untouched.
        let retry = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![serde_json::json!({"op_id": "x", "type": "delete_mark", "mark_id": "a"})]),
            false,
        )
        .unwrap();
        assert_eq!(retry.response.receipts[0].status, "duplicate");
        assert_eq!(retry.response.receipts[0].mark_id.as_deref(), Some("a"));
        let disk_after = f.read::<MarksFile>("marks.json").unwrap();
        assert_eq!(disk_after.marks.iter().find(|m| m.id == fresh_id).unwrap().note, "edited-replacement");
    }

    #[test]
    fn open_link_trigger_render_revalidates_final_effects_after_later_edit() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-final-render-effects");
        let root = temp.path().join("song");
        let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };

        let res = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "r1", "type": "trigger_render", "mark_id": "a"}),
                serde_json::json!({"op_id": "u1", "type": "update_mark", "mark_id": "a", "kind": "other"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(res.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["rejected", "applied"]);
        assert_eq!(res.response.receipts[0].reason.as_deref(), Some("no_active_effects"));
        assert!(!app.has_pending_renders());
        assert!(app.take_engine_requests().is_empty());
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:r1"));

        // Switching kind back to noise allows retrying the same r1 op_id.
        let retry = apply_open(
            &mut app,
            &mut deck,
            &root,
            &mk_req(vec![
                serde_json::json!({"op_id": "u2", "type": "update_mark", "mark_id": "a", "kind": "noise"}),
                serde_json::json!({"op_id": "r1", "type": "trigger_render", "mark_id": "a"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(retry.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
        assert_eq!(app.take_engine_requests().len(), 1);
    }

    #[test]
    fn open_link_master_and_render_are_mutually_exclusive_in_both_orders() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-master-render-mutex");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };

        // Order 1: master then render.
        let root1 = temp.path().join("song-1");
        let f1 = write_link_project(&root1, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        let mut app1 = SongApp::new();
        let mut deck1 = crate::app::test_support::deck();
        app1.open(&root1, &mut deck1).unwrap();
        let r1 = apply_open(
            &mut app1,
            &mut deck1,
            &root1,
            &mk_req(vec![
                serde_json::json!({"op_id": "m1", "type": "trigger_master"}),
                serde_json::json!({"op_id": "r1", "type": "trigger_render", "mark_id": "a"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(r1.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "rejected"]);
        assert_eq!(r1.response.receipts[1].reason.as_deref(), Some("busy"));
        assert!(r1.master_requested);
        assert!(!app1.has_pending_renders());
        assert!(app1.take_engine_requests().is_empty());
        let rc1 = read_receipts(&f1).unwrap();
        assert!(rc1.applied_ops.contains_key("phone:m1"));
        assert!(!rc1.applied_ops.contains_key("phone:r1"));

        // Order 2: render then master.
        let root2 = temp.path().join("song-2");
        let f2 = write_link_project(&root2, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        let mut app2 = SongApp::new();
        let mut deck2 = crate::app::test_support::deck();
        app2.open(&root2, &mut deck2).unwrap();
        let r2 = apply_open(
            &mut app2,
            &mut deck2,
            &root2,
            &mk_req(vec![
                serde_json::json!({"op_id": "r2", "type": "trigger_render", "mark_id": "a"}),
                serde_json::json!({"op_id": "m2", "type": "trigger_master"}),
            ]),
            false,
        )
        .unwrap();
        assert_eq!(r2.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "rejected"]);
        assert_eq!(r2.response.receipts[1].reason.as_deref(), Some("busy"));
        assert!(!r2.master_requested);
        assert_eq!(app2.take_engine_requests().len(), 1);
        let rc2 = read_receipts(&f2).unwrap();
        assert!(rc2.applied_ops.contains_key("phone:r2"));
        assert!(!rc2.applied_ops.contains_key("phone:m2"));
    }

    #[test]
    fn closed_link_rearchive_rotates_archive_token() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-closed-rearchive-tok");
        let root = temp.path().join("song");
        let mut f = write_link_project(&root, vec![make_link_test_mark("m1", 1.0, 2.0, "")]);
        std::fs::create_dir_all(root.join("candidates")).unwrap();
        std::fs::write(root.join("candidates/c1.wav"), b"wav").unwrap();
        f.write(
            "candidates.json",
            &serde_json::json!({"schema_version":1,"candidates":[{"id":"c1","mark_id":"m1","file":"candidates/c1.wav","label":"Fix","created":iso::now()}]}),
        )
        .unwrap();
        std::fs::write(
            root.join("app.json"),
            br#"{"schema_version":1,"lyrics_offset":0.0,"archived_candidates":["c1"],"archive_tokens":{"c1":"old-tok"}}"#,
        )
        .unwrap();
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "arch-re", "type": "archive_candidate", "mark_id": "m1", "candidate_id": "c1"}]
        }))
        .unwrap();
        let res = apply_closed(&root, &req).unwrap().unwrap();
        assert_eq!(res.receipts[0].status, "applied");
        assert!(archived_in(&root).contains("c1"));
        let disk: AppSettingsFile = f.read("app.json").unwrap();
        let tok = crate::app::file_tx::archive_token_of(&disk, "c1");
        assert!(tok.is_some() && tok.as_deref() != Some("old-tok"), "expected fresh token: {tok:?}");
    }

    #[test]
    fn open_link_add_mark_rejects_when_concurrent_disk_change_supersedes_it() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-add-race");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        for variant in ["spot", "id", "pre-existing", "deleted", "add-replay", "duplicate"] {
            let root = temp.path().join(format!("song-{variant}"));
            let f = write_link_project(
                &root,
                vec![
                    make_link_test_mark("a", 0.1, 0.2, "keep me"),
                    make_link_test_mark("b", 0.5, 0.6, ""),
                    make_link_test_mark("c", 1.0, 1.1, ""),
                ],
            );
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            app.open(&root, &mut deck).unwrap();
            assert!(app.write_marks());

            let lock_path = root.join(".app-write.lock");
            let marks_path = root.join("marks.json");
            let (locked_tx, locked_rx) = std::sync::mpsc::channel();
            let variant_owned = variant.to_string();
            let writer = std::thread::spawn(move || {
                let lock = std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(&lock_path).unwrap();
                lock.lock().unwrap();
                locked_tx.send(()).unwrap();
                std::thread::sleep(std::time::Duration::from_millis(120));
                let mut disk: MarksFile = serde_json::from_slice(&std::fs::read(&marks_path).unwrap()).unwrap();
                match variant_owned.as_str() {
                    "spot" | "add-replay" => disk.marks.push(make_link_test_mark("e", 1.6, 1.7, "external same spot")),
                    "id" => disk.marks.push(make_link_test_mark("d", 1.45, 1.55, "external other spot")),
                    "pre-existing" => {
                        let b = disk.marks.iter_mut().find(|m| m.id == "b").unwrap();
                        b.start = 0.65;
                        b.end = 0.75;
                    }
                    "deleted" => disk.marks.retain(|m| m.id != "b"),
                    "duplicate" => {
                        disk.marks.push(make_link_test_mark("d", 1.28, 1.38, ""));
                        disk.marks.push(make_link_test_mark("d", 1.43, 1.53, ""));
                    }
                    _ => unreachable!(),
                }
                std::fs::write(&marks_path, serde_json::to_vec(&disk).unwrap()).unwrap();
                drop(lock);
            });

            locked_rx.recv().unwrap();
            let ops = match variant {
                "pre-existing" | "deleted" => vec![serde_json::json!({"op_id": "j", "type": "add_mark", "mark_id": "d", "start": 0.50, "end": 0.60})],
                "add-replay" => vec![
                    serde_json::json!({"op_id": "j", "type": "add_mark", "mark_id": "d", "start": 1.60, "end": 1.70}),
                    serde_json::json!({"op_id": "k", "type": "update_mark", "mark_id": "d", "note": "phone text"}),
                ],
                _ => vec![serde_json::json!({"op_id": "j", "type": "add_mark", "mark_id": "d", "start": 1.60, "end": 1.70})],
            };
            let res = apply_open(&mut app, &mut deck, &root, &mk_req(ops), false).unwrap();
            writer.join().unwrap();

            assert_eq!(res.response.receipts[0].status, "rejected", "{variant}: {:?}", res.response.receipts);
            assert_eq!(res.response.receipts[0].reason.as_deref(), Some("mark_changed"), "{variant}: {:?}", res.response.receipts);
            if variant == "add-replay" {
                assert_eq!(res.response.receipts[1].status, "rejected", "{variant}: {:?}", res.response.receipts);
                assert_eq!(res.response.receipts[1].reason.as_deref(), Some("mark_changed"), "{variant}: {:?}", res.response.receipts);
            }
            let rc = read_receipts(&f).unwrap();
            assert!(!rc.applied_ops.contains_key("phone:j"), "{variant}: {rc:?}");
            assert!(!rc.applied_ops.contains_key("phone:k"), "{variant}: {rc:?}");
        }
    }

    #[test]
    fn link_id_remap_never_hijacks_existing_marks_or_retains_stale_aliases() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-safe-remap");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        for closed in [false, true] {
            for variant in ["clash", "persisted", "equivalent-add", "new-alias", "repeat-add"] {
                let root = temp.path().join(format!("song-{closed}-{variant}"));
                let f = write_link_project(
                    &root,
                    vec![
                        make_link_test_mark("a", 0.1, 0.2, "keep me"),
                        make_link_test_mark("b", 0.5, 0.6, ""),
                        make_link_test_mark("c", 1.0, 1.1, ""),
                    ],
                );
                let mut app = SongApp::new();
                let mut deck = crate::app::test_support::deck();
                if !closed {
                    app.open(&root, &mut deck).unwrap();
                }
                let run = |app: &mut SongApp, deck: &mut dyn Deck, ops: Vec<serde_json::Value>| -> LinkOpBatchResponse {
                    if closed {
                        apply_closed(&root, &mk_req(ops)).unwrap().unwrap()
                    } else {
                        apply_open(app, deck, &root, &mk_req(ops), false).unwrap().response
                    }
                };
                match variant {
                    "clash" => {
                        let r = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "update_mark", "mark_id": "a", "note": "updated A"}),
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "b", "start": 1.6, "end": 1.7}),
                                serde_json::json!({"op_id": "y", "type": "delete_mark", "mark_id": "b"}),
                            ],
                        );
                        assert_eq!(r.receipts.iter().map(|x| x.status.as_str()).collect::<Vec<_>>(), ["applied", "duplicate", "applied"]);
                        let disk = f.read::<MarksFile>("marks.json").unwrap();
                        assert_eq!(disk.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "c"]);
                        assert_eq!(disk.marks[0].note, "updated A");
                    }
                    "persisted" => {
                        let _ = run(
                            &mut app,
                            &mut deck,
                            vec![serde_json::json!({"op_id": "x", "type": "update_mark", "mark_id": "a", "note": "updated A"})],
                        );
                        let r = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "b", "start": 1.6, "end": 1.7}),
                                serde_json::json!({"op_id": "y", "type": "delete_mark", "mark_id": "b"}),
                            ],
                        );
                        assert_eq!(r.receipts.iter().map(|x| x.status.as_str()).collect::<Vec<_>>(), ["duplicate", "applied"]);
                        let disk = f.read::<MarksFile>("marks.json").unwrap();
                        assert_eq!(disk.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "c"]);
                        assert_eq!(disk.marks[0].note, "updated A");
                    }
                    "equivalent-add" => {
                        let r = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "a", "start": 0.5, "end": 0.6}),
                                serde_json::json!({"op_id": "z", "type": "add_mark", "mark_id": "a", "start": 1.6, "end": 1.7, "note": "replacement"}),
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "a", "start": 0.5, "end": 0.6}),
                                serde_json::json!({"op_id": "y", "type": "delete_mark", "mark_id": "a"}),
                            ],
                        );
                        let fresh = r.receipts[1].mark_id.as_deref().unwrap().to_string();
                        assert_ne!(fresh, "a");
                        assert_ne!(fresh, "b");
                        let disk = f.read::<MarksFile>("marks.json").unwrap();
                        assert_eq!(disk.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["b", "c", fresh.as_str()]);
                    }
                    "new-alias" => {
                        let r = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.5, "end": 0.6}),
                                serde_json::json!({"op_id": "y", "type": "delete_mark", "mark_id": "d"}),
                                serde_json::json!({"op_id": "z", "type": "add_mark", "mark_id": "d", "start": 1.6, "end": 1.7, "note": "replacement"}),
                                serde_json::json!({"op_id": "w", "type": "update_mark", "mark_id": "d", "note": "final"}),
                            ],
                        );
                        assert_eq!(r.receipts.iter().map(|x| x.status.as_str()).collect::<Vec<_>>(), ["applied", "applied", "applied", "applied"]);
                        assert_eq!(r.receipts[3].mark_id.as_deref(), Some("d"));
                        let disk = f.read::<MarksFile>("marks.json").unwrap();
                        assert_eq!(disk.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "c", "d"]);
                        assert_eq!(disk.marks[2].note, "final");
                    }
                    "repeat-add" => {
                        let r = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.5, "end": 0.6}),
                                serde_json::json!({"op_id": "z", "type": "add_mark", "mark_id": "d", "start": 1.6, "end": 1.7, "note": "replacement"}),
                                serde_json::json!({"op_id": "w", "type": "update_mark", "mark_id": "d", "note": "final"}),
                            ],
                        );
                        assert_eq!(r.receipts.iter().map(|x| x.status.as_str()).collect::<Vec<_>>(), ["applied", "applied", "applied"]);
                        assert_eq!(r.receipts[2].mark_id.as_deref(), Some("d"));
                        let disk = f.read::<MarksFile>("marks.json").unwrap();
                        assert_eq!(disk.marks.iter().find(|m| m.id == "b").unwrap().note, "");
                        assert_eq!(disk.marks.iter().find(|m| m.id == "d").unwrap().note, "final");
                    }
                    _ => unreachable!(),
                }
            }
        }
    }

    #[test]
    fn external_edit_during_first_render_launch_preserves_second_committed_queued_render() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-pending-after-merge");
        let root = temp.path().join("song");
        let f = write_link_project(
            &root,
            vec![
                make_link_test_mark("a", 0.1, 0.2, ""),
                make_link_test_mark("b", 0.5, 0.6, ""),
                make_link_test_mark("c", 1.0, 1.1, ""),
            ],
        );
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [
                {"op_id": "ra", "type": "trigger_render", "mark_id": "a"},
                {"op_id": "rb", "type": "trigger_render", "mark_id": "b"}
            ]
        }))
        .unwrap();
        let out = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
        assert_eq!(out.applied, 2);

        // Externally edit unrelated C without polling before take_engine_requests launches A.
        let mut disk: MarksFile = f.read("marks.json").unwrap();
        disk.marks.iter_mut().find(|m| m.id == "c").unwrap().note = "external text".into();
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk).unwrap()).unwrap();

        let started = app.take_engine_requests();
        assert_eq!(started.len(), 1);
        assert_eq!(app.rendering_mark_id(), Some("a"));
        assert_eq!(app.render_again, vec!["b"]);
        assert!(app.committed_renders.contains_key("b"), "committed render B must survive launch of A after unrelated disk merge");

        let handed_off = app.take_committed_pending_render_queue();
        assert_eq!(handed_off.len(), 1);
        assert_eq!(handed_off[0].0, "b");
        assert!(handed_off[0].1.is_some());
    }

    #[test]
    fn concurrent_open_link_batches_preserve_all_receipts() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-concurrent-receipts");
        let root = temp.path().join("song");
        let f = write_link_project(
            &root,
            vec![
                make_link_test_mark("a", 0.1, 0.2, ""),
                make_link_test_mark("b", 0.5, 0.6, ""),
            ],
        );
        // Sequential overlapping handles preserve both marks and both receipts.
        let mut app1 = SongApp::new();
        let mut deck1 = crate::app::test_support::deck();
        let mut app2 = SongApp::new();
        let mut deck2 = crate::app::test_support::deck();
        app1.open(&root, &mut deck1).unwrap();
        app2.open(&root, &mut deck2).unwrap();
        let req1: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "x", "type": "update_mark", "mark_id": "a", "note": "A by H1"}]
        }))
        .unwrap();
        let req2: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "y", "type": "update_mark", "mark_id": "b", "note": "B by H2"}]
        }))
        .unwrap();
        assert_eq!(apply_open(&mut app1, &mut deck1, &root, &req1, false).unwrap().applied, 1);
        assert_eq!(apply_open(&mut app2, &mut deck2, &root, &req2, false).unwrap().applied, 1);
        let disk = f.read::<MarksFile>("marks.json").unwrap();
        assert_eq!(disk.marks.iter().find(|m| m.id == "a").unwrap().note, "A by H1");
        assert_eq!(disk.marks.iter().find(|m| m.id == "b").unwrap().note, "B by H2");
        let rc = read_receipts(&f).unwrap();
        assert_eq!(rc.applied_ops.get("phone:x").map(String::as_str), Some("a"));
        assert_eq!(rc.applied_ops.get("phone:y").map(String::as_str), Some("b"));

        // True parallel receipt writers merge under .app-write.lock with zero lost receipts.
        let threads: Vec<_> = (0..6)
            .map(|i| {
                let dir = root.clone();
                std::thread::spawn(move || {
                    persist_receipts_locked(
                        &dir,
                        "phone",
                        &[AppliedReceipt {
                            op_id: format!("t{i}"),
                            mark_id: Some("a".into()),
                            op_type: LinkOpType::UpdateMark,
                            prov_id: None,
                            created: None,
                        }],
                    )
                    .unwrap();
                })
            })
            .collect();
        for t in threads {
            t.join().unwrap();
        }
        let rc_after = read_receipts(&f).unwrap();
        for i in 0..6 {
            assert_eq!(rc_after.applied_ops.get(&format!("phone:t{i}")).map(String::as_str), Some("a"));
        }
    }

    #[test]
    fn alias_replay_preserves_target_and_rejects_ambiguous_or_legacy_deletes() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r11-p1-3-aliases");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        for closed in [false, true] {
            for variant in ["ordered", "reversed", "update-to-absent", "replaced-canon", "legacy", "legit-retry"] {
                let root = temp.path().join(format!("song-{closed}-{variant}"));
                let f = write_link_project(
                    &root,
                    vec![
                        make_link_test_mark("a", 0.1, 0.2, "keep A"),
                        make_link_test_mark("b", 0.5, 0.6, "target B"),
                        make_link_test_mark("c", 1.0, 1.1, "keep C"),
                    ],
                );
                let mut app = SongApp::new();
                let mut deck = crate::app::test_support::deck();
                if !closed {
                    app.open(&root, &mut deck).unwrap();
                }
                let run = |app: &mut SongApp, deck: &mut dyn Deck, ops: Vec<serde_json::Value>| -> LinkOpBatchResponse {
                    if closed {
                        apply_closed(&root, &mk_req(ops)).unwrap().unwrap()
                    } else {
                        apply_open(app, deck, &root, &mk_req(ops), false).unwrap().response
                    }
                };
                match variant {
                    "ordered" | "reversed" => {
                        let r1 = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.1, "end": 0.2}),
                                serde_json::json!({"op_id": "y", "type": "add_mark", "mark_id": "d", "start": 0.5, "end": 0.6}),
                                serde_json::json!({"op_id": "u", "type": "update_mark", "mark_id": "d", "note": "updated B"}),
                            ],
                        );
                        assert_eq!(r1.receipts[2].mark_id.as_deref(), Some("b"));
                        let replay = if variant == "ordered" {
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.1, "end": 0.2}),
                                serde_json::json!({"op_id": "y", "type": "add_mark", "mark_id": "d", "start": 0.5, "end": 0.6}),
                                serde_json::json!({"op_id": "v", "type": "delete_mark", "mark_id": "d"}),
                            ]
                        } else {
                            vec![
                                serde_json::json!({"op_id": "y", "type": "add_mark", "mark_id": "d", "start": 0.5, "end": 0.6}),
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.1, "end": 0.2}),
                                serde_json::json!({"op_id": "v", "type": "delete_mark", "mark_id": "d"}),
                            ]
                        };
                        let r2 = run(&mut app, &mut deck, replay);
                        assert_eq!(r2.receipts[2].status, "applied", "{closed}-{variant}: {:?}", r2.receipts);
                        assert_eq!(r2.receipts[2].mark_id.as_deref(), Some("b"));
                        let disk = f.read::<MarksFile>("marks.json").unwrap();
                        assert_eq!(disk.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "c"]);
                    }
                    "update-to-absent" => {
                        let _ = run(
                            &mut app,
                            &mut deck,
                            vec![serde_json::json!({"op_id": "x", "type": "update_mark", "mark_id": "a", "note": "edited"})],
                        );
                        let r2 = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 1.6, "end": 1.7}),
                                serde_json::json!({"op_id": "y", "type": "delete_mark", "mark_id": "d"}),
                            ],
                        );
                        assert_eq!(r2.receipts[1].status, "rejected", "{closed}-{variant}: {:?}", r2.receipts);
                        assert_eq!(r2.receipts[1].reason.as_deref(), Some("mark_changed"));
                        assert!(f.read::<MarksFile>("marks.json").unwrap().marks.iter().any(|m| m.id == "a"));
                    }
                    "replaced-canon" => {
                        let _ = run(
                            &mut app,
                            &mut deck,
                            vec![serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.1, "end": 0.2})],
                        );
                        // Replace A externally via closed Link (delete + re-add at 1.6..1.7).
                        let _ = apply_closed(
                            &root,
                            &mk_req(vec![
                                serde_json::json!({"op_id": "del-a", "type": "delete_mark", "mark_id": "a"}),
                                serde_json::json!({"op_id": "add-a", "type": "add_mark", "mark_id": "a", "start": 1.6, "end": 1.7, "note": "new A"}),
                            ]),
                        )
                        .unwrap()
                        .unwrap();
                        if !closed {
                            app.reconcile_marks_from_disk();
                        }
                        let r2 = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.1, "end": 0.2}),
                                serde_json::json!({"op_id": "y", "type": "delete_mark", "mark_id": "d"}),
                            ],
                        );
                        assert_eq!(r2.receipts[1].status, "rejected", "{closed}-{variant}: {:?}", r2.receipts);
                        assert_eq!(r2.receipts[1].reason.as_deref(), Some("mark_changed"));
                        let disk = f.read::<MarksFile>("marks.json").unwrap();
                        assert_eq!(disk.marks.iter().find(|m| m.id == "a").unwrap().note, "new A");
                    }
                    "legacy" => {
                        std::fs::write(
                            root.join(RECEIPTS),
                            br#"{"schema_version":1,"applied_ops":{"phone:x":"a"},"applied_order":["phone:x"]}"#,
                        )
                        .unwrap();
                        let r2 = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.1, "end": 0.2}),
                                serde_json::json!({"op_id": "y", "type": "delete_mark", "mark_id": "d"}),
                            ],
                        );
                        assert_eq!(r2.receipts[1].status, "rejected", "{closed}-{variant}: {:?}", r2.receipts);
                        assert_eq!(r2.receipts[1].reason.as_deref(), Some("mark_changed"));
                        assert!(f.read::<MarksFile>("marks.json").unwrap().marks.iter().any(|m| m.id == "a"));
                    }
                    "legit-retry" => {
                        let _ = run(
                            &mut app,
                            &mut deck,
                            vec![serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.1, "end": 0.2})],
                        );
                        let r2 = run(
                            &mut app,
                            &mut deck,
                            vec![
                                serde_json::json!({"op_id": "x", "type": "add_mark", "mark_id": "d", "start": 0.1, "end": 0.2}),
                                serde_json::json!({"op_id": "y", "type": "update_mark", "mark_id": "d", "note": "via retry"}),
                            ],
                        );
                        assert_eq!(r2.receipts[0].status, "duplicate");
                        assert_eq!(r2.receipts[1].status, "applied");
                        assert_eq!(r2.receipts[1].mark_id.as_deref(), Some("a"));
                        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks.iter().find(|m| m.id == "a").unwrap().note, "via retry");
                    }
                    _ => unreachable!(),
                }
            }
        }
    }

    #[test]
    fn lost_phone_note_when_disk_updated_only_timestamp_is_rejected_and_retryable() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r11-p1-4-updated-only");
        let root = temp.path().join("song");
        let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "old")]);
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        assert!(app.write_marks());

        let lock_path = root.join(".app-write.lock");
        let marks_path = root.join("marks.json");
        let (locked_tx, locked_rx) = std::sync::mpsc::channel();
        let writer = std::thread::spawn(move || {
            let lock = std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(&lock_path).unwrap();
            lock.lock().unwrap();
            locked_tx.send(()).unwrap();
            std::thread::sleep(std::time::Duration::from_millis(120));
            let mut disk: MarksFile = serde_json::from_slice(&std::fs::read(&marks_path).unwrap()).unwrap();
            disk.marks[0].updated = "2099-01-01T00:00:00.000+00:00".into();
            std::fs::write(&marks_path, serde_json::to_vec(&disk).unwrap()).unwrap();
            drop(lock);
        });
        locked_rx.recv().unwrap();
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "n1", "type": "update_mark", "mark_id": "a", "note": "phone"}]
        }))
        .unwrap();
        let first = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
        writer.join().unwrap();

        assert_eq!(first.response.receipts[0].status, "rejected");
        assert_eq!(first.response.receipts[0].reason.as_deref(), Some("mark_changed"));
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks[0].note, "old");
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:n1"));

        let retry = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
        assert_eq!(retry.response.receipts[0].status, "applied");
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks[0].note, "phone");
    }

    #[test]
    fn concurrent_identical_trigger_master_across_handles_applies_once() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r11-p2-1-dup-master");
        let root = temp.path().join("song");
        let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        let mut app1 = SongApp::new();
        let mut deck1 = crate::app::test_support::deck();
        let mut app2 = SongApp::new();
        let mut deck2 = crate::app::test_support::deck();
        app1.open(&root, &mut deck1).unwrap();
        app2.open(&root, &mut deck2).unwrap();
        assert!(app1.write_marks());

        let lock_path = root.join(".app-write.lock");
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(3));
        let b1 = barrier.clone();
        let b2 = barrier.clone();
        let r1 = root.clone();
        let r2 = root.clone();

        let lock = std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(&lock_path).unwrap();
        lock.lock().unwrap();
        let mk_req = || -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({
                "client_id": "phone",
                "ops": [{"op_id": "m", "type": "trigger_master"}]
            }))
            .unwrap()
        };
        let t1 = std::thread::spawn(move || {
            b1.wait();
            apply_open(&mut app1, &mut deck1, &r1, &mk_req(), false).unwrap()
        });
        let t2 = std::thread::spawn(move || {
            b2.wait();
            apply_open(&mut app2, &mut deck2, &r2, &mk_req(), false).unwrap()
        });
        barrier.wait();
        std::thread::sleep(std::time::Duration::from_millis(120));
        drop(lock);

        let o1 = t1.join().unwrap();
        let o2 = t2.join().unwrap();
        let master_count = usize::from(o1.master_requested) + usize::from(o2.master_requested);
        assert_eq!(master_count, 1, "expected exactly one master_requested, got o1={o1:?} o2={o2:?}");
        let mut statuses = [o1.response.receipts[0].status.as_str(), o2.response.receipts[0].status.as_str()];
        statuses.sort();
        assert_eq!(statuses, ["applied", "duplicate"]);
        assert!(read_receipts(&f).unwrap().applied_ops.contains_key("phone:m"));
    }

    #[test]
    fn equal_start_link_batch_delete_undo_preserves_marker_order() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r11-p2-4-equal-start-undo");
        let root = temp.path().join("song");
        let f = write_link_project(
            &root,
            vec![
                make_link_test_mark("a", 0.5, 0.6, "first"),
                make_link_test_mark("b", 0.5, 0.8, "second"),
                make_link_test_mark("c", 1.0, 1.1, "third"),
            ],
        );
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [
                {"op_id": "d1", "type": "delete_mark", "mark_id": "a"},
                {"op_id": "d2", "type": "delete_mark", "mark_id": "b"}
            ]
        }))
        .unwrap();
        let out = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
        assert_eq!(out.applied, 2);
        assert_eq!(app.marks().iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["c"]);
        assert!(app.undo_step(&mut deck));
        assert_eq!(app.marks().iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "b", "c"]);
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "b", "c"]);
    }
}
