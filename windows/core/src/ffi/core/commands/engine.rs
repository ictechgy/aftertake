//! The engine's commands: one started as it is given (`RunEngine`), one stopped (`CancelEngine`), and the
//! 완성본 with its guards (`StartMaster`, also what Link's `buildMaster` comes to).

use std::path::Path;

use serde_json::{json, Value};

use crate::error::{CoreError, Result};
use crate::ffi::core::jobs::AppJob;
use crate::ffi::core::{invalid, Core};

impl Core {
    pub(super) fn run_engine(&self, args: Vec<String>, stdin: Option<String>, timeout_seconds: Option<f64>) -> Result<Value> {
        self.spawn_engine(self.next_job(), args, stdin, timeout_seconds)
    }

    pub(super) fn cancel_engine(&self, job: u64) -> Result<Value> {
        let found = self.shared.jobs.lock().unwrap_or_else(|e| e.into_inner()).get(&job).map(|c| c.cancel()).is_some();
        Ok(json!({"cancelled": found}))
    }

    pub(super) fn list_stem_runners(&self) -> Result<Value> {
        let path = self.stem_runners_path();
        let runners = crate::files::runners::load_runners(&path)?;
        Ok(json!({"runners": runners, "path": path.to_string_lossy()}))
    }

    pub(super) fn save_stem_runner(&self, runner: Value) -> Result<Value> {
        let path = self.stem_runners_path();
        let saved = crate::files::runners::upsert_runner(&path, &runner)?;
        Ok(json!({"runner": saved}))
    }

    pub(super) fn delete_stem_runner(&self, id: &str) -> Result<Value> {
        let path = self.stem_runners_path();
        let removed = crate::files::runners::remove_runner(&path, id)?;
        Ok(json!({"removed": removed}))
    }

    pub(in crate::ffi::core) fn start_master(
        &self,
        asked: Option<&Path>,
        allow_stale: bool,
        export_folder: Option<String>,
        expected_settings: Option<crate::model::MasterSettings>,
        allowed_stale_marks: Option<Vec<super::AllowedStaleMark>>,
    ) -> Result<Value> {
        let id = self.next_job();
        let (generation, root) = self.begin_load(|s| {
            if asked.is_some_and(|dir| dir != s.root) { return Err(CoreError::NoProject); }
            if s.app_jobs.values().any(|j| matches!(j, AppJob::Master)) {
                return Err(invalid("master already running"));
            }
            if s.app.has_pending_renders() {
                s.app.say_key("이펙트 수정본을 만드는 중이에요. 끝나면 다시 눌러 주세요");
                return Err(invalid("effect render in progress"));
            }
            if !s.app.marks_written() { return Err(invalid("marks.json could not be saved")); }
            match s.app.verify_master_settings_on_disk(expected_settings.as_ref()) {
                Ok(()) => {}
                Err("app_json_unreadable") => {
                    return Err(CoreError::io("app.json", std::io::Error::other("app.json could not be read")));
                }
                Err(_) => return Err(invalid("master_settings_changed")),
            }
            let (missing, stale) = s.app.master_guards();
            if !missing.is_empty() { return Err(CoreError::MissingFixes(missing)); }
            if let Some(ref approved) = allowed_stale_marks {
                let unapproved: Vec<usize> = s
                    .app
                    .stale_chosen_details()
                    .into_iter()
                    .filter(|(_, mid, cid)| {
                        !allow_stale || !approved.iter().any(|a| a.mark_id == *mid && a.candidate_id == *cid)
                    })
                    .map(|(num, _, _)| num)
                    .collect();
                if !unapproved.is_empty() {
                    return Err(CoreError::StaleFixes(unapproved));
                }
            } else if !allow_stale && !stale.is_empty() {
                return Err(CoreError::StaleFixes(stale));
            }
            s.app.say_key("완성본 만드는 중…");
            s.absorb_own_writes();
            s.app_jobs.insert(id, AppJob::Master);
            Ok(s.root.clone())
        })?;
        let path = root.to_string_lossy().into_owned();
        let mut args = match export_folder {
            Some(folder) => vec!["export-master".into(), path, folder, "--json".into()],
            None => vec!["master".into(), path],
        };
        if allow_stale {
            args.push("--allow-stale".into());
            if let Some(ref approved) = allowed_stale_marks {
                let serialized = serde_json::to_string(approved)
                    .map_err(|e| invalid(format!("allowed_stale_marks could not be serialized: {e}")))?;
                args.push("--allowed-stale-marks-json".into());
                args.push(serialized);
            }
        }
        if let Some(ref exp) = expected_settings {
            let normalized = exp.normalized();
            let serialized = serde_json::to_string(&normalized)
                .map_err(|e| invalid(format!("expected_settings could not be serialized: {e}")))?;
            args.push("--expected-settings-json".into());
            args.push(serialized);
        }
        self.spawn_registered(generation, id, args)
    }
}
