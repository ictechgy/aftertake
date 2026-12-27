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
const COMMITTED_TXS_KEY: &str = "committed_txs";
const MAX_COMMITTED_TXS: usize = 512;
pub(crate) const LINK_PENDING: &str = ".link-pending.json";

#[cfg(test)]
type TestPathHookMap = std::cell::RefCell<HashMap<std::path::PathBuf, Box<dyn FnOnce(&Path)>>>;

#[cfg(test)]
thread_local! {
    static TEST_FAIL_BEFORE_RECEIPTS: std::cell::RefCell<std::collections::HashSet<std::path::PathBuf>> =
        std::cell::RefCell::new(std::collections::HashSet::new());
    static TEST_FAIL_JOURNAL_UNLINK: std::cell::RefCell<std::collections::HashSet<std::path::PathBuf>> =
        std::cell::RefCell::new(std::collections::HashSet::new());
    static TEST_AFTER_JOURNAL_HOOK: TestPathHookMap =
        std::cell::RefCell::new(HashMap::new());
    static TEST_BETWEEN_MARKS_AND_APP_HOOK: TestPathHookMap =
        std::cell::RefCell::new(HashMap::new());
    static TEST_AFTER_MARKS_HOOK: TestPathHookMap =
        std::cell::RefCell::new(HashMap::new());
    static TEST_AFTER_RECEIPTS_HOOK: TestPathHookMap =
        std::cell::RefCell::new(HashMap::new());
}

#[cfg(test)]
fn set_fail_before_receipts(dir: &Path, fail: bool) {
    TEST_FAIL_BEFORE_RECEIPTS.with(|set| {
        let mut set = set.borrow_mut();
        if fail {
            set.insert(dir.to_path_buf());
        } else {
            set.remove(dir);
        }
    });
}

#[cfg(test)]
fn set_fail_journal_unlink(dir: &Path, fail: bool) {
    TEST_FAIL_JOURNAL_UNLINK.with(|set| {
        let mut set = set.borrow_mut();
        if fail {
            set.insert(dir.to_path_buf());
        } else {
            set.remove(dir);
        }
    });
}

#[cfg(test)]
fn set_after_journal_hook(dir: &Path, hook: impl FnOnce(&Path) + 'static) {
    TEST_AFTER_JOURNAL_HOOK.with(|map| {
        map.borrow_mut().insert(dir.to_path_buf(), Box::new(hook));
    });
}

#[cfg(test)]
fn set_between_marks_and_app_hook(dir: &Path, hook: impl FnOnce(&Path) + 'static) {
    TEST_BETWEEN_MARKS_AND_APP_HOOK.with(|map| {
        map.borrow_mut().insert(dir.to_path_buf(), Box::new(hook));
    });
}

#[cfg(test)]
fn set_after_marks_hook(dir: &Path, hook: impl FnOnce(&Path) + 'static) {
    TEST_AFTER_MARKS_HOOK.with(|map| {
        map.borrow_mut().insert(dir.to_path_buf(), Box::new(hook));
    });
}

#[cfg(test)]
fn set_after_receipts_hook(dir: &Path, hook: impl FnOnce(&Path) + 'static) {
    TEST_AFTER_RECEIPTS_HOOK.with(|map| {
        map.borrow_mut().insert(dir.to_path_buf(), Box::new(hook));
    });
}

fn maybe_run_after_journal_hook(dir: &Path) {
    #[cfg(test)]
    {
        let hook = TEST_AFTER_JOURNAL_HOOK.with(|map| map.borrow_mut().remove(dir));
        if let Some(f) = hook {
            f(dir);
        }
    }
    #[cfg(not(test))]
    let _ = dir;
}

fn maybe_run_between_marks_and_app_hook(dir: &Path) {
    #[cfg(test)]
    {
        let hook = TEST_BETWEEN_MARKS_AND_APP_HOOK.with(|map| map.borrow_mut().remove(dir));
        if let Some(f) = hook {
            f(dir);
        }
    }
    #[cfg(not(test))]
    let _ = dir;
}

fn maybe_run_after_marks_hook(dir: &Path) {
    #[cfg(test)]
    {
        let hook = TEST_AFTER_MARKS_HOOK.with(|map| map.borrow_mut().remove(dir));
        if let Some(f) = hook {
            f(dir);
        }
    }
    #[cfg(not(test))]
    let _ = dir;
}

fn maybe_run_after_receipts_hook(dir: &Path) {
    #[cfg(test)]
    {
        let hook = TEST_AFTER_RECEIPTS_HOOK.with(|map| map.borrow_mut().remove(dir));
        if let Some(f) = hook {
            f(dir);
        }
    }
    #[cfg(not(test))]
    let _ = dir;
}

fn maybe_fail_before_receipts(dir: &Path) -> Result<()> {
    #[cfg(test)]
    {
        let should_fail = TEST_FAIL_BEFORE_RECEIPTS.with(|set| set.borrow_mut().remove(dir));
        if should_fail {
            return Err(CoreError::io(
                dir.join(RECEIPTS),
                std::io::Error::other("injected failure before receipt publication"),
            ));
        }
    }
    #[cfg(not(test))]
    let _ = dir;
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct OpMeta {
    op_type: LinkOpType,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prov_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    created: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prov_created: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prov_gen: Option<u64>,
    #[serde(default)]
    mark_gen: u64,
    #[serde(default)]
    prov_occupied: bool,
    seq: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct AppliedReceipt {
    op_id: String,
    mark_id: Option<String>,
    op_type: LinkOpType,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prov_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    created: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prov_created: Option<String>,
    #[serde(default)]
    prov_occupied: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PendingTrigger {
    op_id: String,
    op_type: LinkOpType,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    mark_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PendingLinkCommit {
    schema_version: i64,
    #[serde(default)]
    tx_id: String,
    client_id: String,
    #[serde(default)]
    mutations_landed: bool,
    #[serde(default)]
    marks_published_on_disk: bool,
    #[serde(default)]
    app_published_on_disk: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    marks_before: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    marks_published: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    marks_published_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    app_before: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    app_published: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    app_published_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    marks_receipts: Vec<AppliedReceipt>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    app_receipts: Vec<AppliedReceipt>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    receipts: Vec<AppliedReceipt>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pending_triggers: Vec<PendingTrigger>,
}

fn sha256_hex(bytes: &[u8]) -> String {
    super::crypto::hex(&super::crypto::sha256(bytes))
}

fn write_bytes_to_journal_string(bytes: &[u8]) -> Option<String> {
    std::str::from_utf8(bytes).ok().map(str::to_string)
}

fn has_committed_tx(file: &MobileReceiptsFile, tx_id: &str) -> bool {
    if tx_id.is_empty() {
        return false;
    }
    file.extra
        .get(COMMITTED_TXS_KEY)
        .and_then(Value::as_array)
        .is_some_and(|arr| arr.iter().any(|v| v.as_str() == Some(tx_id)))
}

fn record_committed_tx(file: &mut MobileReceiptsFile, tx_id: &str) {
    if tx_id.is_empty() {
        return;
    }
    let entry = file
        .extra
        .entry(COMMITTED_TXS_KEY.to_string())
        .or_insert_with(|| Value::Array(Vec::new()));
    if !entry.is_array() {
        *entry = Value::Array(Vec::new());
    }
    let arr = entry.as_array_mut().expect("array above");
    if arr.iter().any(|v| v.as_str() == Some(tx_id)) {
        return;
    }
    arr.push(Value::String(tx_id.to_string()));
    if arr.len() > MAX_COMMITTED_TXS {
        let excess = arr.len() - MAX_COMMITTED_TXS;
        arr.drain(0..excess);
    }
}

fn build_pending_commit(
    client_id: &str,
    marks_write: Option<&crate::app::file_tx::WriteBytes>,
    app_write: Option<&crate::app::file_tx::WriteBytes>,
    marks_receipts: Vec<AppliedReceipt>,
    app_receipts: Vec<AppliedReceipt>,
    pending_triggers: Vec<PendingTrigger>,
) -> PendingLinkCommit {
    let (marks_before, marks_published, marks_published_sha256) = match marks_write {
        Some(wb) => (
            wb.before.as_deref().and_then(write_bytes_to_journal_string),
            write_bytes_to_journal_string(&wb.published),
            Some(sha256_hex(&wb.published)),
        ),
        None => (None, None, None),
    };
    let (app_before, app_published, app_published_sha256) = match app_write {
        Some(wb) => (
            wb.before.as_deref().and_then(write_bytes_to_journal_string),
            write_bytes_to_journal_string(&wb.published),
            Some(sha256_hex(&wb.published)),
        ),
        None => (None, None, None),
    };
    PendingLinkCommit {
        schema_version: crate::model::SCHEMA_VERSION,
        tx_id: crate::files::atomic::token(),
        client_id: client_id.to_string(),
        mutations_landed: false,
        marks_published_on_disk: false,
        app_published_on_disk: false,
        marks_before,
        marks_published,
        marks_published_sha256,
        app_before,
        app_published,
        app_published_sha256,
        marks_receipts,
        app_receipts,
        receipts: Vec::new(),
        pending_triggers,
    }
}

fn preflight_writable_schema(dir: &Path, file_name: &str) -> Result<()> {
    let path = dir.join(file_name);
    if let Some(bytes) = crate::app::file_tx::read_raw_optional(&path)? {
        crate::app::file_tx::check_schema_version_bytes(file_name, &bytes)?;
    }
    Ok(())
}

fn remove_pending_journal_strict(dir: &Path) -> Result<()> {
    let path = dir.join(LINK_PENDING);
    #[cfg(test)]
    {
        let should_fail = TEST_FAIL_JOURNAL_UNLINK.with(|set| set.borrow_mut().remove(dir));
        if should_fail {
            return Err(CoreError::io(&path, std::io::Error::other("injected journal unlink failure")));
        }
    }
    match crate::files::atomic::unlink(&path) {
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(CoreError::io(&path, e)),
    }
}

fn persist_pending_journal(dir: &Path, pending: &PendingLinkCommit) -> Result<()> {
    let text = crate::files::atomic::to_json_text(LINK_PENDING, pending)?;
    crate::app::file_tx::write_raw_atomic(&dir.join(LINK_PENDING), text.as_bytes())
}

fn clear_pending_marks(pending: &mut PendingLinkCommit) {
    pending.marks_published_on_disk = false;
    pending.marks_before = None;
    pending.marks_published = None;
    pending.marks_published_sha256 = None;
    pending.marks_receipts.clear();
}

fn clear_pending_app(pending: &mut PendingLinkCommit) {
    pending.app_published_on_disk = false;
    pending.app_before = None;
    pending.app_published = None;
    pending.app_published_sha256 = None;
    pending.app_receipts.clear();
}

fn rollback_or_mark_pending_under_app_lock(
    dir: &Path,
    pending: &mut PendingLinkCommit,
    marks_write: Option<&crate::app::file_tx::WriteBytes>,
    app_write: Option<&crate::app::file_tx::WriteBytes>,
) -> bool {
    pending.pending_triggers.clear();
    let marks_pub = pending.marks_published_on_disk.then_some(marks_write).flatten();
    let app_pub = pending.app_published_on_disk.then_some(app_write).flatten();
    if marks_pub.is_none() {
        clear_pending_marks(pending);
    }
    if app_pub.is_none() {
        clear_pending_app(pending);
    }
    if marks_pub.is_none() && app_pub.is_none() {
        let _ = remove_pending_journal_strict(dir);
        return true;
    }
    let still_matches = |file_name: &str, wb: Option<&crate::app::file_tx::WriteBytes>| -> bool {
        let Some(wb) = wb else { return true };
        matches!(
            crate::app::file_tx::read_raw_optional(&dir.join(file_name)),
            Ok(Some(cur)) if cur == wb.published
        )
    };
    if !still_matches("marks.json", marks_pub) || !still_matches("app.json", app_pub) {
        if pending.marks_receipts.is_empty() && pending.app_receipts.is_empty() {
            let _ = remove_pending_journal_strict(dir);
        } else {
            let _ = persist_pending_journal(dir, pending);
        }
        return false;
    }
    if let Some(wb) = app_pub {
        let ok = crate::app::file_tx::restore_raw_if_unchanged(
            &dir.join("app.json"),
            &wb.published,
            wb.before.as_deref(),
        )
        .unwrap_or(false);
        if !ok {
            if pending.marks_receipts.is_empty() && pending.app_receipts.is_empty() {
                let _ = remove_pending_journal_strict(dir);
            } else {
                let _ = persist_pending_journal(dir, pending);
            }
            return false;
        }
        clear_pending_app(pending);
    }
    if let Some(wb) = marks_pub {
        let ok = crate::app::file_tx::restore_raw_if_unchanged(
            &dir.join("marks.json"),
            &wb.published,
            wb.before.as_deref(),
        )
        .unwrap_or(false);
        if !ok {
            if pending.marks_receipts.is_empty() {
                let _ = remove_pending_journal_strict(dir);
            } else {
                let _ = persist_pending_journal(dir, pending);
            }
            return false;
        }
        clear_pending_marks(pending);
    }
    let _ = remove_pending_journal_strict(dir);
    true
}

enum CommitOutcome {
    Committed {
        marks_published: bool,
        app_published: bool,
    },
    Failed {
        err: CoreError,
        restored_all: bool,
        app_landed: bool,
    },
}

#[allow(clippy::too_many_arguments)]
fn commit_prepared_link_batch_under_app_lock(
    dir: &Path,
    client_id: &str,
    marks_write: Option<&crate::app::file_tx::WriteBytes>,
    app_write: Option<&crate::app::file_tx::WriteBytes>,
    marks_receipts: Vec<AppliedReceipt>,
    app_receipts: Vec<AppliedReceipt>,
    pending_triggers: Vec<PendingTrigger>,
    applied_entries: &[AppliedReceipt],
) -> Result<CommitOutcome> {
    let mut pending = build_pending_commit(
        client_id,
        marks_write,
        app_write,
        marks_receipts,
        app_receipts,
        pending_triggers,
    );
    let persist_err = persist_pending_journal(dir, &pending);
    if let Err(err) = persist_err {
        return Ok(CommitOutcome::Failed {
            err,
            restored_all: true,
            app_landed: false,
        });
    }
    maybe_run_after_journal_hook(dir);
    let publish_res: Result<()> = (|| {
        if let Some(wb) = marks_write {
            let path = dir.join("marks.json");
            match crate::app::file_tx::publish_bytes_if_unchanged(&path, wb.before.as_deref(), &wb.published)? {
                crate::app::file_tx::PublishOutcome::Published => {
                    pending.marks_published_on_disk = true;
                    persist_pending_journal(dir, &pending)?;
                    maybe_run_between_marks_and_app_hook(dir);
                }
                crate::app::file_tx::PublishOutcome::Conflict => {
                    return Err(CoreError::io(&path, std::io::Error::other("marks.json changed concurrently")));
                }
            }
        }
        if let Some(wb) = app_write {
            let path = dir.join("app.json");
            match crate::app::file_tx::publish_bytes_if_unchanged(&path, wb.before.as_deref(), &wb.published)? {
                crate::app::file_tx::PublishOutcome::Published => {
                    pending.app_published_on_disk = true;
                    persist_pending_journal(dir, &pending)?;
                }
                crate::app::file_tx::PublishOutcome::Conflict => {
                    return Err(CoreError::io(&path, std::io::Error::other("app.json changed concurrently")));
                }
            }
        }
        maybe_run_after_marks_hook(dir);
        maybe_fail_before_receipts(dir)?;
        persist_receipts_under_app_lock(dir, client_id, applied_entries, Some(&pending.tx_id), false)?;
        maybe_run_after_receipts_hook(dir);
        Ok(())
    })();
    if let Err(err) = publish_res {
        let restored_all = rollback_or_mark_pending_under_app_lock(dir, &mut pending, marks_write, app_write);
        return Ok(CommitOutcome::Failed {
            err,
            restored_all,
            app_landed: pending.app_published_on_disk,
        });
    }
    let _ = remove_pending_journal_strict(dir);
    Ok(CommitOutcome::Committed {
        marks_published: pending.marks_published_on_disk,
        app_published: pending.app_published_on_disk,
    })
}

fn read_receipts_checked_under_app_lock(dir: &Path) -> Result<Option<MobileReceiptsFile>> {
    let path = dir.join(RECEIPTS);
    let Some(bytes) = crate::app::file_tx::read_raw_optional(&path)? else {
        return Ok(None);
    };
    crate::app::file_tx::check_schema_version_bytes(RECEIPTS, &bytes)?;
    serde_json::from_slice::<MobileReceiptsFile>(&bytes)
        .map(Some)
        .map_err(|e| CoreError::Decode {
            file: RECEIPTS.to_string(),
            message: e.to_string(),
        })
}

fn recover_pending_link_commit_under_app_lock(dir: &Path) -> Result<()> {
    let pending_path = dir.join(LINK_PENDING);
    let Some(bytes) = crate::app::file_tx::read_raw_optional(&pending_path)? else {
        return Ok(());
    };
    crate::app::file_tx::check_schema_version_bytes(LINK_PENDING, &bytes)?;
    let mut pending: PendingLinkCommit = serde_json::from_slice(&bytes).map_err(|e| CoreError::Decode {
        file: LINK_PENDING.to_string(),
        message: e.to_string(),
    })?;
    if pending.marks_receipts.is_empty() && pending.app_receipts.is_empty() && !pending.receipts.is_empty() {
        for r in std::mem::take(&mut pending.receipts) {
            match r.op_type {
                LinkOpType::ArchiveCandidate => pending.app_receipts.push(r),
                LinkOpType::TriggerRender | LinkOpType::TriggerMaster => {
                    pending.pending_triggers.push(PendingTrigger {
                        op_id: r.op_id,
                        op_type: r.op_type,
                        mark_id: r.mark_id,
                    });
                }
                _ => pending.marks_receipts.push(r),
            }
        }
    }
    let existing_receipts = read_receipts_checked_under_app_lock(dir)?;
    let tx_already_committed = if !pending.tx_id.is_empty() {
        existing_receipts
            .as_ref()
            .is_some_and(|rf| has_committed_tx(rf, &pending.tx_id))
    } else if !pending.marks_receipts.is_empty() || !pending.app_receipts.is_empty() {
        existing_receipts.as_ref().is_some_and(|rf| {
            let view = Receipts::new(rf.clone(), &pending.client_id);
            pending
                .marks_receipts
                .iter()
                .chain(pending.app_receipts.iter())
                .all(|r| view.lookup(&r.op_id).is_some())
        })
    } else {
        false
    };
    if tx_already_committed {
        if !pending.pending_triggers.is_empty() {
            let trigger_ids: Vec<&str> = pending
                .pending_triggers
                .iter()
                .map(|t| t.op_id.as_str())
                .collect();
            revoke_receipts_under_app_lock(dir, &pending.client_id, &trigger_ids)?;
        }
        remove_pending_journal_strict(dir)?;
        return Ok(());
    }

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum FileState {
        NotInTx,
        UnchangedBefore,
        MatchesPublished,
        Diverged,
    }
    let inspect_file = |file_name: &str,
                        before: &Option<String>,
                        published: &Option<String>,
                        pub_sha: &Option<String>|
     -> Result<FileState> {
        let Some(expected_sha) = pub_sha.as_deref() else {
            return Ok(FileState::NotInTx);
        };
        let current = crate::app::file_tx::read_raw_optional(&dir.join(file_name))?;
        if let Some(cur_bytes) = current.as_deref() {
            if published.is_some() && sha256_hex(cur_bytes) == expected_sha {
                return Ok(FileState::MatchesPublished);
            }
            if before.as_deref().map(str::as_bytes) == Some(cur_bytes) {
                return Ok(FileState::UnchangedBefore);
            }
            return Ok(FileState::Diverged);
        }
        Ok(if before.is_none() {
            FileState::UnchangedBefore
        } else {
            FileState::Diverged
        })
    };
    let marks_state = inspect_file(
        "marks.json",
        &pending.marks_before,
        &pending.marks_published,
        &pending.marks_published_sha256,
    )?;
    let app_state = inspect_file(
        "app.json",
        &pending.app_before,
        &pending.app_published,
        &pending.app_published_sha256,
    )?;
    let marks_diverged_landed =
        marks_state == FileState::Diverged && (pending.marks_published_on_disk || pending.mutations_landed);
    let app_diverged_landed =
        app_state == FileState::Diverged && (pending.app_published_on_disk || pending.mutations_landed);
    let mut marks_final_landed = marks_diverged_landed;
    let mut app_final_landed = app_diverged_landed;
    if !marks_diverged_landed && !app_diverged_landed {
        let mut app_failed_rollback = false;
        if app_state == FileState::MatchesPublished {
            let pub_str = pending.app_published.as_deref().expect("checked");
            let ok = crate::app::file_tx::restore_raw_if_unchanged(
                &dir.join("app.json"),
                pub_str.as_bytes(),
                pending.app_before.as_deref().map(str::as_bytes),
            )?;
            if !ok {
                app_failed_rollback = true;
                app_final_landed = true;
                if marks_state == FileState::MatchesPublished {
                    marks_final_landed = true;
                }
            }
        }
        if !app_failed_rollback && marks_state == FileState::MatchesPublished {
            let pub_str = pending.marks_published.as_deref().expect("checked");
            let ok = crate::app::file_tx::restore_raw_if_unchanged(
                &dir.join("marks.json"),
                pub_str.as_bytes(),
                pending.marks_before.as_deref().map(str::as_bytes),
            )?;
            if !ok {
                marks_final_landed = true;
            }
        }
    } else {
        if marks_state == FileState::MatchesPublished {
            marks_final_landed = true;
        }
        if app_state == FileState::MatchesPublished {
            app_final_landed = true;
        }
    }
    let mut to_record: Vec<AppliedReceipt> = Vec::new();
    if marks_final_landed {
        to_record.extend(pending.marks_receipts.iter().cloned());
    }
    if app_final_landed {
        to_record.extend(pending.app_receipts.iter().cloned());
    }
    if !to_record.is_empty() {
        let tx_opt = (!pending.tx_id.is_empty()).then_some(pending.tx_id.as_str());
        persist_receipts_under_app_lock(dir, &pending.client_id, &to_record, tx_opt, true)?;
    }
    remove_pending_journal_strict(dir)?;
    Ok(())
}

/// Recovers any interrupted Link commit recorded in `.link-pending.json`.
pub(crate) fn recover_pending_link_commit(dir: &Path) -> Result<()> {
    if !dir.join(LINK_PENDING).exists() {
        return Ok(());
    }
    crate::app::file_tx::with_link_batch_lock(dir, || {
        if !dir.join(LINK_PENDING).exists() {
            return Ok(());
        }
        crate::app::file_tx::with_project_write_lock(dir, || {
            recover_pending_link_commit_under_app_lock(dir)
        })
    })
}

#[derive(Debug, Clone)]
enum AliasBinding {
    Bound {
        canon: String,
        canon_gen: u64,
        canon_created: String,
        seq: u64,
    },
    Ambiguous {
        seq: u64,
    },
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

fn meta_is_add_or_legacy(meta_val: Option<&Value>) -> bool {
    match meta_val {
        None => true,
        Some(v) => v
            .get("op_type")
            .and_then(Value::as_str)
            .is_none_or(|s| s == "add_mark"),
    }
}

fn meta_occupied_prov_id(meta_val: Option<&Value>) -> Option<String> {
    let v = meta_val?;
    if v.get("op_type").and_then(Value::as_str) != Some("add_mark") {
        return None;
    }
    if v.get("prov_occupied").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    v.get("prov_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

struct Receipts<'a> {
    file: MobileReceiptsFile,
    client: &'a str,
    add_or_legacy_counts: HashMap<String, usize>,
}

impl<'a> Receipts<'a> {
    fn new(mut file: MobileReceiptsFile, client: &'a str) -> Self {
        // Unordered legacy keys predate the tracked queue. Repair gaps, duplicates and
        // stale keys left by a client that only updates the lookup map.
        let mut missing: BTreeSet<_> = file.applied_ops.keys().cloned().collect();
        file.applied_order.retain(|key| missing.remove(key));
        for key in missing.into_iter().rev() { file.applied_order.push_front(key); }
        let mut add_or_legacy_counts: HashMap<String, usize> = HashMap::new();
        {
            let metas = file.extra.get(OP_META_KEY).and_then(Value::as_object);
            for (key, val) in &file.applied_ops {
                let meta_val = metas.and_then(|m| m.get(key));
                if !val.is_empty() && meta_is_add_or_legacy(meta_val) {
                    *add_or_legacy_counts.entry(val.clone()).or_insert(0) += 1;
                }
                if let Some(pid) = meta_occupied_prov_id(meta_val) {
                    if pid != *val {
                        *add_or_legacy_counts.entry(pid).or_insert(0) += 1;
                    }
                }
            }
        }
        let mut this = Self { file, client, add_or_legacy_counts };
        this.compact_mark_gens();
        this
    }

    fn compact_mark_gens(&mut self) {
        let remove_key = match self.file.extra.get_mut(MARK_GENS_KEY).and_then(Value::as_object_mut) {
            Some(map) => {
                map.retain(|k, _| self.add_or_legacy_counts.contains_key(k));
                map.is_empty()
            }
            None => false,
        };
        if remove_key {
            self.file.extra.remove(MARK_GENS_KEY);
        }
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
        if !self.add_or_legacy_counts.contains_key(mark_id) {
            return;
        }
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

    fn decrement_ref(&mut self, mark_id: &str) {
        if mark_id.is_empty() {
            return;
        }
        let drop_gen = match self.add_or_legacy_counts.get_mut(mark_id) {
            Some(c) if *c > 1 => {
                *c -= 1;
                false
            }
            Some(_) => {
                self.add_or_legacy_counts.remove(mark_id);
                true
            }
            None => true,
        };
        if drop_gen {
            let remove_key = match self.file.extra.get_mut(MARK_GENS_KEY).and_then(Value::as_object_mut) {
                Some(map) => {
                    map.remove(mark_id);
                    map.is_empty()
                }
                None => false,
            };
            if remove_key {
                self.file.extra.remove(MARK_GENS_KEY);
            }
        }
    }

    fn record_with_meta(&mut self, entry: &AppliedReceipt) {
        let key = format!("{}:{}", self.client, entry.op_id);
        let seq = self.next_seq();
        self.file.extra.insert(NEXT_SEQ_KEY.to_string(), Value::from(seq.saturating_add(1)));
        let mark_gen = entry.mark_id.as_deref().map_or(0, |id| self.mark_gen(id));
        let (prev_was_add_or_legacy, prev_prov_id) = if self.file.applied_ops.contains_key(&key) {
            let metas = self.file.extra.get(OP_META_KEY).and_then(Value::as_object);
            let meta_val = metas.and_then(|m| m.get(&key));
            (meta_is_add_or_legacy(meta_val), meta_occupied_prov_id(meta_val))
        } else {
            (false, None)
        };
        let prev_val = self
            .file
            .applied_ops
            .insert(key.clone(), entry.mark_id.as_deref().unwrap_or("").to_string());
        match prev_val {
            None => self.file.applied_order.push_back(key.clone()),
            Some(old) => {
                if prev_was_add_or_legacy {
                    self.decrement_ref(&old);
                }
                if let Some(pid) = prev_prov_id {
                    if pid != old {
                        self.decrement_ref(&pid);
                    }
                }
            }
        }
        let prov_gen = (entry.op_type == LinkOpType::AddMark
            && entry.prov_occupied
            && entry.prov_id.as_deref() != entry.mark_id.as_deref())
        .then(|| entry.prov_id.as_deref().filter(|s| !s.is_empty()).map(|pid| self.mark_gen(pid)))
        .flatten();
        if entry.op_type == LinkOpType::AddMark {
            if let Some(id) = entry.mark_id.as_deref().filter(|s| !s.is_empty()) {
                *self.add_or_legacy_counts.entry(id.to_string()).or_insert(0) += 1;
            }
            if entry.prov_occupied {
                if let Some(pid) = entry
                    .prov_id
                    .as_deref()
                    .filter(|&s| !s.is_empty() && Some(s) != entry.mark_id.as_deref())
                {
                    *self.add_or_legacy_counts.entry(pid.to_string()).or_insert(0) += 1;
                }
            }
        }
        let meta = OpMeta {
            op_type: entry.op_type,
            prov_id: entry.prov_id.clone(),
            created: entry.created.clone(),
            prov_created: entry.prov_created.clone(),
            prov_gen,
            mark_gen,
            prov_occupied: entry.prov_occupied,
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
            let (evicted_is_add_or_legacy, evicted_prov_id) = {
                let metas = self.file.extra.get(OP_META_KEY).and_then(Value::as_object);
                let meta_val = metas.and_then(|m| m.get(&oldest));
                (meta_is_add_or_legacy(meta_val), meta_occupied_prov_id(meta_val))
            };
            let evicted_val = self.file.applied_ops.remove(&oldest);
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
            if evicted_is_add_or_legacy {
                if let Some(ref val) = evicted_val {
                    self.decrement_ref(val);
                }
            }
            if let Some(pid) = evicted_prov_id {
                if evicted_val.as_deref() != Some(pid.as_str()) {
                    self.decrement_ref(&pid);
                }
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
            prov_created: None,
            prov_occupied: false,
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

fn invalidate_aliases_for(aliases: &mut AliasMap, deleted_canon: &str) {
    for binding in aliases.values_mut() {
        if let AliasBinding::Bound { canon, seq, .. } = binding {
            if canon == deleted_canon {
                *binding = AliasBinding::Ambiguous { seq: *seq };
            }
        }
    }
}

fn resolve_op_alias(
    op: &LinkOp,
    aliases: &AliasMap,
    marks: &[Mark],
    current_gen: impl Fn(&str) -> u64,
) -> std::result::Result<LinkOp, &'static str> {
    let mut copy = op.clone();
    if copy.op_type == LinkOpType::AddMark {
        return Ok(copy);
    }
    let Some(raw_id) = copy.mark_id.as_deref() else {
        return Ok(copy);
    };
    match aliases.get(raw_id) {
        None => Ok(copy),
        Some(AliasBinding::Ambiguous { .. }) => Err("mark_changed"),
        Some(AliasBinding::Bound { canon, canon_gen, canon_created, .. }) => {
            if marks.iter().filter(|m| m.id == *canon).count() != 1 {
                return Err("mark_changed");
            }
            let target = marks.iter().find(|m| m.id == *canon).expect("count == 1");
            if current_gen(canon) != *canon_gen || target.created != *canon_created {
                return Err("mark_changed");
            }
            copy.mark_id = Some(canon.clone());
            Ok(copy)
        }
    }
}

fn record_fresh_add_alias(
    raw_op: &LinkOp,
    canonical: Option<&str>,
    canon_gen: u64,
    canon_created: Option<&str>,
    prov_occupied: bool,
    seq: u64,
    aliases: &mut AliasMap,
) {
    if raw_op.op_type != LinkOpType::AddMark {
        return;
    }
    let (Some(prov), Some(canon)) = (raw_op.mark_id.as_deref(), canonical) else {
        return;
    };
    if prov_occupied && prov != canon {
        return;
    }
    if let Some(created) = canon_created {
        aliases.insert(
            prov.to_string(),
            AliasBinding::Bound {
                canon: canon.to_string(),
                canon_gen,
                canon_created: created.to_string(),
                seq,
            },
        );
    }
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
    let prov_exists = existing_marks.iter().any(|m| m.id == prov);
    // Preserve deliberate handling for known non-add op_id collisions when `prov` exists ("clash", "persisted").
    if meta.is_some_and(|m| m.op_type != LinkOpType::AddMark) && prov_exists {
        return;
    }
    // Only skip when an earlier add was already coalesced onto a DIFFERENT mark while `prov` existed.
    let coalesced_elsewhere = meta.is_some_and(|m| {
        m.op_type == LinkOpType::AddMark
            && m.prov_occupied
            && prior_canon.is_some_and(|c| c != prov)
    });
    if coalesced_elsewhere && prov_exists {
        let m = meta.expect("coalesced_elsewhere requires meta");
        let occupant_unchanged = m.prov_created.as_deref().is_some_and(|created| {
            m.prov_gen == Some(current_gen(prov))
                && existing_marks.iter().filter(|x| x.id == prov).count() == 1
                && existing_marks
                    .iter()
                    .find(|x| x.id == prov)
                    .is_some_and(|x| x.created == created)
        });
        if occupant_unchanged {
            return;
        }
        let seq = m.seq;
        let should_ambig = match aliases.get(prov) {
            None => true,
            Some(AliasBinding::Bound { seq: existing_seq, .. })
            | Some(AliasBinding::Ambiguous { seq: existing_seq }) => seq >= *existing_seq,
        };
        if should_ambig {
            aliases.insert(prov.to_string(), AliasBinding::Ambiguous { seq });
        }
        return;
    }
    let valid = meta.and_then(|m| {
        let canon = prior_canon?;
        let created = m.created.as_deref()?;
        let canon_matches = m.op_type == LinkOpType::AddMark
            && m.prov_id.as_deref() == Some(prov)
            && m.mark_gen == current_gen(canon)
            && existing_marks.iter().filter(|x| x.id == canon).count() == 1
            && existing_marks
                .iter()
                .find(|x| x.id == canon)
                .is_some_and(|x| x.created == created);
        let prov_ok = if prov == canon {
            true
        } else {
            !m.prov_occupied && !prov_exists
        };
        (canon_matches && prov_ok).then_some((canon, m.mark_gen, created.to_string(), m.seq))
    });
    if let Some((canon, canon_gen, canon_created, seq)) = valid {
        let should_update = match aliases.get(prov) {
            None => true,
            Some(AliasBinding::Bound { seq: existing_seq, .. }) => seq >= *existing_seq,
            Some(AliasBinding::Ambiguous { seq: existing_seq }) => seq > *existing_seq,
        };
        if should_update {
            aliases.insert(
                prov.to_string(),
                AliasBinding::Bound {
                    canon: canon.to_string(),
                    canon_gen,
                    canon_created,
                    seq,
                },
            );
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

fn persist_receipts_under_app_lock(
    dir: &Path,
    client_id: &str,
    applied_ops: &[AppliedReceipt],
    tx_id: Option<&str>,
    skip_existing: bool,
) -> Result<()> {
    let path = dir.join(RECEIPTS);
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
        let mut changed = false;
        for entry in applied_ops {
            if skip_existing && receipts.lookup(&entry.op_id).is_some() {
                continue;
            }
            receipts.record_with_meta(entry);
            changed = true;
        }
        if let Some(tx) = tx_id.filter(|s| !s.is_empty()) {
            if !has_committed_tx(&receipts.file, tx) {
                record_committed_tx(&mut receipts.file, tx);
                changed = true;
            }
        }
        if skip_existing && !changed {
            return Ok(());
        }
        match crate::app::file_tx::publish_json_if_unchanged(&path, RECEIPTS, before.as_deref(), &receipts.file)? {
            crate::app::file_tx::PublishOutcome::Published => return Ok(()),
            crate::app::file_tx::PublishOutcome::Conflict => continue,
        }
    }
    Err(CoreError::io(&path, std::io::Error::other("receipts changed concurrently")))
}

fn revoke_receipts_under_app_lock(dir: &Path, client_id: &str, op_ids: &[&str]) -> Result<()> {
    if op_ids.is_empty() {
        return Ok(());
    }
    let path = dir.join(RECEIPTS);
    for _ in 0..3 {
        let Some(before) = crate::app::file_tx::read_raw_optional(&path)? else {
            return Ok(());
        };
        crate::app::file_tx::check_schema_version_bytes(RECEIPTS, &before)?;
        let mut file = serde_json::from_slice::<MobileReceiptsFile>(&before).map_err(|e| CoreError::Decode {
            file: RECEIPTS.to_string(),
            message: e.to_string(),
        })?;
        let mut changed = false;
        for op_id in op_ids {
            let scoped = format!("{client_id}:{op_id}");
            if file.applied_ops.remove(&scoped).is_some() {
                changed = true;
            }
            let before_len = file.applied_order.len();
            file.applied_order.retain(|k| k != &scoped);
            if file.applied_order.len() != before_len {
                changed = true;
            }
            let remove_meta_key = match file.extra.get_mut(OP_META_KEY).and_then(Value::as_object_mut) {
                Some(map) => {
                    if map.remove(&scoped).is_some() {
                        changed = true;
                    }
                    map.is_empty()
                }
                None => false,
            };
            if remove_meta_key {
                file.extra.remove(OP_META_KEY);
            }
        }
        if !changed {
            return Ok(());
        }
        match crate::app::file_tx::publish_json_if_unchanged(&path, RECEIPTS, Some(&before), &file)? {
            crate::app::file_tx::PublishOutcome::Published => return Ok(()),
            crate::app::file_tx::PublishOutcome::Conflict => continue,
        }
    }
    Err(CoreError::io(&path, std::io::Error::other("receipts changed concurrently")))
}

pub(crate) fn revoke_undispatched_link_triggers(dir: &Path, client_id: &str, op_ids: &[&str]) -> Result<()> {
    if op_ids.is_empty() {
        return Ok(());
    }
    crate::app::file_tx::with_link_batch_lock(dir, || {
        crate::app::file_tx::with_project_write_lock(dir, || {
            revoke_receipts_under_app_lock(dir, client_id, op_ids)
        })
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
    recover_pending_link_commit_under_app_lock(dir)?;
    preflight_writable_schema(dir, RECEIPTS)?;
    let mut f = ProjectFiles::new(dir);
    let revision = || state_of_folder(dir).map(|s| s.revision).unwrap_or_default();
    let Some(receipts_file) = read_receipts(&f) else {
        return Ok(Some(refuse_all(request, "receipts_unreadable", revision())));
    };
    let Some(meta) = f.read::<ProjectMeta>("project.json") else { return Ok(None) };
    let marks_before = crate::app::file_tx::read_raw_optional(&dir.join("marks.json"))?;
    let mut marks_file = match marks_before.as_deref() {
        Some(bytes) => match serde_json::from_slice::<MarksFile>(bytes) {
            Ok(m) => m,
            // there and unreadable: refused, and the file stays as it is (never replaced by an empty list)
            Err(_) => return Ok(Some(refuse_all(request, "marks_unreadable", revision()))),
        },
        None => MarksFile::new(Vec::new()),
    };
    let lyrics: Option<LyricsFile> = f.read("lyrics.json");
    let app_before = crate::app::file_tx::read_raw_optional(&dir.join("app.json"))?;
    let mut settings: Option<AppSettingsFile> = app_before
        .as_deref()
        .and_then(|bytes| serde_json::from_slice::<AppSettingsFile>(bytes).ok());
    let lyrics_offset = settings.as_ref().map_or(0.0, |s| s.lyrics_offset);
    let candidates: Vec<Candidate> = f.read::<CandidatesFile>("candidates.json").map(|c| c.candidates).unwrap_or_default().into_iter().filter(|c| f.path(&c.file).exists()).collect();
    let max_dur = if meta.duration > 0.0 { meta.duration } else { f64::MAX };
    let nyquist = meta.sample_rate as f64 / 2.0;
    // unreadable settings are never replaced by defaults: a batch that would rewrite them is refused
    if settings.is_none() && app_before.is_some() && request.ops.iter().any(|op| op.op_type == LinkOpType::ArchiveCandidate) {
        return Ok(Some(refuse_all(request, "settings_unreadable", revision())));
    }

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
    let mut staged_prov_created: HashMap<usize, Option<String>> = HashMap::new();
    let mut staged_prov_occupied: HashMap<usize, bool> = HashMap::new();
    let mut reserved_ids: BTreeSet<String> = BTreeSet::new();
    let mut staged_archives: Vec<(usize, String, String)> = Vec::new();
    let mut marks_changed = false;
    let project = ClosedProject { files: &f, lyrics: lyrics.as_ref(), lyrics_offset, candidates: &candidates, max_dur, nyquist };
    for raw_op in &request.ops {
        if let Some(dup) = receipts.duplicate(raw_op) {
            let meta = receipts.lookup_meta(&raw_op.op_id);
            record_duplicate_add_alias(
                raw_op,
                dup.mark_id.as_deref(),
                meta.as_ref(),
                |id| current_gen(id, &in_batch_gens),
                &marks_file.marks,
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
                &marks_file.marks,
                &mut aliases,
            );
            provisional_dups.push((out.len(), *first_idx));
            out.push(receipt(raw_op, "duplicate", prior_mid.as_deref(), None));
            continue;
        }
        let op = match resolve_op_alias(raw_op, &aliases, &marks_file.marks, |id| current_gen(id, &in_batch_gens)) {
            Ok(resolved) => resolved,
            Err(reason) => {
                out.push(rejected(raw_op, raw_op.mark_id.as_deref(), reason));
                continue;
            }
        };
        let prov_occupied = raw_op.op_type == LinkOpType::AddMark
            && raw_op
                .mark_id
                .as_deref()
                .is_some_and(|pid| marks_file.marks.iter().any(|m| m.id == pid));
        let prov_occupant_created = if raw_op.op_type == LinkOpType::AddMark {
            raw_op.mark_id.as_deref().and_then(|pid| {
                let mut iter = marks_file.marks.iter().filter(|m| m.id == pid);
                let first = iter.next()?;
                iter.next().is_none().then(|| first.created.clone())
            })
        } else {
            None
        };
        let out_idx = out.len();
        let r = apply_closed_op(&op, &project, &mut marks_file.marks, &reserved_ids);
        if r.status == "applied" {
            let seq = in_batch_next_seq;
            in_batch_next_seq = in_batch_next_seq.saturating_add(1);
            let created = (raw_op.op_type == LinkOpType::AddMark).then(|| {
                marks_file
                    .marks
                    .iter()
                    .find(|m| Some(m.id.as_str()) == r.mark_id.as_deref())
                    .map(|m| m.created.clone())
            }).flatten();
            let coalesced_to_other = raw_op.op_type == LinkOpType::AddMark
                && prov_occupied
                && raw_op.mark_id.as_deref() != r.mark_id.as_deref();
            let prov_created = coalesced_to_other.then_some(prov_occupant_created).flatten();
            let prov_gen = coalesced_to_other
                .then(|| raw_op.mark_id.as_deref().map(|pid| current_gen(pid, &in_batch_gens)))
                .flatten();
            let mark_gen = r.mark_id.as_deref().map_or(0, |id| current_gen(id, &in_batch_gens));
            let op_meta = OpMeta {
                op_type: raw_op.op_type,
                prov_id: (raw_op.op_type == LinkOpType::AddMark).then(|| raw_op.mark_id.clone()).flatten(),
                created: created.clone(),
                prov_created: prov_created.clone(),
                prov_gen,
                mark_gen,
                prov_occupied,
                seq,
            };
            staged_created.insert(out_idx, created.clone());
            staged_prov_created.insert(out_idx, prov_created);
            staged_prov_occupied.insert(out_idx, prov_occupied);
            provisional.insert(raw_op.op_id.clone(), (out_idx, op_meta, r.mark_id.clone()));
            record_fresh_add_alias(
                raw_op,
                r.mark_id.as_deref(),
                mark_gen,
                created.as_deref(),
                prov_occupied,
                seq,
                &mut aliases,
            );
            if raw_op.op_type == LinkOpType::DeleteMark {
                if let Some(id) = r.mark_id.as_deref() {
                    reserved_ids.insert(id.to_string());
                    invalidate_aliases_for(&mut aliases, id);
                    let g = current_gen(id, &in_batch_gens);
                    in_batch_gens.insert(id.to_string(), g.saturating_add(1));
                }
            }
            match (op.op_type, &op.candidate_id) {
                (LinkOpType::ArchiveCandidate, Some(cid)) => {
                    if let Some(mid) = r.mark_id.as_deref() {
                        staged_archives.push((out_idx, mid.to_string(), cid.clone()));
                    }
                }
                _ => marks_changed = true,
            }
        }
        out.push(r);
    }

    // Re-validate staged closed archives against final choices in marks_file.marks.
    let mut accepted_archive_cids: Vec<String> = Vec::new();
    for (out_idx, mid, cid) in staged_archives {
        if marks_file.marks.iter().any(|x| x.chosen_candidate_id.as_deref() == Some(cid.as_str())) {
            out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), "candidate_chosen");
        } else if !accepted_archive_cids.iter().any(|x| x == &cid) {
            accepted_archive_cids.push(cid);
        }
    }
    let settings_changed = !accepted_archive_cids.is_empty();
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
                prov_created: staged_prov_created.remove(&out_idx).flatten(),
                prov_occupied: staged_prov_occupied.remove(&out_idx).unwrap_or(false),
            });
        }
    }
    let any_applied = !applied_entries.is_empty();
    if any_applied {
        if marks_changed {
            preflight_writable_schema(dir, "marks.json")?;
        }
        if settings_changed {
            preflight_writable_schema(dir, "app.json")?;
        }
        let marks_write = if marks_changed {
            let published = crate::files::atomic::to_json_text("marks.json", &marks_file)?.into_bytes();
            Some(crate::app::file_tx::WriteBytes { before: marks_before, published })
        } else {
            None
        };
        let app_write = if settings_changed {
            let s = settings.get_or_insert_with(AppSettingsFile::default);
            let mut to_token: Vec<String> = Vec::new();
            {
                let put = s.archived_candidates.get_or_insert_with(Vec::new);
                for cid in &accepted_archive_cids {
                    if marks_file.marks.iter().any(|x| x.chosen_candidate_id.as_deref() == Some(cid.as_str())) {
                        continue;
                    }
                    if !put.contains(cid) {
                        put.push(cid.clone());
                    }
                    to_token.push(cid.clone());
                }
            }
            for cid in &to_token {
                crate::app::file_tx::set_archive_token(s, cid);
            }
            let published = crate::files::atomic::to_json_text("app.json", s)?.into_bytes();
            Some(crate::app::file_tx::WriteBytes { before: app_before, published })
        } else {
            None
        };
        let marks_receipts: Vec<AppliedReceipt> = applied_entries
            .iter()
            .filter(|e| !matches!(e.op_type, LinkOpType::ArchiveCandidate | LinkOpType::TriggerRender | LinkOpType::TriggerMaster))
            .cloned()
            .collect();
        let app_receipts: Vec<AppliedReceipt> = applied_entries
            .iter()
            .filter(|e| e.op_type == LinkOpType::ArchiveCandidate)
            .cloned()
            .collect();
        match commit_prepared_link_batch_under_app_lock(
            dir,
            &request.client_id,
            marks_write.as_ref(),
            app_write.as_ref(),
            marks_receipts,
            app_receipts,
            Vec::new(),
            &applied_entries,
        )? {
            CommitOutcome::Committed { marks_published, app_published } => {
                if marks_published {
                    f.mark_seen("marks.json");
                }
                if app_published {
                    f.mark_seen("app.json");
                }
                f.mark_seen(RECEIPTS);
            }
            CommitOutcome::Failed { err, .. } => {
                return Err(write_failed(&f, RECEIPTS, err));
            }
        }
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

fn apply_closed_op(
    op: &LinkOp,
    project: &ClosedProject<'_>,
    marks: &mut Vec<Mark>,
    reserved_ids: &BTreeSet<String>,
) -> LinkOpReceipt {
    let ClosedProject { files: f, lyrics, lyrics_offset, candidates, max_dur, nyquist } = *project;
    enum TargetMark {
        One(usize),
        Missing,
        Ambiguous,
    }
    let find_target = |marks: &[Mark]| -> TargetMark {
        let Some(id) = op.mark_id.as_deref() else {
            return TargetMark::Missing;
        };
        let mut iter = marks.iter().enumerate().filter(|(_, m)| m.id == id);
        let Some((first, _)) = iter.next() else {
            return TargetMark::Missing;
        };
        if iter.next().is_some() {
            TargetMark::Ambiguous
        } else {
            TargetMark::One(first)
        }
    };
    let resolve_target = |marks: &[Mark]| -> std::result::Result<usize, LinkOpReceipt> {
        match find_target(marks) {
            TargetMark::One(i) => Ok(i),
            TargetMark::Missing => Err(rejected(op, op.mark_id.as_deref(), "mark_not_found")),
            TargetMark::Ambiguous => Err(rejected(op, op.mark_id.as_deref(), "mark_changed")),
        }
    };
    let of_mark = |cid: &str, id: &str| candidates.iter().any(|c| c.id == cid && c.mark_id.as_deref() == Some(id));
    match op.op_type {
        LinkOpType::AddMark => {
            let (lo, hi) = match span_of(op, max_dur) {
                Ok(span) => span,
                Err(why) => return rejected(op, None, why),
            };
            let Ok(band) = validated_band(op.fmin, op.fmax, nyquist) else { return rejected(op, None, "invalid_band") };
            let mut m = new_mark(op, marks, reserved_ids, lo, hi, op.kind.unwrap_or(MarkKind::Noise));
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
            let i = match resolve_target(marks) {
                Ok(i) => i,
                Err(r) => return r,
            };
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
            let i = match resolve_target(marks) {
                Ok(i) => i,
                Err(r) => return r,
            };
            let m = marks.remove(i);
            applied(op, Some(&m.id))
        }
        LinkOpType::ChooseCandidate => {
            let i = match resolve_target(marks) {
                Ok(i) => i,
                Err(r) => return r,
            };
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
            let i = match resolve_target(marks) {
                Ok(i) => i,
                Err(r) => return r,
            };
            let m = &mut marks[i];
            m.status = "open".into();
            m.chosen_candidate_id = None;
            m.updated = iso::now();
            applied(op, Some(&m.id.clone()))
        }
        LinkOpType::RequestAI => {
            let i = match resolve_target(marks) {
                Ok(i) => i,
                Err(r) => return r,
            };
            let m = &mut marks[i];
            m.requested = (op.requested != Some(false)).then(iso::now);
            m.updated = iso::now();
            applied(op, Some(&m.id.clone()))
        }
        LinkOpType::ArchiveCandidate => {
            let i = match resolve_target(marks) {
                Ok(i) => i,
                Err(r) => return r,
            };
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
    /// `(client_id, op_id)` of the applied trigger_master so shutdown can revoke it if undispatched
    pub master_trigger_op: Option<(String, String)>,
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
    if dir.join(LINK_PENDING).exists() {
        crate::app::file_tx::with_project_write_lock(dir, || recover_pending_link_commit_under_app_lock(dir))?;
    }
    preflight_writable_schema(dir, RECEIPTS)?;
    let f = ProjectFiles::new(dir);
    let revision = |app: &SongApp| state_of_open(dir, app, None).map(|s| s.revision).unwrap_or_default();
    let Some(receipts_file) = read_receipts(&f) else {
        return Ok(OpenOutcome { response: refuse_all(request, "receipts_unreadable", revision(app)), master_requested: false, master_trigger_op: None, applied: 0 });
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
        app.settings.clone(),
        app.archived.clone(),
        app.pending_unarchive.clone(),
    );
    let mut batch_start_epochs: HashMap<String, u64> = app
        .marks
        .iter()
        .map(|m| (m.id.clone(), app.mark_external_epoch(&m.id)))
        .collect();
    app.reconcile_marks_from_disk();
    let mut order_with_deleted: Vec<(String, f64)> = app
        .marks
        .iter()
        .map(|m| (m.id.clone(), m.start))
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
    let mut staged_prov_created: HashMap<usize, Option<String>> = HashMap::new();
    let mut staged_prov_occupied: HashMap<usize, bool> = HashMap::new();
    let mut reserved_ids: BTreeSet<String> = BTreeSet::new();
    let mut staged_adds: Vec<(usize, String, bool, u64)> = Vec::new();
    let mut staged_mark_ops: Vec<(usize, String, u64)> = Vec::new();
    let mut deferred_deletes: Vec<(usize, Mark)> = Vec::new();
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
        let op = match resolve_op_alias(raw_op, &aliases, &app.marks, |id| current_gen(id, &in_batch_gens)) {
            Ok(resolved) => resolved,
            Err(reason) => {
                out.push(rejected(raw_op, raw_op.mark_id.as_deref(), reason));
                continue;
            }
        };
        if app.marks_unreadable {
            out.push(rejected(&op, op.mark_id.as_deref(), "marks_unreadable"));
            continue;
        }
        let prov_occupied = raw_op.op_type == LinkOpType::AddMark
            && raw_op
                .mark_id
                .as_deref()
                .is_some_and(|pid| app.marks.iter().any(|m| m.id == pid));
        let prov_occupant_created = if raw_op.op_type == LinkOpType::AddMark {
            raw_op.mark_id.as_deref().and_then(|pid| {
                let mut iter = app.marks.iter().filter(|m| m.id == pid);
                let first = iter.next()?;
                iter.next().is_none().then(|| first.created.clone())
            })
        } else {
            None
        };
        let out_idx = out.len();
        let mut stage = OpenStage {
            out_idx,
            reserved_ids: &mut reserved_ids,
            staged_adds: &mut staged_adds,
            staged_mark_ops: &mut staged_mark_ops,
            order_with_deleted: &mut order_with_deleted,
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
            let coalesced_to_other = raw_op.op_type == LinkOpType::AddMark
                && prov_occupied
                && raw_op.mark_id.as_deref() != r.mark_id.as_deref();
            let prov_created = coalesced_to_other.then_some(prov_occupant_created).flatten();
            let prov_gen = coalesced_to_other
                .then(|| raw_op.mark_id.as_deref().map(|pid| current_gen(pid, &in_batch_gens)))
                .flatten();
            let mark_gen = r.mark_id.as_deref().map_or(0, |id| current_gen(id, &in_batch_gens));
            let op_meta = OpMeta {
                op_type: raw_op.op_type,
                prov_id: (raw_op.op_type == LinkOpType::AddMark).then(|| raw_op.mark_id.clone()).flatten(),
                created: created.clone(),
                prov_created: prov_created.clone(),
                prov_gen,
                mark_gen,
                prov_occupied,
                seq,
            };
            staged_created.insert(out_idx, created.clone());
            staged_prov_created.insert(out_idx, prov_created);
            staged_prov_occupied.insert(out_idx, prov_occupied);
            provisional.insert(raw_op.op_id.clone(), (out_idx, op_meta, r.mark_id.clone()));
            record_fresh_add_alias(
                raw_op,
                r.mark_id.as_deref(),
                mark_gen,
                created.as_deref(),
                prov_occupied,
                seq,
                &mut aliases,
            );
            if raw_op.op_type == LinkOpType::DeleteMark {
                if let Some(id) = r.mark_id.as_deref() {
                    invalidate_aliases_for(&mut aliases, id);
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
    #[allow(clippy::type_complexity)]
    let restore_rollback = |app: &mut SongApp,
                            rollback: (
        Vec<Mark>,
        Vec<Mark>,
        bool,
        std::collections::BTreeMap<String, String>,
        std::collections::BTreeMap<String, String>,
        Option<String>,
        BTreeSet<String>,
        std::collections::BTreeMap<String, u64>,
        BTreeSet<String>,
        Option<String>,
        bool,
        std::collections::BTreeMap<String, u64>,
        Option<crate::app::DeletedMark>,
        crate::app::UndoStack,
        bool,
        bool,
        Option<Text>,
        u64,
        bool,
        Vec<String>,
        Vec<String>,
        BTreeSet<String>,
        std::collections::BTreeMap<String, (Option<Mark>, Option<String>)>,
        std::collections::BTreeMap<String, Option<Mark>>,
        std::collections::BTreeMap<String, Option<String>>,
        std::collections::BTreeMap<String, crate::app::StrengthBaseline>,
        AppSettingsFile,
        BTreeSet<String>,
        std::collections::BTreeMap<String, Option<String>>,
    )| {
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
            settings,
            archived,
            pending_unarchive,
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
        app.settings = settings;
        app.archived = archived;
        app.pending_unarchive = pending_unarchive;
    };
    let had_preexisting_unsaved = rollback.2;
    let staged_final: HashMap<String, Mark> = app.marks.iter().map(|m| (m.id.clone(), m.clone())).collect();
    if app.marks_unreadable && (needs_flush || !staged_renders.is_empty() || staged_master.is_some()) {
        app.reload_marks();
    }
    #[allow(clippy::large_enum_variant)]
    enum OpenCommitPhase {
        MarksFlushFailed,
        NoOps {
            marks_decode_failed: bool,
        },
        Committed {
            marks_published: bool,
            marks_decode_failed: bool,
            prepared_archive: Option<crate::app::marks::PreparedLinkArchive>,
            actual_deletes: Vec<(usize, Mark)>,
            ready_renders: Vec<(String, Option<String>, String)>,
            master_requested: bool,
            master_trigger_op: Option<(String, String)>,
            applied_count: usize,
        },
        Failed {
            err: CoreError,
            restored_all: bool,
            app_landed: bool,
        },
    }
    let phase_res = match crate::app::file_tx::with_project_write_lock(dir, || -> Result<OpenCommitPhase> {
        let marks_write_attempted = needs_flush || !staged_renders.is_empty() || staged_master.is_some();
        let mut marks_write: Option<crate::app::file_tx::WriteBytes> = None;
        let mut marks_checked_ok = false;
        let mut marks_decode_failed = false;
        if marks_write_attempted {
            match app.prepare_marks_write_under_lock(needs_flush) {
                crate::app::PreparedMarksWrite::NoChange => {
                    marks_checked_ok = true;
                }
                crate::app::PreparedMarksWrite::Ready(wb) => {
                    marks_write = Some(wb);
                    marks_checked_ok = true;
                }
                crate::app::PreparedMarksWrite::DecodeError => {
                    if needs_flush {
                        return Ok(OpenCommitPhase::MarksFlushFailed);
                    }
                    marks_decode_failed = true;
                    for (out_idx, mid, _) in staged_renders.drain(..) {
                        out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), "marks_unreadable");
                    }
                    if let Some(out_idx) = staged_master.take() {
                        out[out_idx] = rejected(&request.ops[out_idx], None, "marks_unreadable");
                    }
                }
                crate::app::PreparedMarksWrite::WriteError => {
                    if needs_flush {
                        return Ok(OpenCommitPhase::MarksFlushFailed);
                    }
                    for (out_idx, mid, _) in staged_renders.drain(..) {
                        out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), "save_failed");
                    }
                    if let Some(out_idx) = staged_master.take() {
                        out[out_idx] = rejected(&request.ops[out_idx], None, "save_failed");
                    }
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
        let mut actual_deletes: Vec<(usize, Mark)> = Vec::new();
        for (out_idx, snap) in deferred_deletes {
            if app.marks.iter().any(|cur| cur.id == snap.id) {
                out[out_idx] = rejected(&request.ops[out_idx], Some(&snap.id), "mark_changed");
            } else {
                let rank = order_with_deleted
                    .iter()
                    .position(|(mid, _)| mid == &snap.id)
                    .map_or(1, |i| i + 1);
                actual_deletes.push((rank, snap));
            }
        }
        let archive_cids: Vec<String> = staged_archives.iter().map(|(_, _, cid)| cid.clone()).collect();
        let render_mids: Vec<String> = staged_renders.iter().map(|(_, mid, _)| mid.clone()).collect();
        let mut accepted_archive_indices: HashMap<String, usize> = HashMap::new();
        let mut prepared_archive: Option<crate::app::marks::PreparedLinkArchive> = None;
        if !archive_cids.is_empty() || !render_mids.is_empty() {
            match app.prepare_archive_link_batch_under_lock(dir, &archive_cids, &render_mids, marks_checked_ok) {
                Ok(prep) => {
                    for (out_idx, mid, cid) in staged_archives {
                        if let Some(reason) = prep.rejections.get(&cid) {
                            out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), reason);
                        } else {
                            accepted_archive_indices
                                .entry(cid)
                                .and_modify(|max_idx| *max_idx = (*max_idx).max(out_idx))
                                .or_insert(out_idx);
                        }
                    }
                    prepared_archive = Some(prep);
                }
                Err(reason) => {
                    for (out_idx, mid, _) in staged_archives {
                        out[out_idx] = rejected(&request.ops[out_idx], Some(&mid), reason);
                    }
                }
            }
        }
        let mut ready_renders: Vec<(String, Option<String>, String)> = Vec::new();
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
                    let cid = format!("cards-{mid}");
                    let later_archive = accepted_archive_indices
                        .get(&cid)
                        .is_some_and(|&a_idx| a_idx > out_idx);
                    let tok = prepared_archive
                        .as_ref()
                        .and_then(|prep| {
                            if later_archive {
                                prep.pre_tokens.get(&mid).cloned().flatten()
                            } else {
                                prep.post_tokens.get(&mid).cloned().flatten()
                            }
                        });
                    ready_renders.push((mid, tok, request.ops[out_idx].op_id.clone()));
                }
            }
        }
        let mut master_requested = false;
        let mut master_trigger_op: Option<(String, String)> = None;
        if let Some(out_idx) = staged_master {
            if master_busy || app.has_pending_renders() || !ready_renders.is_empty() {
                out[out_idx] = rejected(&request.ops[out_idx], None, "busy");
            } else {
                master_requested = true;
                master_trigger_op = Some((request.client_id.clone(), request.ops[out_idx].op_id.clone()));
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
                    prov_created: staged_prov_created.remove(&out_idx).flatten(),
                    prov_occupied: staged_prov_occupied.remove(&out_idx).unwrap_or(false),
                });
            }
        }
        let applied_count = applied_entries.len();
        if applied_count == 0 {
            return Ok(OpenCommitPhase::NoOps { marks_decode_failed });
        }
        let marks_receipts: Vec<AppliedReceipt> = applied_entries
            .iter()
            .filter(|e| !matches!(e.op_type, LinkOpType::ArchiveCandidate | LinkOpType::TriggerRender | LinkOpType::TriggerMaster))
            .cloned()
            .collect();
        let app_receipts: Vec<AppliedReceipt> = applied_entries
            .iter()
            .filter(|e| e.op_type == LinkOpType::ArchiveCandidate)
            .cloned()
            .collect();
        let pending_triggers: Vec<PendingTrigger> = applied_entries
            .iter()
            .filter(|e| matches!(e.op_type, LinkOpType::TriggerRender | LinkOpType::TriggerMaster))
            .map(|e| PendingTrigger {
                op_id: e.op_id.clone(),
                op_type: e.op_type,
                mark_id: e.mark_id.clone(),
            })
            .collect();
        if marks_receipts.is_empty() && ready_renders.is_empty() && !master_requested && !had_preexisting_unsaved {
            marks_write = None;
        }
        let app_write = prepared_archive.as_ref().and_then(|prep| prep.write_bytes.as_ref());
        match commit_prepared_link_batch_under_app_lock(
            dir,
            &request.client_id,
            marks_write.as_ref(),
            app_write,
            marks_receipts,
            app_receipts,
            pending_triggers,
            &applied_entries,
        )? {
            CommitOutcome::Committed { marks_published, .. } => Ok(OpenCommitPhase::Committed {
                marks_published,
                marks_decode_failed,
                prepared_archive,
                actual_deletes,
                ready_renders,
                master_requested,
                master_trigger_op,
                applied_count,
            }),
            CommitOutcome::Failed { err, restored_all, app_landed } => Ok(OpenCommitPhase::Failed {
                err,
                restored_all,
                app_landed,
            }),
        }
    }) {
        Ok(phase) => phase,
        Err(err) => {
            restore_rollback(app, rollback);
            app.reconcile_marks_from_disk();
            app.after_marks_changed();
            app.sync_deck_if_needed(deck);
            return Err(write_failed(&f, "marks.json", err));
        }
    };
    match phase_res {
        OpenCommitPhase::MarksFlushFailed => {
            restore_rollback(app, rollback);
            app.reload_marks();
            app.after_marks_changed();
            app.sync_deck_if_needed(deck);
            Err(CoreError::io(f.path("marks.json"), std::io::Error::other("marks.json was not written: the phone's changes were taken back")))
        }
        OpenCommitPhase::NoOps { marks_decode_failed } => {
            if needs_flush {
                restore_rollback(app, rollback);
            }
            if marks_decode_failed {
                app.reload_marks();
            } else {
                app.reconcile_marks_from_disk();
            }
            app.after_marks_changed();
            app.sync_deck_if_needed(deck);
            Ok(OpenOutcome {
                response: LinkOpBatchResponse { receipts: out, revision: revision(app), extra: Extra::new() },
                master_requested: false,
                master_trigger_op: None,
                applied: 0,
            })
        }
        OpenCommitPhase::Failed { err, restored_all, app_landed } => {
            if restored_all {
                restore_rollback(app, rollback);
            }
            if app_landed {
                app.reload("app.json", deck);
            }
            app.reconcile_marks_from_disk();
            app.after_marks_changed();
            app.sync_deck_if_needed(deck);
            Err(write_failed(&f, RECEIPTS, err))
        }
        OpenCommitPhase::Committed {
            marks_published,
            marks_decode_failed,
            prepared_archive,
            actual_deletes,
            ready_renders,
            master_requested,
            master_trigger_op,
            applied_count,
        } => {
            if marks_published {
                app.finish_prepared_marks_write();
            } else if marks_decode_failed {
                app.reload_marks();
            }
            if let Some(prep) = prepared_archive {
                if prep.skipped_chosen {
                    app.reconcile_marks_from_disk();
                }
                app.finish_prepared_link_archive(prep);
            }
            if !actual_deletes.is_empty() {
                app.finish_deleted_marks(actual_deletes, deferred_delete_open_id, deck);
                app.after_marks_changed();
                app.sync_deck_if_needed(deck);
            }
            for (mid, tok, op_id) in ready_renders {
                app.schedule_render_with_archive_token(&mid, tok);
                app.record_undispatched_link_render(&mid, &request.client_id, &op_id);
            }
            Ok(OpenOutcome {
                response: LinkOpBatchResponse { receipts: out, revision: revision(app), extra: Extra::new() },
                master_requested,
                master_trigger_op,
                applied: applied_count,
            })
        }
    }
}

struct OpenStage<'a> {
    out_idx: usize,
    reserved_ids: &'a mut BTreeSet<String>,
    staged_adds: &'a mut Vec<(usize, String, bool, u64)>,
    staged_mark_ops: &'a mut Vec<(usize, String, u64)>,
    order_with_deleted: &'a mut Vec<(String, f64)>,
    deferred_deletes: &'a mut Vec<(usize, Mark)>,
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

#[allow(clippy::too_many_arguments)]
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
            if was_new {
                if let Some(inserted_start) = app.mark(&saved).map(|x| x.start) {
                    let insert_at = stage
                        .order_with_deleted
                        .iter()
                        .position(|(_, s)| *s > inserted_start)
                        .unwrap_or(stage.order_with_deleted.len());
                    stage.order_with_deleted.insert(insert_at, (saved.clone(), inserted_start));
                }
            }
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
            let old_start = stage.order_with_deleted.iter().find(|(mid, _)| mid == &id).map(|(_, s)| *s);
            app.update_mark(&id, |m| update_fields(m, op, max_dur));
            if let Some(new_start) = app.mark(&id).map(|m| m.start) {
                if let Some(entry) = stage.order_with_deleted.iter_mut().find(|(mid, _)| mid == &id) {
                    entry.1 = new_start;
                }
                if old_start.is_some_and(|os| os != new_start)
                    && !stage.order_with_deleted.windows(2).all(|w| w[0].1 <= w[1].1)
                {
                    stage.order_with_deleted.sort_by(|a, b| a.1.total_cmp(&b.1));
                }
            }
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
            app.marks_dirty = true;
            app.session_dirty = true;
            stage.reserved_ids.insert(id.clone());
            stage.deferred_deletes.push((stage.out_idx, snap));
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
                    crate::app::file_tx::with_project_write_lock(&dir, || {
                        persist_receipts_under_app_lock(
                            &dir,
                            "phone",
                            &[AppliedReceipt {
                                op_id: format!("t{i}"),
                                mark_id: Some("a".into()),
                                op_type: LinkOpType::UpdateMark,
                                prov_id: None,
                                created: None,
                                prov_created: None,
                                prov_occupied: false,
                            }],
                            None,
                            false,
                        )
                    })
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
                        // Replace A externally via two closed Link batches (delete, then re-add same id at 1.6..1.7).
                        let _ = apply_closed(
                            &root,
                            &mk_req(vec![serde_json::json!({"op_id": "del-a", "type": "delete_mark", "mark_id": "a"})]),
                        )
                        .unwrap()
                        .unwrap();
                        let _ = apply_closed(
                            &root,
                            &mk_req(vec![serde_json::json!({"op_id": "add-a", "type": "add_mark", "mark_id": "a", "start": 1.6, "end": 1.7, "note": "new A"})]),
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

    #[test]
    fn r12_p1_1_replay_and_closed_batch_protect_replaced_or_unrelated_marks() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r12-p1-1");
        let mk_req = |client: &str, ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": client, "ops": ops})).unwrap()
        };
        for closed in [false, true] {
            // (a) X adds d@0.5, Y deletes d and creates new d@1.6, replay [x: add d@0.5, fresh: delete d].
            let root_a = temp.path().join(format!("a-{closed}"));
            let fa = write_link_project(&root_a, vec![make_link_test_mark("a", 0.1, 0.2, "A")]);
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            if !closed {
                app.open(&root_a, &mut deck).unwrap();
            }
            let r1 = if closed {
                apply_closed(&root_a, &mk_req("x", vec![serde_json::json!({"op_id":"add-d","type":"add_mark","mark_id":"d","start":0.5,"end":0.6,"note":"old-d"})])).unwrap().unwrap()
            } else {
                apply_open(&mut app, &mut deck, &root_a, &mk_req("x", vec![serde_json::json!({"op_id":"add-d","type":"add_mark","mark_id":"d","start":0.5,"end":0.6,"note":"old-d"})]), false).unwrap().response
            };
            assert_eq!(r1.receipts[0].mark_id.as_deref(), Some("d"));
            let _ = apply_closed(
                &root_a,
                &mk_req("y", vec![serde_json::json!({"op_id":"del-d","type":"delete_mark","mark_id":"d"})]),
            )
            .unwrap()
            .unwrap();
            let _ = apply_closed(
                &root_a,
                &mk_req("y", vec![serde_json::json!({"op_id":"new-d","type":"add_mark","mark_id":"d","start":1.6,"end":1.7,"note":"new-d"})]),
            )
            .unwrap()
            .unwrap();
            if !closed {
                app.reconcile_marks_from_disk();
            }
            let r2 = if closed {
                apply_closed(
                    &root_a,
                    &mk_req(
                        "x",
                        vec![
                            serde_json::json!({"op_id":"add-d","type":"add_mark","mark_id":"d","start":0.5,"end":0.6}),
                            serde_json::json!({"op_id":"x-del","type":"delete_mark","mark_id":"d"}),
                        ],
                    ),
                )
                .unwrap()
                .unwrap()
            } else {
                apply_open(
                    &mut app,
                    &mut deck,
                    &root_a,
                    &mk_req(
                        "x",
                        vec![
                            serde_json::json!({"op_id":"add-d","type":"add_mark","mark_id":"d","start":0.5,"end":0.6}),
                            serde_json::json!({"op_id":"x-del","type":"delete_mark","mark_id":"d"}),
                        ],
                    ),
                    false,
                )
                .unwrap()
                .response
            };
            assert_eq!(r2.receipts[0].status, "duplicate", "a-{closed}: {:?}", r2.receipts);
            assert_eq!(r2.receipts[1].status, "rejected", "a-{closed}: {:?}", r2.receipts);
            assert_eq!(r2.receipts[1].reason.as_deref(), Some("mark_changed"), "a-{closed}: {:?}", r2.receipts);
            let da = fa.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(da.marks.iter().find(|m| m.id == "d").unwrap().note, "new-d");

            // (b) X adds d@0.1 (coalesced onto a), Y creates real d@1.6, replay [x: add d@0.1, fresh: delete d].
            let root_b = temp.path().join(format!("b-{closed}"));
            let fb = write_link_project(&root_b, vec![make_link_test_mark("a", 0.1, 0.2, "A")]);
            let mut app_b = SongApp::new();
            let mut deck_b = crate::app::test_support::deck();
            if !closed {
                app_b.open(&root_b, &mut deck_b).unwrap();
            }
            let rb1 = if closed {
                apply_closed(&root_b, &mk_req("x", vec![serde_json::json!({"op_id":"coal-d","type":"add_mark","mark_id":"d","start":0.1,"end":0.2})])).unwrap().unwrap()
            } else {
                apply_open(&mut app_b, &mut deck_b, &root_b, &mk_req("x", vec![serde_json::json!({"op_id":"coal-d","type":"add_mark","mark_id":"d","start":0.1,"end":0.2})]), false).unwrap().response
            };
            assert_eq!(rb1.receipts[0].mark_id.as_deref(), Some("a"));
            let _ = apply_closed(
                &root_b,
                &mk_req("y", vec![serde_json::json!({"op_id":"y-d","type":"add_mark","mark_id":"d","start":1.6,"end":1.7,"note":"y-d"})]),
            )
            .unwrap()
            .unwrap();
            if !closed {
                app_b.reconcile_marks_from_disk();
            }
            let rb2 = if closed {
                apply_closed(
                    &root_b,
                    &mk_req(
                        "x",
                        vec![
                            serde_json::json!({"op_id":"coal-d","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                            serde_json::json!({"op_id":"x-del-b","type":"delete_mark","mark_id":"d"}),
                        ],
                    ),
                )
                .unwrap()
                .unwrap()
            } else {
                apply_open(
                    &mut app_b,
                    &mut deck_b,
                    &root_b,
                    &mk_req(
                        "x",
                        vec![
                            serde_json::json!({"op_id":"coal-d","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                            serde_json::json!({"op_id":"x-del-b","type":"delete_mark","mark_id":"d"}),
                        ],
                    ),
                    false,
                )
                .unwrap()
                .response
            };
            assert_eq!(rb2.receipts[0].status, "duplicate", "b-{closed}: {:?}", rb2.receipts);
            assert_eq!(rb2.receipts[1].status, "rejected", "b-{closed}: {:?}", rb2.receipts);
            assert_eq!(rb2.receipts[1].reason.as_deref(), Some("mark_changed"), "b-{closed}: {:?}", rb2.receipts);
            let db = fb.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(db.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "d"]);
            assert_eq!(db.marks.iter().find(|m| m.id == "d").unwrap().note, "y-d");

            // (c) [add d at a, delete a, add a elsewhere, delete d] reserves 'a' and invalidates 'd->a'.
            let root_c = temp.path().join(format!("c-{closed}"));
            let fc = write_link_project(&root_c, vec![make_link_test_mark("a", 0.1, 0.2, "A")]);
            let mut app_c = SongApp::new();
            let mut deck_c = crate::app::test_support::deck();
            if !closed {
                app_c.open(&root_c, &mut deck_c).unwrap();
            }
            let ops_c = vec![
                serde_json::json!({"op_id":"c1","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                serde_json::json!({"op_id":"c2","type":"delete_mark","mark_id":"a"}),
                serde_json::json!({"op_id":"c3","type":"add_mark","mark_id":"a","start":1.6,"end":1.7,"note":"replacement"}),
                serde_json::json!({"op_id":"c4","type":"delete_mark","mark_id":"d"}),
            ];
            let rc = if closed {
                apply_closed(&root_c, &mk_req("p", ops_c)).unwrap().unwrap()
            } else {
                apply_open(&mut app_c, &mut deck_c, &root_c, &mk_req("p", ops_c), false).unwrap().response
            };
            let fresh_id = rc.receipts[2].mark_id.as_deref().unwrap().to_string();
            assert_ne!(fresh_id, "a", "c-{closed}");
            assert_eq!(rc.receipts[3].status, "rejected", "c-{closed}: {:?}", rc.receipts);
            assert_eq!(rc.receipts[3].reason.as_deref(), Some("mark_changed"), "c-{closed}: {:?}", rc.receipts);
            let dc = fc.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(dc.marks.len(), 1, "c-{closed}");
            assert_eq!(dc.marks[0].id, fresh_id);
            assert_eq!(dc.marks[0].note, "replacement");
        }
    }

    #[test]
    fn r12_p1_2_schema_v2_and_late_receipt_failures_recover_cleanly() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r12-p1-2");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        for closed in [false, true] {
            // (a) schema_version: 2 receipts refuse before mutating marks.json.
            let root_v2 = temp.path().join(format!("v2-{closed}"));
            let fv2 = write_link_project(&root_v2, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
            std::fs::write(root_v2.join(RECEIPTS), br#"{"schema_version":2,"applied_ops":{}}"#).unwrap();
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            if !closed {
                app.open(&root_v2, &mut deck).unwrap();
            }
            let add_move = mk_req(vec![
                serde_json::json!({"op_id":"am1","type":"add_mark","mark_id":"m","start":0.5,"end":0.6}),
                serde_json::json!({"op_id":"am2","type":"update_mark","mark_id":"m","start":0.9,"end":1.0}),
            ]);
            for _ in 0..2 {
                let res = if closed {
                    apply_closed(&root_v2, &add_move).map(|_| ())
                } else {
                    apply_open(&mut app, &mut deck, &root_v2, &add_move, false).map(|_| ())
                };
                assert!(res.is_err(), "v2-{closed}");
            }
            let del_req = mk_req(vec![serde_json::json!({"op_id":"del-a","type":"delete_mark","mark_id":"a"})]);
            let del_res = if closed {
                apply_closed(&root_v2, &del_req).map(|_| ())
            } else {
                apply_open(&mut app, &mut deck, &root_v2, &del_req, false).map(|_| ())
            };
            assert!(del_res.is_err(), "v2-del-{closed}");
            let dv2 = fv2.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(dv2.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a"]);

            // (b) Late receipt failure without concurrent edit rolls back cleanly and retry applies once.
            let root_rb = temp.path().join(format!("rb-{closed}"));
            let frb = write_link_project(&root_rb, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
            let mut app_rb = SongApp::new();
            let mut deck_rb = crate::app::test_support::deck();
            if !closed {
                app_rb.open(&root_rb, &mut deck_rb).unwrap();
            }
            set_fail_before_receipts(&root_rb, true);
            let err_rb = if closed {
                apply_closed(&root_rb, &add_move).map(|_| ())
            } else {
                apply_open(&mut app_rb, &mut deck_rb, &root_rb, &add_move, false).map(|_| ())
            };
            assert!(err_rb.is_err(), "rb-{closed}");
            assert!(!root_rb.join(LINK_PENDING).exists(), "rb-{closed}: journal must clear on clean rollback");
            let drb = frb.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(drb.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a"]);
            let ok_rb = if closed {
                apply_closed(&root_rb, &add_move).unwrap().unwrap()
            } else {
                apply_open(&mut app_rb, &mut deck_rb, &root_rb, &add_move, false).unwrap().response
            };
            assert_eq!(ok_rb.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
            let drb2 = frb.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(drb2.marks.len(), 2, "rb-{closed}");
            assert!((drb2.marks.iter().find(|m| m.id == "m").unwrap().start - 0.9).abs() < 1e-6);

            // (c) Late receipt failure WITH concurrent edit on C preserves C and recovers receipts on reopen.
            let root_rec = temp.path().join(format!("rec-{closed}"));
            let frec = write_link_project(
                &root_rec,
                vec![make_link_test_mark("a", 0.1, 0.2, "orig"), make_link_test_mark("c", 1.5, 1.6, "c-old")],
            );
            let mut app_rec = SongApp::new();
            let mut deck_rec = crate::app::test_support::deck();
            if !closed {
                app_rec.open(&root_rec, &mut deck_rec).unwrap();
            }
            let hook_path = root_rec.join("marks.json");
            set_after_marks_hook(&root_rec, move |_| {
                let mut disk: MarksFile = serde_json::from_slice(&std::fs::read(&hook_path).unwrap()).unwrap();
                disk.marks.iter_mut().find(|m| m.id == "c").unwrap().note = "concurrent-c".into();
                std::fs::write(&hook_path, serde_json::to_vec(&disk).unwrap()).unwrap();
            });
            set_fail_before_receipts(&root_rec, true);
            let err_rec = if closed {
                apply_closed(&root_rec, &add_move).map(|_| ())
            } else {
                apply_open(&mut app_rec, &mut deck_rec, &root_rec, &add_move, false).map(|_| ())
            };
            assert!(err_rec.is_err(), "rec-{closed}");
            assert!(root_rec.join(LINK_PENDING).exists(), "rec-{closed}: journal must remain when rollback cannot safely revert");
            let mid_disk = frec.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(mid_disk.marks.iter().find(|m| m.id == "c").unwrap().note, "concurrent-c");

            // Reopening recovers .link-pending.json into .mobile_receipts.json while keeping concurrent C.
            let mut app_reopen = SongApp::new();
            let mut deck_reopen = crate::app::test_support::deck();
            app_reopen.open_with_force(&root_rec, &mut deck_reopen, true).unwrap();
            assert!(!root_rec.join(LINK_PENDING).exists(), "rec-{closed}: journal cleared after recovery");
            let rc_after = read_receipts(&frec).unwrap();
            assert_eq!(rc_after.applied_ops.get("phone:am1").map(String::as_str), Some("m"));
            assert_eq!(rc_after.applied_ops.get("phone:am2").map(String::as_str), Some("m"));

            // Replaying original add+move returns duplicates and creates no extra marker.
            let replay = if closed {
                apply_closed(&root_rec, &add_move).unwrap().unwrap()
            } else {
                apply_open(&mut app_reopen, &mut deck_reopen, &root_rec, &add_move, false).unwrap().response
            };
            assert_eq!(replay.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["duplicate", "duplicate"]);
            let final_disk = frec.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(final_disk.marks.len(), 3, "rec-{closed}");
            assert_eq!(final_disk.marks.iter().find(|m| m.id == "c").unwrap().note, "concurrent-c");
        }
    }

    #[test]
    fn r12_p1_4_prune_keeps_committed_snapshot_when_pending_delete_not_on_disk() {
        let mut app = SongApp::new();
        let a = make_link_test_mark("a", 0.1, 0.2, "");
        let b = make_link_test_mark("b", 0.5, 0.6, "");
        let c = make_link_test_mark("c", 1.0, 1.1, "ext-c");
        app.marks = vec![a.clone(), c.clone()];
        app.marks_on_disk = vec![a, b.clone(), c];
        app.marks_dirty = true;
        app.committed_renders.insert("b".into(), (Some(b.clone()), Some("tok-b".into())));
        app.requested_renders.insert("b".into(), Some(b));
        app.queued_archive_tokens.insert("b".into(), Some("tok-b".into()));
        app.render_again.push("b".into());
        app.scheduled_renders.push("b".into());
        app.render_after_stop.insert("b".into());

        app.prune_externally_changed_renders(&BTreeSet::new());

        assert!(app.committed_renders.contains_key("b"));
        assert_eq!(app.queued_archive_tokens.get("b").cloned().flatten().as_deref(), Some("tok-b"));
        assert!(!app.requested_renders.contains_key("b"));
        assert!(!app.render_again.iter().any(|x| x == "b"));
        assert!(!app.scheduled_renders.iter().any(|x| x == "b"));
        assert!(!app.render_after_stop.contains("b"));

        let drained = app.take_committed_pending_render_queue();
        assert_eq!(drained.len(), 1);
        assert_eq!(drained[0].0, "b");
        assert_eq!(drained[0].2.as_deref(), Some("tok-b"));
    }

    #[test]
    fn r12_p2_2_same_batch_render_and_archive_respect_causal_order() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r12-p2-2");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        for render_first in [true, false] {
            let root = temp.path().join(if render_first { "render-then-arch" } else { "arch-then-render" });
            write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
            std::fs::create_dir_all(root.join("candidates")).unwrap();
            std::fs::write(root.join("candidates/cards-a.wav"), b"wav").unwrap();
            ProjectFiles::new(&root)
                .write(
                    "candidates.json",
                    &serde_json::json!({"schema_version":1,"candidates":[{"id":"cards-a","mark_id":"a","file":"candidates/cards-a.wav","label":"Fix","created":iso::now()}]}),
                )
                .unwrap();
            std::fs::write(
                root.join("app.json"),
                br#"{"schema_version":1,"lyrics_offset":0.0,"archived_candidates":["cards-a"],"archive_tokens":{"cards-a":"tok-old"}}"#,
            )
            .unwrap();
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            app.open(&root, &mut deck).unwrap();
            let ops = if render_first {
                vec![
                    serde_json::json!({"op_id":"r","type":"trigger_render","mark_id":"a"}),
                    serde_json::json!({"op_id":"ar","type":"archive_candidate","mark_id":"a","candidate_id":"cards-a"}),
                ]
            } else {
                vec![
                    serde_json::json!({"op_id":"ar","type":"archive_candidate","mark_id":"a","candidate_id":"cards-a"}),
                    serde_json::json!({"op_id":"r","type":"trigger_render","mark_id":"a"}),
                ]
            };
            let res = apply_open(&mut app, &mut deck, &root, &mk_req(ops), false).unwrap();
            assert_eq!(res.response.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
            assert_eq!(app.take_engine_requests().len(), 1);
            let tok = app.rendering_archive_token.clone().flatten();
            let _ = crate::app::file_tx::unarchive_candidate_on_disk_if_token(&root, "cards-a", tok.as_deref()).unwrap();
            assert_eq!(
                archived_in(&root).contains("cards-a"),
                render_first,
                "render_first={render_first} tok={tok:?}"
            );
        }
    }

    #[test]
    fn r12_p2_3_closed_archive_then_choose_rejects_archive() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r12-p2-3");
        let root = temp.path().join("song");
        let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "")]);
        std::fs::create_dir_all(root.join("candidates")).unwrap();
        std::fs::write(root.join("candidates/ca.wav"), b"wav").unwrap();
        ProjectFiles::new(&root)
            .write(
                "candidates.json",
                &serde_json::json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":"a","file":"candidates/ca.wav","label":"Fix","created":iso::now()}]}),
            )
            .unwrap();
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [
                {"op_id": "ar1", "type": "archive_candidate", "mark_id": "a", "candidate_id": "ca"},
                {"op_id": "ch1", "type": "choose_candidate", "mark_id": "a", "candidate_id": "ca"},
                {"op_id": "ar1", "type": "archive_candidate", "mark_id": "a", "candidate_id": "ca"}
            ]
        }))
        .unwrap();
        let res = apply_closed(&root, &req).unwrap().unwrap();
        assert_eq!(res.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["rejected", "applied", "rejected"]);
        assert_eq!(res.receipts[0].reason.as_deref(), Some("candidate_chosen"));
        assert_eq!(res.receipts[2].reason.as_deref(), Some("candidate_chosen"));
        assert!(archived_in(&root).is_empty());
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks[0].chosen_candidate_id.as_deref(), Some("ca"));
        assert!(!read_receipts(&f).unwrap().applied_ops.contains_key("phone:ar1"));
    }

    #[test]
    fn r12_p2_4_mixed_add_and_delete_preserves_equal_start_undo_order() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r12-p2-4");
        for add_first in [true, false] {
            let root = temp.path().join(if add_first { "add-first" } else { "del-first" });
            let f = write_link_project(
                &root,
                vec![
                    make_link_test_mark("a", 0.5, 0.6, "first"),
                    make_link_test_mark("b", 0.5, 0.8, "second"),
                ],
            );
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            app.open(&root, &mut deck).unwrap();
            let ops = if add_first {
                vec![
                    serde_json::json!({"op_id":"ax","type":"add_mark","mark_id":"x","start":0.1,"end":0.2}),
                    serde_json::json!({"op_id":"db","type":"delete_mark","mark_id":"b"}),
                ]
            } else {
                vec![
                    serde_json::json!({"op_id":"db","type":"delete_mark","mark_id":"b"}),
                    serde_json::json!({"op_id":"ax","type":"add_mark","mark_id":"x","start":0.1,"end":0.2}),
                ]
            };
            let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({"client_id":"phone","ops":ops})).unwrap();
            assert_eq!(apply_open(&mut app, &mut deck, &root, &req, false).unwrap().applied, 2);
            assert!(app.undo_step(&mut deck));
            assert_eq!(app.marks().iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["x", "a", "b"], "add_first={add_first}");
            assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["x", "a", "b"]);
        }
    }

    #[test]
    fn r12_p2_6_mark_gens_stay_bounded_and_compact_on_reload() {
        let mut r = Receipts::new(MobileReceiptsFile::default(), "phone");
        for i in 0..4000 {
            r.record_with_meta(&AppliedReceipt {
                op_id: format!("d-{i}"),
                mark_id: Some(format!("m-{i}")),
                op_type: LinkOpType::DeleteMark,
                prov_id: None,
                created: None,
                prov_created: None,
                prov_occupied: false,
            });
        }
        assert_eq!(r.file.applied_ops.len(), MAX_RECEIPTS);
        assert_eq!(r.file.extra.get(OP_META_KEY).and_then(Value::as_object).map_or(0, |m| m.len()), MAX_RECEIPTS);
        assert!(!r.file.extra.contains_key(MARK_GENS_KEY));

        // 1,500 add+delete pairs followed by 2,000 unrelated updates evict every add and prune mark_gens to 0.
        let mut r2 = Receipts::new(MobileReceiptsFile::default(), "phone");
        for i in 0..1500 {
            r2.record_with_meta(&AppliedReceipt {
                op_id: format!("a-{i}"),
                mark_id: Some(format!("k-{i}")),
                op_type: LinkOpType::AddMark,
                prov_id: Some(format!("k-{i}")),
                created: Some("2026-12-27T00:00:00Z".into()),
                prov_created: None,
                prov_occupied: false,
            });
            r2.record_with_meta(&AppliedReceipt {
                op_id: format!("del-{i}"),
                mark_id: Some(format!("k-{i}")),
                op_type: LinkOpType::DeleteMark,
                prov_id: None,
                created: None,
                prov_created: None,
                prov_occupied: false,
            });
        }
        assert!(r2.file.extra.get(MARK_GENS_KEY).and_then(Value::as_object).is_some_and(|m| !m.is_empty()));
        for i in 0..2000 {
            r2.record(&format!("u-{i}"), Some("unrelated"));
        }
        assert!(!r2.file.extra.contains_key(MARK_GENS_KEY));

        // Reload compacts stale unreferenced entries while preserving referenced add/legacy entries.
        let mut file = MobileReceiptsFile::default();
        file.applied_ops.insert("phone:keep".into(), "m-keep".into());
        file.applied_order.push_back("phone:keep".into());
        file.extra.insert(
            MARK_GENS_KEY.into(),
            serde_json::json!({"m-keep": 3, "m-stale": 9}),
        );
        let reloaded = Receipts::new(file, "phone");
        let gens = reloaded.file.extra.get(MARK_GENS_KEY).and_then(Value::as_object).unwrap();
        assert_eq!(gens.len(), 1);
        assert_eq!(gens.get("m-keep").and_then(Value::as_u64), Some(3));
    }

    #[test]
    fn r12_p1_2_mixed_rollback_and_undispatched_render_recovery() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r12-p1-2-mixed");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };

        // 1. Open batch [update a, trigger_render(a)] with concurrent edit to C + receipt failure:
        //    reopen recovers update a receipt, does NOT record trigger_render(a), so replay schedules render.
        let root_r = temp.path().join("render-recovery");
        let fr = write_link_project(
            &root_r,
            vec![make_link_test_mark("a", 0.1, 0.2, "old"), make_link_test_mark("c", 1.5, 1.6, "c-old")],
        );
        let mut app_r = SongApp::new();
        let mut deck_r = crate::app::test_support::deck();
        app_r.open(&root_r, &mut deck_r).unwrap();
        let hook_r = root_r.join("marks.json");
        set_after_marks_hook(&root_r, move |_| {
            let mut disk: MarksFile = serde_json::from_slice(&std::fs::read(&hook_r).unwrap()).unwrap();
            disk.marks.iter_mut().find(|m| m.id == "c").unwrap().note = "concurrent-c".into();
            std::fs::write(&hook_r, serde_json::to_vec(&disk).unwrap()).unwrap();
        });
        set_fail_before_receipts(&root_r, true);
        let batch_r = mk_req(vec![
            serde_json::json!({"op_id":"u-a","type":"update_mark","mark_id":"a","note":"new-a"}),
            serde_json::json!({"op_id":"tr-a","type":"trigger_render","mark_id":"a"}),
        ]);
        assert!(apply_open(&mut app_r, &mut deck_r, &root_r, &batch_r, false).is_err());
        assert!(!app_r.has_pending_renders());
        assert!(app_r.take_engine_requests().is_empty());

        let mut app_r2 = SongApp::new();
        let mut deck_r2 = crate::app::test_support::deck();
        app_r2.open_with_force(&root_r, &mut deck_r2, true).unwrap();
        assert!(!root_r.join(LINK_PENDING).exists());
        let rc_r = read_receipts(&fr).unwrap();
        assert_eq!(rc_r.applied_ops.get("phone:u-a").map(String::as_str), Some("a"));
        assert!(!rc_r.applied_ops.contains_key("phone:tr-a"), "undispatched render must not be receipted on recovery");
        let retry_r = apply_open(
            &mut app_r2,
            &mut deck_r2,
            &root_r,
            &mk_req(vec![serde_json::json!({"op_id":"tr-a","type":"trigger_render","mark_id":"a"})]),
            false,
        )
        .unwrap();
        assert_eq!(retry_r.response.receipts[0].status, "applied");
        assert_eq!(app_r2.take_engine_requests().len(), 1);
        assert_eq!(fr.read::<MarksFile>("marks.json").unwrap().marks.iter().find(|m| m.id == "c").unwrap().note, "concurrent-c");

        // 2. Open & closed batch [update a, archive_candidate(ca)] with concurrent edit to C + receipt failure:
        //    app.json must NOT be rolled back when marks.json changed externally; reopen recovers both receipts.
        for closed in [false, true] {
            let root_m = temp.path().join(format!("mixed-arch-{closed}"));
            let fm = write_link_project(
                &root_m,
                vec![make_link_test_mark("a", 0.1, 0.2, "old"), make_link_test_mark("c", 1.5, 1.6, "c-old")],
            );
            std::fs::create_dir_all(root_m.join("candidates")).unwrap();
            std::fs::write(root_m.join("candidates/ca.wav"), b"wav").unwrap();
            ProjectFiles::new(&root_m)
                .write(
                    "candidates.json",
                    &serde_json::json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":"a","file":"candidates/ca.wav","label":"Fix","created":iso::now()}]}),
                )
                .unwrap();
            let mut app_m = SongApp::new();
            let mut deck_m = crate::app::test_support::deck();
            if !closed {
                app_m.open(&root_m, &mut deck_m).unwrap();
            }
            let hook_m = root_m.join("marks.json");
            set_after_marks_hook(&root_m, move |_| {
                let mut disk: MarksFile = serde_json::from_slice(&std::fs::read(&hook_m).unwrap()).unwrap();
                disk.marks.iter_mut().find(|m| m.id == "c").unwrap().note = "concurrent-c".into();
                std::fs::write(&hook_m, serde_json::to_vec(&disk).unwrap()).unwrap();
            });
            set_fail_before_receipts(&root_m, true);
            let batch_m = mk_req(vec![
                serde_json::json!({"op_id":"mu-a","type":"update_mark","mark_id":"a","note":"new-a"}),
                serde_json::json!({"op_id":"ma-ca","type":"archive_candidate","mark_id":"a","candidate_id":"ca"}),
            ]);
            let res_m = if closed {
                apply_closed(&root_m, &batch_m).map(|_| ())
            } else {
                apply_open(&mut app_m, &mut deck_m, &root_m, &batch_m, false).map(|_| ())
            };
            assert!(res_m.is_err(), "mixed-{closed}");
            assert!(root_m.join(LINK_PENDING).exists(), "mixed-{closed}");
            assert!(archived_in(&root_m).contains("ca"), "mixed-{closed}: app.json must not roll back when marks.json diverged");
            assert_eq!(fm.read::<MarksFile>("marks.json").unwrap().marks.iter().find(|m| m.id == "c").unwrap().note, "concurrent-c");

            let mut app_m2 = SongApp::new();
            let mut deck_m2 = crate::app::test_support::deck();
            app_m2.open_with_force(&root_m, &mut deck_m2, true).unwrap();
            assert!(!root_m.join(LINK_PENDING).exists(), "mixed-{closed}");
            let replay = if closed {
                apply_closed(&root_m, &batch_m).unwrap().unwrap()
            } else {
                apply_open(&mut app_m2, &mut deck_m2, &root_m, &batch_m, false).unwrap().response
            };
            assert_eq!(replay.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["duplicate", "duplicate"]);
            assert!(archived_in(&root_m).contains("ca"));
            assert_eq!(fm.read::<MarksFile>("marks.json").unwrap().marks.iter().find(|m| m.id == "a").unwrap().note, "new-a");
            assert_eq!(fm.read::<MarksFile>("marks.json").unwrap().marks.iter().find(|m| m.id == "c").unwrap().note, "concurrent-c");
        }
    }

    #[test]
    fn r13_p1_1_committed_tx_in_receipts_never_rolls_back_on_leftover_journal() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r13-p1-1");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        let add_move = mk_req(vec![
            serde_json::json!({"op_id":"am1","type":"add_mark","mark_id":"d","start":0.5,"end":0.6}),
            serde_json::json!({"op_id":"am2","type":"update_mark","mark_id":"d","start":0.9,"end":1.0}),
        ]);
        for closed in [false, true] {
            // (a) Journal survives receipt publication (modeled by restoring journal alongside committed marks + receipts).
            let root = temp.path().join(format!("committed-{closed}"));
            let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            if !closed {
                app.open(&root, &mut deck).unwrap();
            }
            let captured_journal = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
            let cj = captured_journal.clone();
            let jpath = root.join(LINK_PENDING);
            set_after_receipts_hook(&root, move |_| {
                *cj.borrow_mut() = std::fs::read(&jpath).unwrap();
            });
            set_fail_journal_unlink(&root, true);
            let first = if closed {
                apply_closed(&root, &add_move).unwrap().unwrap()
            } else {
                apply_open(&mut app, &mut deck, &root, &add_move, false).unwrap().response
            };
            assert_eq!(first.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
            assert!(root.join(LINK_PENDING).exists(), "injected unlink failure left journal behind");
            assert_eq!(std::fs::read(root.join(LINK_PENDING)).unwrap(), *captured_journal.borrow());

            // Recovering via reopen must NOT roll back committed D, and retries return duplicate while keeping A and D.
            let mut app2 = SongApp::new();
            let mut deck2 = crate::app::test_support::deck();
            app2.open_with_force(&root, &mut deck2, true).unwrap();
            assert!(!root.join(LINK_PENDING).exists(), "recovery cleared leftover journal");
            let retry = if closed {
                apply_closed(&root, &add_move).unwrap().unwrap()
            } else {
                apply_open(&mut app2, &mut deck2, &root, &add_move, false).unwrap().response
            };
            assert_eq!(retry.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["duplicate", "duplicate"]);
            let disk = f.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(disk.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "d"]);
            assert!((disk.marks.iter().find(|m| m.id == "d").unwrap().start - 0.9).abs() < 1e-6);

            // (b) Failed journal unlink during recovery itself propagates error and stays retryable without rollback.
            let root_u = temp.path().join(format!("unlink-retry-{closed}"));
            let fu = write_link_project(&root_u, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
            let mut app_u = SongApp::new();
            let mut deck_u = crate::app::test_support::deck();
            if !closed {
                app_u.open(&root_u, &mut deck_u).unwrap();
            }
            set_fail_journal_unlink(&root_u, true);
            let _ = if closed {
                apply_closed(&root_u, &add_move).unwrap().unwrap()
            } else {
                apply_open(&mut app_u, &mut deck_u, &root_u, &add_move, false).unwrap().response
            };
            assert!(root_u.join(LINK_PENDING).exists());
            set_fail_journal_unlink(&root_u, true);
            assert!(recover_pending_link_commit(&root_u).is_err());
            assert!(root_u.join(LINK_PENDING).exists());
            assert_eq!(fu.read::<MarksFile>("marks.json").unwrap().marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "d"]);
            recover_pending_link_commit(&root_u).unwrap();
            assert!(!root_u.join(LINK_PENDING).exists());
            assert_eq!(fu.read::<MarksFile>("marks.json").unwrap().marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "d"]);

            // (c) Uncommitted journal (no tx_id in receipts) still rolls back cleanly and retry rebuilds A and D.
            let root_uc = temp.path().join(format!("uncommitted-{closed}"));
            let fuc = write_link_project(&root_uc, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
            let mut app_uc = SongApp::new();
            let mut deck_uc = crate::app::test_support::deck();
            if !closed {
                app_uc.open(&root_uc, &mut deck_uc).unwrap();
            }
            let snap_journal = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
            let sj = snap_journal.clone();
            let jp = root_uc.join(LINK_PENDING);
            let snap_marks = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
            let sm = snap_marks.clone();
            let mp = root_uc.join("marks.json");
            set_after_marks_hook(&root_uc, move |_| {
                *sj.borrow_mut() = std::fs::read(&jp).unwrap();
                *sm.borrow_mut() = std::fs::read(&mp).unwrap();
            });
            set_fail_before_receipts(&root_uc, true);
            assert!(if closed {
                apply_closed(&root_uc, &add_move).map(|_| ())
            } else {
                apply_open(&mut app_uc, &mut deck_uc, &root_uc, &add_move, false).map(|_| ())
            }.is_err());
            std::fs::write(root_uc.join(LINK_PENDING), &*snap_journal.borrow()).unwrap();
            std::fs::write(root_uc.join("marks.json"), &*snap_marks.borrow()).unwrap();
            let _ = std::fs::remove_file(root_uc.join(RECEIPTS));
            recover_pending_link_commit(&root_uc).unwrap();
            assert!(!root_uc.join(LINK_PENDING).exists());
            assert_eq!(fuc.read::<MarksFile>("marks.json").unwrap().marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a"]);
            let rebuilt = if closed {
                apply_closed(&root_uc, &add_move).unwrap().unwrap()
            } else {
                apply_open(&mut app_uc, &mut deck_uc, &root_uc, &add_move, false).unwrap().response
            };
            assert_eq!(rebuilt.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
            assert_eq!(fuc.read::<MarksFile>("marks.json").unwrap().marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "d"]);
        }
    }

    #[test]
    fn r13_p1_2_open_link_journals_before_publishing_marks_or_app() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r13-p1-2");
        let root = temp.path().join("open-add-move");
        let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
        std::fs::create_dir_all(root.join("candidates")).unwrap();
        std::fs::write(root.join("candidates/ca.wav"), b"wav").unwrap();
        ProjectFiles::new(&root)
            .write(
                "candidates.json",
                &serde_json::json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":"a","file":"candidates/ca.wav","label":"Fix","created":iso::now()}]}),
            )
            .unwrap();
        let before_marks = std::fs::read(root.join("marks.json")).unwrap();
        let before_app_exists = root.join("app.json").exists();

        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&root, &mut deck).unwrap();

        let marks_at_journal = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
        let app_existed_at_journal = std::rc::Rc::new(std::cell::Cell::new(true));
        let maj = marks_at_journal.clone();
        let aej = app_existed_at_journal.clone();
        let mp = root.join("marks.json");
        let ap = root.join("app.json");
        set_after_journal_hook(&root, move |_| {
            *maj.borrow_mut() = std::fs::read(&mp).unwrap();
            aej.set(ap.exists());
        });
        let captured_journal = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
        let captured_marks = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
        let cj = captured_journal.clone();
        let cm = captured_marks.clone();
        let jp = root.join(LINK_PENDING);
        let mp2 = root.join("marks.json");
        set_between_marks_and_app_hook(&root, move |_| {
            *cj.borrow_mut() = std::fs::read(&jp).unwrap();
            *cm.borrow_mut() = std::fs::read(&mp2).unwrap();
        });
        set_fail_before_receipts(&root, true);
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [
                {"op_id":"am1","type":"add_mark","mark_id":"d","start":0.5,"end":0.6},
                {"op_id":"am2","type":"update_mark","mark_id":"d","start":0.9,"end":1.0},
                {"op_id":"ar1","type":"archive_candidate","mark_id":"a","candidate_id":"ca"}
            ]
        }))
        .unwrap();
        assert!(apply_open(&mut app, &mut deck, &root, &req, false).is_err());
        assert_eq!(*marks_at_journal.borrow(), before_marks, "journal must be persisted before marks.json changes");
        assert_eq!(app_existed_at_journal.get(), before_app_exists, "journal must be persisted before app.json changes");

        // Reconstruct interruption right after marks.json publish (before app.json and receipts).
        std::fs::write(root.join(LINK_PENDING), &*captured_journal.borrow()).unwrap();
        std::fs::write(root.join("marks.json"), &*captured_marks.borrow()).unwrap();
        let _ = std::fs::remove_file(root.join("app.json"));
        let _ = std::fs::remove_file(root.join(RECEIPTS));

        let mut app2 = SongApp::new();
        let mut deck2 = crate::app::test_support::deck();
        app2.open_with_force(&root, &mut deck2, true).unwrap();
        assert!(!root.join(LINK_PENDING).exists());
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "d"][..1]);
        let retry = apply_open(&mut app2, &mut deck2, &root, &req, false).unwrap().response;
        assert_eq!(retry.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied", "applied"]);
        let final_marks = f.read::<MarksFile>("marks.json").unwrap();
        assert_eq!(final_marks.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "d"]);
        assert!((final_marks.marks.iter().find(|m| m.id == "d").unwrap().start - 0.9).abs() < 1e-6);
        assert!(archived_in(&root).contains("ca"));
    }

    #[test]
    fn r13_p1_3_divergence_only_receipts_files_actually_published() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r13-p1-3");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        for closed in [false, true] {
            // Probe 1: journal persisted before first publish, then external writer edits A's note.
            let root1 = temp.path().join(format!("pre-pub-{closed}"));
            let f1 = write_link_project(&root1, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
            let mut app1 = SongApp::new();
            let mut deck1 = crate::app::test_support::deck();
            if !closed {
                app1.open(&root1, &mut deck1).unwrap();
            }
            let captured_j = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
            let cj = captured_j.clone();
            let jp = root1.join(LINK_PENDING);
            let orig_marks = std::fs::read(root1.join("marks.json")).unwrap();
            set_after_journal_hook(&root1, move |_| {
                *cj.borrow_mut() = std::fs::read(&jp).unwrap();
            });
            set_fail_before_receipts(&root1, true);
            let add_move = mk_req(vec![
                serde_json::json!({"op_id":"am1","type":"add_mark","mark_id":"d","start":0.5,"end":0.6}),
                serde_json::json!({"op_id":"am2","type":"update_mark","mark_id":"d","start":0.9,"end":1.0}),
            ]);
            assert!(if closed {
                apply_closed(&root1, &add_move).map(|_| ())
            } else {
                apply_open(&mut app1, &mut deck1, &root1, &add_move, false).map(|_| ())
            }.is_err());

            // Simulate crash right after journal creation + external edit on A.
            std::fs::write(root1.join(LINK_PENDING), &*captured_j.borrow()).unwrap();
            let mut ext: MarksFile = serde_json::from_slice(&orig_marks).unwrap();
            ext.marks[0].note = "external-a".into();
            std::fs::write(root1.join("marks.json"), serde_json::to_vec(&ext).unwrap()).unwrap();
            let _ = std::fs::remove_file(root1.join(RECEIPTS));

            let mut app1b = SongApp::new();
            let mut deck1b = crate::app::test_support::deck();
            app1b.open_with_force(&root1, &mut deck1b, true).unwrap();
            assert!(!root1.join(LINK_PENDING).exists());
            let retry = if closed {
                apply_closed(&root1, &add_move).unwrap().unwrap()
            } else {
                apply_open(&mut app1b, &mut deck1b, &root1, &add_move, false).unwrap().response
            };
            assert_eq!(retry.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
            let dm = f1.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(dm.marks.iter().find(|m| m.id == "a").unwrap().note, "external-a");
            assert!((dm.marks.iter().find(|m| m.id == "d").unwrap().start - 0.9).abs() < 1e-6);

            // Probe 2: [update A, archive ca], marks.json published, C edited externally, app.json never published.
            let root2 = temp.path().join(format!("partial-mixed-{closed}"));
            let f2 = write_link_project(
                &root2,
                vec![make_link_test_mark("a", 0.1, 0.2, "old-a"), make_link_test_mark("c", 1.5, 1.6, "old-c")],
            );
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
            if !closed {
                app2.open(&root2, &mut deck2).unwrap();
            }
            let cj2 = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
            let cm2 = std::rc::Rc::new(std::cell::RefCell::new(Vec::<u8>::new()));
            let cj2c = cj2.clone();
            let cm2c = cm2.clone();
            let jp2 = root2.join(LINK_PENDING);
            let mp2 = root2.join("marks.json");
            set_between_marks_and_app_hook(&root2, move |_| {
                *cj2c.borrow_mut() = std::fs::read(&jp2).unwrap();
                *cm2c.borrow_mut() = std::fs::read(&mp2).unwrap();
            });
            set_fail_before_receipts(&root2, true);
            let mixed = mk_req(vec![
                serde_json::json!({"op_id":"ua","type":"update_mark","mark_id":"a","note":"want-a"}),
                serde_json::json!({"op_id":"ar","type":"archive_candidate","mark_id":"a","candidate_id":"ca"}),
            ]);
            assert!(if closed {
                apply_closed(&root2, &mixed).map(|_| ())
            } else {
                apply_open(&mut app2, &mut deck2, &root2, &mixed, false).map(|_| ())
            }.is_err());

            std::fs::write(root2.join(LINK_PENDING), &*cj2.borrow()).unwrap();
            let mut ext2: MarksFile = serde_json::from_slice(&cm2.borrow()).unwrap();
            ext2.marks.iter_mut().find(|m| m.id == "c").unwrap().note = "external-c".into();
            std::fs::write(root2.join("marks.json"), serde_json::to_vec(&ext2).unwrap()).unwrap();
            let _ = std::fs::remove_file(root2.join("app.json"));
            let _ = std::fs::remove_file(root2.join(RECEIPTS));

            let mut app2b = SongApp::new();
            let mut deck2b = crate::app::test_support::deck();
            app2b.open_with_force(&root2, &mut deck2b, true).unwrap();
            let retry2 = if closed {
                apply_closed(&root2, &mixed).unwrap().unwrap()
            } else {
                apply_open(&mut app2b, &mut deck2b, &root2, &mixed, false).unwrap().response
            };
            assert_eq!(retry2.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["duplicate", "applied"]);
            let dm2 = f2.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(dm2.marks.iter().find(|m| m.id == "a").unwrap().note, "want-a");
            assert_eq!(dm2.marks.iter().find(|m| m.id == "c").unwrap().note, "external-c");
            assert!(archived_in(&root2).contains("ca"));
        }
    }

    #[test]
    fn r13_p1_4_occupied_and_legacy_replays_reject_replacement_delete() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r13-p1-4");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        for closed in [false, true] {
            let run = |app: &mut SongApp, deck: &mut dyn Deck, root: &Path, ops: Vec<serde_json::Value>| -> LinkOpBatchResponse {
                if closed {
                    apply_closed(root, &mk_req(ops)).unwrap().unwrap()
                } else {
                    apply_open(app, deck, root, &mk_req(ops), false).unwrap().response
                }
            };
            // (a) Occupied D -> D coalesced add, then delete + recreate D elsewhere -> replay add + delete rejects delete.
            let root = temp.path().join(format!("occupied-{closed}"));
            let f = write_link_project(&root, vec![make_link_test_mark("d", 0.5, 0.6, "old-d")]);
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            if !closed {
                app.open(&root, &mut deck).unwrap();
            }
            let r1 = run(&mut app, &mut deck, &root, vec![serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.5,"end":0.6})]);
            assert_eq!(r1.receipts[0].status, "applied");
            // Control: before replacement, replay + update still applies.
            let ctrl = run(&mut app, &mut deck, &root, vec![
                serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.5,"end":0.6}),
                serde_json::json!({"op_id":"u0","type":"update_mark","mark_id":"d","note":"still-old"}),
            ]);
            assert_eq!(ctrl.receipts[1].status, "applied");
            // Replace D in separate batches (as Y).
            let req_del: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({"client_id":"y","ops":[{"op_id":"dy","type":"delete_mark","mark_id":"d"}]})).unwrap();
            let req_add: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({"client_id":"y","ops":[{"op_id":"ay","type":"add_mark","mark_id":"d","start":1.6,"end":1.7,"note":"new-d"}]})).unwrap();
            if closed {
                apply_closed(&root, &req_del).unwrap().unwrap();
                apply_closed(&root, &req_add).unwrap().unwrap();
            } else {
                apply_open(&mut app, &mut deck, &root, &req_del, false).unwrap();
                apply_open(&mut app, &mut deck, &root, &req_add, false).unwrap();
            }
            let r2 = run(&mut app, &mut deck, &root, vec![
                serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.5,"end":0.6}),
                serde_json::json!({"op_id":"del2","type":"delete_mark","mark_id":"d"}),
            ]);
            assert_eq!(r2.receipts[0].status, "duplicate");
            assert_eq!(r2.receipts[1].status, "rejected", "{closed}: {:?}", r2.receipts);
            assert_eq!(r2.receipts[1].reason.as_deref(), Some("mark_changed"));
            let dm = f.read::<MarksFile>("marks.json").unwrap();
            assert_eq!(dm.marks.iter().find(|m| m.id == "d").unwrap().note, "new-d");

            // (a2) Occupied D -> A coalesced add, then delete + recreate D elsewhere -> replay add + delete rejects delete.
            let root_da = temp.path().join(format!("occupied-da-{closed}"));
            let f_da = write_link_project(
                &root_da,
                vec![make_link_test_mark("a", 0.1, 0.2, "a"), make_link_test_mark("d", 0.5, 0.6, "old-d")],
            );
            let mut app_da = SongApp::new();
            let mut deck_da = crate::app::test_support::deck();
            if !closed {
                app_da.open(&root_da, &mut deck_da).unwrap();
            }
            let r1_da = run(
                &mut app_da,
                &mut deck_da,
                &root_da,
                vec![serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.1,"end":0.2})],
            );
            assert_eq!(r1_da.receipts[0].status, "applied");
            assert_eq!(r1_da.receipts[0].mark_id.as_deref(), Some("a"));
            // Control: before replacing D, replay + update still applies to original occupant D.
            let ctrl_da = run(
                &mut app_da,
                &mut deck_da,
                &root_da,
                vec![
                    serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                    serde_json::json!({"op_id":"u0","type":"update_mark","mark_id":"d","note":"still-old"}),
                ],
            );
            assert_eq!(ctrl_da.receipts[0].status, "duplicate");
            assert_eq!(ctrl_da.receipts[0].mark_id.as_deref(), Some("a"));
            assert_eq!(ctrl_da.receipts[1].status, "applied");
            assert_eq!(ctrl_da.receipts[1].mark_id.as_deref(), Some("d"));
            // Replace D in separate batches (as Y).
            if closed {
                apply_closed(&root_da, &req_del).unwrap().unwrap();
                apply_closed(&root_da, &req_add).unwrap().unwrap();
            } else {
                apply_open(&mut app_da, &mut deck_da, &root_da, &req_del, false).unwrap();
                apply_open(&mut app_da, &mut deck_da, &root_da, &req_add, false).unwrap();
            }
            let r2_da = run(
                &mut app_da,
                &mut deck_da,
                &root_da,
                vec![
                    serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                    serde_json::json!({"op_id":"del2","type":"delete_mark","mark_id":"d"}),
                ],
            );
            assert_eq!(r2_da.receipts[0].status, "duplicate");
            assert_eq!(r2_da.receipts[0].mark_id.as_deref(), Some("a"));
            assert_eq!(r2_da.receipts[1].status, "rejected", "{closed}: {:?}", r2_da.receipts);
            assert_eq!(r2_da.receipts[1].reason.as_deref(), Some("mark_changed"));
            let dm_da = f_da.read::<MarksFile>("marks.json").unwrap();
            assert!(dm_da.marks.iter().any(|m| m.id == "a"));
            assert_eq!(dm_da.marks.iter().find(|m| m.id == "d").unwrap().note, "new-d");

            // (b) Legacy schema-1 receipts (no op_meta) with existing D for both D->D and D->A.
            for prior in ["d", "a"] {
                let root_l = temp.path().join(format!("legacy-{closed}-{prior}"));
                let fl = write_link_project(
                    &root_l,
                    vec![make_link_test_mark("a", 0.1, 0.2, "a"), make_link_test_mark("d", 1.6, 1.7, "d")],
                );
                let mut app_l = SongApp::new();
                let mut deck_l = crate::app::test_support::deck();
                if !closed {
                    app_l.open(&root_l, &mut deck_l).unwrap();
                }
                std::fs::write(
                    root_l.join(RECEIPTS),
                    format!(r#"{{"schema_version":1,"applied_ops":{{"phone:x":"{prior}"}},"applied_order":["phone:x"]}}"#),
                )
                .unwrap();
                let rl = run(&mut app_l, &mut deck_l, &root_l, vec![
                    serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                    serde_json::json!({"op_id":"y","type":"delete_mark","mark_id":"d"}),
                ]);
                assert_eq!(rl.receipts[0].status, "duplicate");
                assert_eq!(rl.receipts[1].status, "rejected", "{closed}-{prior}: {:?}", rl.receipts);
                assert_eq!(rl.receipts[1].reason.as_deref(), Some("mark_changed"));
                assert!(fl.read::<MarksFile>("marks.json").unwrap().marks.iter().any(|m| m.id == "d"));
            }
        }
    }

    #[test]
    fn r13_p2_1_leftover_journal_revokes_undispatched_triggers_on_recovery() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r13-p2-1");
        for kind in ["render", "master"] {
            let root = temp.path().join(format!("trigger-{kind}"));
            write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            app.open(&root, &mut deck).unwrap();
            let req: LinkOpBatchRequest = if kind == "render" {
                serde_json::from_value(serde_json::json!({"client_id":"phone","ops":[{"op_id":"t1","type":"trigger_render","mark_id":"a"}]})).unwrap()
            } else {
                serde_json::from_value(serde_json::json!({"client_id":"phone","ops":[{"op_id":"t1","type":"trigger_master"}]})).unwrap()
            };
            set_fail_journal_unlink(&root, true);
            let first = apply_open(&mut app, &mut deck, &root, &req, false).unwrap();
            assert_eq!(first.response.receipts[0].status, "applied");
            assert!(root.join(LINK_PENDING).exists());

            // Simulate crash before dispatch: reopen in a fresh SongApp without consuming first outcome.
            let mut app2 = SongApp::new();
            let mut deck2 = crate::app::test_support::deck();
            app2.open_with_force(&root, &mut deck2, true).unwrap();
            assert!(!root.join(LINK_PENDING).exists());
            let retry = apply_open(&mut app2, &mut deck2, &root, &req, false).unwrap();
            assert_eq!(retry.response.receipts[0].status, "applied", "{kind}: undispatched trigger must be retryable");
            if kind == "render" {
                assert_eq!(app2.take_engine_requests().len(), 1);
            } else {
                assert!(retry.master_requested);
            }
            // Control: without leftover journal, retry returns duplicate.
            let dup = apply_open(&mut app2, &mut deck2, &root, &req, false).unwrap();
            assert_eq!(dup.response.receipts[0].status, "duplicate", "{kind}");
        }
    }

    #[test]
    fn r13_p2_2_open_fails_and_blocks_writes_when_journal_unrecoverable() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r13-p2-2");
        let good = temp.path().join("good");
        let fg = write_link_project(&good, vec![make_link_test_mark("g", 0.1, 0.2, "good")]);
        for (name, payload) in [
            ("corrupt", br#"{broken"#.as_slice()),
            ("future", br#"{"schema_version":2,"tx_id":"t","client_id":"p"}"#.as_slice()),
        ] {
            let bad = temp.path().join(name);
            let fb = write_link_project(&bad, vec![make_link_test_mark("a", 0.1, 0.2, "orig")]);
            std::fs::write(bad.join(LINK_PENDING), payload).unwrap();

            let mut app = SongApp::new();
            let mut deck = crate::app::test_support::deck();
            app.open(&good, &mut deck).unwrap();
            assert!(app.open(&bad, &mut deck).is_err(), "{name}");
            assert!(app.open_with_force(&bad, &mut deck, true).is_err(), "{name}");
            // Previous good project stays open and unaffected.
            assert_eq!(app.root(), Some(good.as_path()));
            assert_eq!(fg.read::<MarksFile>("marks.json").unwrap().marks[0].id, "g");
            assert_eq!(fb.read::<MarksFile>("marks.json").unwrap().marks[0].note, "orig");
            assert!(bad.join(LINK_PENDING).exists());
        }
    }

    #[test]
    fn r13_p2_3_fresh_identity_mapping_preserves_sequence_order() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r13-p2-3");
        let mk_req = |ops: Vec<serde_json::Value>| -> LinkOpBatchRequest {
            serde_json::from_value(serde_json::json!({"client_id": "phone", "ops": ops})).unwrap()
        };
        for closed in [false, true] {
            for order in ["x-z-x-u", "z-x-u"] {
                let root = temp.path().join(format!("{closed}-{order}"));
                let f = write_link_project(&root, vec![make_link_test_mark("a", 0.1, 0.2, "a")]);
                let mut app = SongApp::new();
                let mut deck = crate::app::test_support::deck();
                if !closed {
                    app.open(&root, &mut deck).unwrap();
                }
                let ops = if order == "x-z-x-u" {
                    vec![
                        serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                        serde_json::json!({"op_id":"z","type":"add_mark","mark_id":"d","start":1.0,"end":1.1}),
                        serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                        serde_json::json!({"op_id":"u","type":"update_mark","mark_id":"d","note":"updated-d"}),
                    ]
                } else {
                    vec![
                        serde_json::json!({"op_id":"z","type":"add_mark","mark_id":"d","start":1.0,"end":1.1}),
                        serde_json::json!({"op_id":"x","type":"add_mark","mark_id":"d","start":0.1,"end":0.2}),
                        serde_json::json!({"op_id":"u","type":"update_mark","mark_id":"d","note":"updated-d"}),
                    ]
                };
                let res = if closed {
                    apply_closed(&root, &mk_req(ops)).unwrap().unwrap()
                } else {
                    apply_open(&mut app, &mut deck, &root, &mk_req(ops), false).unwrap().response
                };
                assert_eq!(res.receipts.last().unwrap().status, "applied", "{closed}-{order}: {:?}", res.receipts);
                let dm = f.read::<MarksFile>("marks.json").unwrap();
                assert_eq!(dm.marks.iter().find(|m| m.id == "d").unwrap().note, "updated-d");
            }
        }
    }

    #[test]
    fn r13_inherited_closed_mutations_reject_duplicate_target_ids() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r13-closed-dup");
        let root = temp.path().join("song");
        let f = write_link_project(
            &root,
            vec![
                make_link_test_mark("d", 1.6, 1.7, "first"),
                make_link_test_mark("d", 1.8, 1.9, "second"),
            ],
        );
        let req: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [
                {"op_id":"u","type":"update_mark","mark_id":"d","note":"changed"},
                {"op_id":"del","type":"delete_mark","mark_id":"d"}
            ]
        }))
        .unwrap();
        let res = apply_closed(&root, &req).unwrap().unwrap();
        assert_eq!(res.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["rejected", "rejected"]);
        assert_eq!(res.receipts[0].reason.as_deref(), Some("mark_changed"));
        assert_eq!(res.receipts[1].reason.as_deref(), Some("mark_changed"));
        assert_eq!(f.read::<MarksFile>("marks.json").unwrap().marks.len(), 2);
    }

    #[test]
    fn open_lock_failure_restores_rollback_and_preserves_preexisting_dirty_edits() {
        let temp = crate::files::atomic::testdir::TestDir::new("link-ops-r14-p1-2-lock");

        // Case 1: pre-existing unsaved dirty edit on B is preserved and failed delete of A never leaks to disk.
        let dirty_root = temp.path().join("dirty");
        let fd = write_link_project(
            &dirty_root,
            vec![make_link_test_mark("a", 0.1, 0.2, "orig-a"), make_link_test_mark("b", 0.5, 0.6, "orig-b")],
        );
        let mut app = SongApp::new();
        let mut deck = crate::app::test_support::deck();
        app.open(&dirty_root, &mut deck).unwrap();
        let lock_path = dirty_root.join(".app-write.lock");
        let _ = std::fs::remove_file(&lock_path);
        std::fs::create_dir(&lock_path).unwrap();
        app.update_mark("b", |m| m.note = "local-dirty".into());
        assert!(app.marks_dirty);
        assert_eq!(
            fd.read::<MarksFile>("marks.json").unwrap().marks.iter().find(|m| m.id == "b").unwrap().note,
            "orig-b"
        );
        let req_del: LinkOpBatchRequest = serde_json::from_value(serde_json::json!({
            "client_id": "phone",
            "ops": [{"op_id": "del-a", "type": "delete_mark", "mark_id": "a"}]
        }))
        .unwrap();
        assert!(apply_open(&mut app, &mut deck, &dirty_root, &req_del, false).is_err());
        assert!(app.mark("a").is_some());
        assert_eq!(app.mark("b").unwrap().note, "local-dirty");
        assert!(app.marks_dirty);
        assert!(!dirty_root.join(RECEIPTS).exists());
        assert!(!dirty_root.join(LINK_PENDING).exists());
        assert!(!app.can_undo());
        assert_eq!(
            fd.read::<MarksFile>("marks.json").unwrap().marks.iter().find(|m| m.id == "b").unwrap().note,
            "orig-b"
        );
        std::fs::remove_dir(&lock_path).unwrap();
        assert!(app.flush(&deck));
        let disk_dirty = fd.read::<MarksFile>("marks.json").unwrap();
        assert_eq!(disk_dirty.marks.iter().find(|m| m.id == "a").unwrap().note, "orig-a");
        assert_eq!(disk_dirty.marks.iter().find(|m| m.id == "b").unwrap().note, "local-dirty");

        // Case 2: clean project stays clean after failed delete and clean close preserves A on disk.
        let clean_root = temp.path().join("clean");
        let fc = write_link_project(
            &clean_root,
            vec![make_link_test_mark("a", 0.1, 0.2, "orig-a")],
        );
        let mut app2 = SongApp::new();
        let mut deck2 = crate::app::test_support::deck();
        app2.open(&clean_root, &mut deck2).unwrap();
        assert!(!app2.marks_dirty);
        let lock_path2 = clean_root.join(".app-write.lock");
        let _ = std::fs::remove_file(&lock_path2);
        std::fs::create_dir(&lock_path2).unwrap();
        assert!(apply_open(&mut app2, &mut deck2, &clean_root, &req_del, false).is_err());
        assert!(app2.mark("a").is_some());
        assert!(!app2.marks_dirty);
        assert!(!clean_root.join(RECEIPTS).exists());
        assert!(!clean_root.join(LINK_PENDING).exists());
        assert!(!app2.can_undo());
        std::fs::remove_dir(&lock_path2).unwrap();
        app2.close_project(&mut deck2, false).unwrap();
        let disk_clean = fc.read::<MarksFile>("marks.json").unwrap();
        assert_eq!(disk_clean.marks.len(), 1);
        assert_eq!(disk_clean.marks[0].id, "a");
    }
}
