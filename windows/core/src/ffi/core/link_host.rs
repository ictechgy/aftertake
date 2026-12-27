//! AfterTake Link's side of the handle: the open project as the server's threads read and change it
//! (through the same lock as the caller's commands), and what the phone is owed when it changes.

use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};

use serde_json::{json, Value};

use crate::app::SongApp;
use crate::error::Result;
use crate::files::ProjectFiles;
use crate::link::project::{find_project, is_beat, known_projects, state_of_folder, state_of_open, summary_of_folder, summary_of_open};
use crate::link::{self, LinkHost, LinkNotice, LinkServer};
use crate::model::link::{LinkOpBatchRequest, LinkOpBatchResponse, LinkProjectState, LinkProjectSummary};

use super::events::Shared;
use super::inner::{Inner, ProjectAccess};
use super::jobs::AppJob;
use super::Core;

/// What the Link server reads and changes through the handle: the open project from its song screen, the
/// others from their files (`linkProjectSummaries`, `linkProjectState`, `applyMobileOps`).
pub(super) struct CoreLinkHost {
    pub(super) project_access: Arc<ProjectAccess>,
    pub(super) inner: Arc<Mutex<Inner>>,
    pub(super) shared: Arc<Shared>,
    pub(super) projects_dir: Option<PathBuf>,
    pub(super) master: Arc<Mutex<Option<(PathBuf, Option<(String, String)>)>>>,
}

impl CoreLinkHost {
    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn open_root(&self) -> Option<PathBuf> {
        self.lock().session.as_ref().map(|s| s.root.clone())
    }

    fn find(&self, slug: &str) -> Option<(PathBuf, bool)> {
        let open = self.open_root();
        let dir = find_project(slug, open.as_deref(), self.projects_dir.as_deref())?;
        if is_beat(&ProjectFiles::new(&dir)) {
            return None;
        }
        let is_open = open.as_deref() == Some(dir.as_path());
        Some((dir, is_open))
    }

    fn applied_event(&self, slug: &str, dir: &Path, open: bool, response: &LinkOpBatchResponse) {
        let applied = response.receipts.iter().filter(|r| r.status == "applied").count();
        if applied > 0 {
            self.shared.push(json!({"type": "mobile_ops_applied", "slug": slug, "dir": dir.to_string_lossy(), "open": open, "applied": applied, "receipts": response.receipts, "revision": response.revision}));
        }
    }
}

impl LinkHost for CoreLinkHost {
    fn projects(&self) -> Vec<LinkProjectSummary> {
        let open = self.open_root();
        known_projects(open.as_deref(), self.projects_dir.as_deref())
            .iter()
            .filter(|d| !is_beat(&ProjectFiles::new(d)))
            .filter_map(|d| {
                if open.as_deref() == Some(d.as_path()) {
                    let inner = self.lock();
                    if let Some(s) = inner.session.as_ref().filter(|s| s.root == *d) {
                        return summary_of_open(d, &s.app);
                    }
                }
                summary_of_folder(d)
            })
            .collect()
    }

    fn state(&self, slug: &str) -> Option<LinkProjectState> {
        let (dir, is_open) = self.find(slug)?;
        if is_open {
            let inner = self.lock();
            if let Some(s) = inner.session.as_ref().filter(|s| s.root == dir) {
                let peaks = s.peaks.get(&0).map(|(_, p)| p.clone());
                return state_of_open(&dir, &s.app, peaks.as_deref());
            }
        }
        state_of_folder(&dir)
    }

    fn project_dir(&self, slug: &str) -> Option<PathBuf> {
        self.find(slug).map(|(dir, _)| dir)
    }

    fn apply_ops(&self, slug: &str, request: &LinkOpBatchRequest) -> Result<Option<LinkOpBatchResponse>> {
        let _stable = self.project_access.transition.read().unwrap_or_else(|e| e.into_inner());
        let Some((dir, is_open)) = self.find(slug) else { return Ok(None) };
        let writer = self.project_access.writer(&dir);
        let _writing = writer.lock().unwrap_or_else(|e| e.into_inner());
        if is_open {
            let mut inner = self.lock();
            if let Some(s) = inner.session.as_mut().filter(|s| s.root == dir) {
                let mut master = self.master.lock().unwrap_or_else(|e| e.into_inner());
                let busy = master.is_some() || s.app_jobs.values().any(|j| matches!(j, AppJob::Master));
                let outcome = link::ops::apply_open(&mut s.app, &mut s.transport, &dir, request, busy);
                s.app.write_session_if_needed(&s.transport);
                s.absorb_own_writes();
                let outcome = outcome?;
                if outcome.master_requested {
                    *master = Some((dir.clone(), outcome.master_trigger_op.clone()));
                }
                drop(master);
                drop(inner);
                self.applied_event(slug, &dir, true, &outcome.response);
                return Ok(Some(outcome.response));
            }
        }
        let response = link::ops::apply_closed(&dir, request)?;
        if let Some(r) = &response {
            self.applied_event(slug, &dir, false, r);
        }
        Ok(response)
    }

    fn notice(&self, notice: LinkNotice) {
        self.shared.push(match notice {
            LinkNotice::Clients(n) => json!({"type": "link_changed", "what": "clients", "connected": n}),
            LinkNotice::Pin => json!({"type": "link_changed", "what": "pin"}),
            LinkNotice::Devices => json!({"type": "link_changed", "what": "devices"}),
            LinkNotice::Pairing(open) => json!({"type": "link_changed", "what": "pairing", "open": open}),
            LinkNotice::Stopped => json!({"type": "link_changed", "what": "stopped"}),
        });
    }
}

/// A print of what the phone is shown of the open project: its markers, fixes, 완성본, codec previews and
/// lyrics. Another print is news for the phone.
pub(super) fn link_print(app: &SongApp) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    serde_json::to_string(app.marks()).unwrap_or_default().hash(&mut h);
    for c in &app.candidates {
        (&c.id, &c.file, &c.mark_id).hash(&mut h);
    }
    app.archived.hash(&mut h);
    app.master().map(|m| (&m.file, &m.created)).hash(&mut h);
    app.codec().map(|c| &c.created).hash(&mut h);
    app.lyrics_offset().to_bits().hash(&mut h);
    app.lines.len().hash(&mut h);
    h.finish()
}

pub(super) fn status_value(status: &link::LinkStatus) -> Value {
    serde_json::to_value(status).unwrap_or_else(|_| json!({}))
}

impl Core {
    pub(super) fn link_server(&self) -> Option<Arc<LinkServer>> {
        self.link.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// The 완성본 the phone asked for (`buildMaster`), when its project is still the open one.
    pub(super) fn start_link_master(&self) {
        let Some((asked, trigger_op)) = self.link_master.lock().unwrap_or_else(|e| e.into_inner()).take() else { return };
        if let Err(err) = self.start_master(Some(&asked), false, None, None, None, None) {
            if matches!(err, crate::error::CoreError::NoProject) {
                if let Some((client_id, op_id)) = trigger_op {
                    let _ = crate::link::ops::revoke_undispatched_link_triggers(&asked, &client_id, &[op_id.as_str()]);
                }
            }
            self.shared.push(json!({"type": "link_master_failed", "dir": asked.to_string_lossy(), "error": err.to_string()}));
        }
    }
}
