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

    pub(in crate::ffi::core) fn start_master(&self, asked: Option<&Path>) -> Result<Value> {
        let id = self.next_job();
        let (generation, root) = self.begin_load(|s| {
            if asked.is_some_and(|dir| dir != s.root) { return Err(CoreError::NoProject); }
            if s.app_jobs.values().any(|j| matches!(j, AppJob::Master)) {
                return Err(invalid("master already running"));
            }
            if s.app.rendering_mark_id().is_some() {
                s.app.say_key("이펙트 수정본을 만드는 중이에요. 끝나면 다시 눌러 주세요");
                return Err(invalid("effect render in progress"));
            }
            if !s.app.marks_written() { return Err(invalid("marks.json could not be saved")); }
            s.app.say_key("완성본 만드는 중…");
            s.absorb_own_writes();
            s.app_jobs.insert(id, AppJob::Master);
            Ok(s.root.clone())
        })?;
        self.spawn_registered(generation, id, vec!["master".into(), root.to_string_lossy().into_owned()])
    }
}
