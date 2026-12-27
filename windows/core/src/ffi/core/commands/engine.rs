//! The engine's commands: one started as it is given (`RunEngine`), one stopped (`CancelEngine`), and the
//! 완성본 with its guards (`StartMaster`, also what Link's `buildMaster` comes to).

use std::path::Path;

use serde_json::{json, Value};

use crate::error::{CoreError, Result};
use crate::ffi::core::jobs::AppJob;
use crate::ffi::core::{invalid, Core};

fn parsed_runners_schema_version(doc: &Value) -> Option<i64> {
    let v = doc.get("schema_version")?;
    match v {
        Value::Number(n) => n
            .as_i64()
            .or_else(|| n.as_u64().map(|u| i64::try_from(u).unwrap_or(i64::MAX)))
            .or_else(|| n.as_f64().and_then(crate::model::lenient::whole)),
        _ => None,
    }
}

fn check_runners_schema_version(path: &Path, bytes: &[u8]) -> Result<()> {
    let Ok(val @ Value::Object(_)) = serde_json::from_slice::<Value>(bytes) else {
        return Ok(());
    };
    let Some(found) = parsed_runners_schema_version(&val) else {
        return Ok(());
    };
    if !(1..=crate::files::runners::SCHEMA_VERSION).contains(&found) {
        let file = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "stem_runners.json".into());
        return Err(CoreError::UnsupportedSchemaVersion {
            file,
            found,
            supported: crate::files::runners::SCHEMA_VERSION,
        });
    }
    Ok(())
}

fn load_runners_bytes(path: &Path, bytes: &[u8]) -> Result<Vec<crate::files::runners::StemRunner>> {
    let file_name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "stem_runners.json".to_string());
    let val: Value = serde_json::from_slice(bytes).map_err(|e| CoreError::Decode {
        file: file_name.clone(),
        message: e.to_string(),
    })?;
    let Some(map) = val.as_object() else {
        return Err(CoreError::Decode {
            file: file_name,
            message: "expected a JSON object".to_string(),
        });
    };
    if map.contains_key("schema_version") {
        let Some(found) = parsed_runners_schema_version(&val) else {
            return Err(CoreError::Decode {
                file: file_name,
                message: "schema_version must be a whole number".to_string(),
            });
        };
        if !(1..=crate::files::runners::SCHEMA_VERSION).contains(&found) {
            return Err(CoreError::UnsupportedSchemaVersion {
                file: file_name,
                found,
                supported: crate::files::runners::SCHEMA_VERSION,
            });
        }
    }
    for key in map.keys() {
        if key != "schema_version" && key != "runners" {
            return Err(CoreError::Decode {
                file: file_name,
                message: format!("unknown field `{key}`"),
            });
        }
    }
    let raw_runners = match map.get("runners") {
        None => &[][..],
        Some(Value::Array(items)) => items.as_slice(),
        Some(_) => {
            return Err(CoreError::Decode {
                file: file_name,
                message: "runners must be a JSON array".to_string(),
            });
        }
    };
    let mut seen = std::collections::BTreeSet::new();
    let mut out = Vec::with_capacity(raw_runners.len());
    for raw in raw_runners {
        let clean = crate::files::runners::validate_runner_value(raw, None)?;
        if !seen.insert(clean.id.clone()) {
            return Err(invalid(format!("duplicate runner id {:?}", clean.id)));
        }
        out.push(clean);
    }
    Ok(out)
}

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
        crate::files::runners::ensure_no_symlink(&path)?;
        let bytes = match std::fs::read(&path) {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Ok(json!({"runners": [], "path": path.to_string_lossy()}));
            }
            Err(e) => return Err(CoreError::io(&path, e)),
        };
        let runners = load_runners_bytes(&path, &bytes)?;
        Ok(json!({"runners": runners, "path": path.to_string_lossy()}))
    }

    pub(super) fn save_stem_runner(&self, runner: Value) -> Result<Value> {
        let path = self.stem_runners_path();
        crate::files::runners::ensure_no_symlink(&path)?;
        match std::fs::read(&path) {
            Ok(bytes) => check_runners_schema_version(&path, &bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(CoreError::io(&path, e)),
        }
        let saved = crate::files::runners::upsert_runner(&path, &runner)?;
        Ok(json!({"runner": saved}))
    }

    pub(super) fn delete_stem_runner(&self, id: &str) -> Result<Value> {
        let path = self.stem_runners_path();
        crate::files::runners::ensure_no_symlink(&path)?;
        match std::fs::read(&path) {
            Ok(bytes) => check_runners_schema_version(&path, &bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(CoreError::io(&path, e)),
        }
        let removed = crate::files::runners::remove_runner(&path, id)?;
        Ok(json!({"removed": removed}))
    }

    pub(super) fn reset_stem_runners(&self, expected_sha256: Option<&str>) -> Result<Value> {
        struct RunnersLockGuard(std::fs::File);
        impl Drop for RunnersLockGuard {
            fn drop(&mut self) {
                let _ = self.0.unlock();
            }
        }
        let path = self.stem_runners_path();
        crate::files::runners::ensure_no_symlink(&path)?;
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        std::fs::create_dir_all(parent).map_err(|e| CoreError::io(parent, e))?;
        let lock_path = parent.join(".stem_runners.lock");
        crate::files::runners::ensure_no_symlink(&lock_path)?;
        let mut opts = std::fs::OpenOptions::new();
        opts.create(true).read(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.custom_flags(libc::O_NOFOLLOW).mode(0o600);
        }
        let lock_file = opts.open(&lock_path).map_err(|e| CoreError::io(&lock_path, e))?;
        let meta = lock_file.metadata().map_err(|e| CoreError::io(&lock_path, e))?;
        if !meta.is_file() {
            return Err(invalid(format!("lock path is not a regular file: {}", lock_path.display())));
        }
        lock_file.lock().map_err(|e| CoreError::io(&lock_path, e))?;
        let _guard = RunnersLockGuard(lock_file);

        crate::files::runners::ensure_no_symlink(&path)?;
        let bytes = match std::fs::read(&path) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Err(invalid("stem_runners_not_corrupt")),
            Err(e) => return Err(CoreError::io(&path, e)),
        };
        let actual_sha = crate::link::crypto::hex(&crate::link::crypto::sha256(&bytes));
        if let Some(exp) = expected_sha256 {
            if actual_sha != exp.trim().to_ascii_lowercase() {
                return Err(invalid("stem_runners_changed"));
            }
        }
        check_runners_schema_version(&path, &bytes)?;
        match load_runners_bytes(&path, &bytes) {
            Ok(_) => return Err(invalid("stem_runners_repaired")),
            Err(e @ CoreError::UnsupportedSchemaVersion { .. }) => return Err(e),
            Err(e @ CoreError::Io { .. }) => return Err(e),
            Err(CoreError::Decode { .. } | CoreError::InvalidArgument { .. }) => {}
            Err(e) => return Err(e),
        }
        let raw_now = crate::model::iso::now();
        let digits: String = raw_now.chars().filter(|c| c.is_ascii_digit()).take(14).collect();
        let stamp = if digits.len() == 14 {
            format!("{}-{}", &digits[..8], &digits[8..14])
        } else {
            "backup".to_string()
        };
        for counter in 1usize..10_000 {
            let name = if counter == 1 {
                format!("stem_runners.broken-{stamp}.json")
            } else {
                format!("stem_runners.broken-{stamp}-{counter}.json")
            };
            let backup = parent.join(name);
            if backup.exists() {
                continue;
            }
            match crate::app::file_tx::move_file_exclusive(&path, &backup) {
                Ok(()) => {
                    if std::fs::read(&backup).ok().as_deref() != Some(bytes.as_slice()) {
                        let _ = crate::app::file_tx::move_file_exclusive(&backup, &path);
                        return Err(invalid("stem_runners_changed"));
                    }
                    return Ok(json!({"backup": backup.to_string_lossy()}));
                }
                Err(e)
                    if e.kind() == std::io::ErrorKind::AlreadyExists
                        || matches!(e.raw_os_error(), Some(17 | 80 | 183)) =>
                {
                    continue;
                }
                Err(e) => return Err(CoreError::io(&backup, e)),
            }
        }
        Err(CoreError::io(&path, std::io::Error::other("could not pick a unique runner backup filename")))
    }

    pub(in crate::ffi::core) fn start_master(
        &self,
        asked: Option<&Path>,
        allow_stale: bool,
        export_folder: Option<String>,
        expected_settings: Option<crate::model::MasterSettings>,
        allowed_stale_marks: Option<Vec<super::AllowedStaleMark>>,
        expected_choices: Option<Vec<super::ExpectedMasterChoice>>,
    ) -> Result<Value> {
        let id = self.next_job();
        let (generation, (root, approved_choices)) = self.begin_load(|s| {
            if asked.is_some_and(|dir| dir != s.root) { return Err(CoreError::NoProject); }
            if s.app_jobs.values().any(|j| matches!(j, AppJob::Master)) {
                return Err(invalid("master already running"));
            }
            if s.app.has_pending_renders() {
                s.app.say_key("이펙트 수정본을 만드는 중이에요. 끝나면 다시 눌러 주세요");
                return Err(invalid("effect render in progress"));
            }
            let before_choices = s.app.chosen_fixes_snapshot();
            if !s.app.marks_written() { return Err(invalid("marks.json could not be saved")); }
            s.app.reload_candidates_if_changed(&mut s.transport);
            let after_choices = s.app.chosen_fixes_snapshot();
            if let Some(ref exp) = expected_choices {
                let mut exp_norm: Vec<(String, String, Option<String>)> = exp
                    .iter()
                    .map(|c| (c.mark_id.clone(), c.candidate_id.clone(), c.candidate_file.clone()))
                    .collect();
                exp_norm.sort();
                if after_choices != exp_norm {
                    return Err(invalid("master_choices_changed"));
                }
            } else if after_choices != before_choices {
                return Err(invalid("master_choices_changed"));
            }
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
                    .filter(|(_, mid, cid, cfile)| {
                        !allow_stale
                            || !approved.iter().any(|a| {
                                a.mark_id == *mid
                                    && a.candidate_id == *cid
                                    && a.candidate_file.as_deref() == Some(cfile.as_str())
                            })
                    })
                    .map(|(num, _, _, _)| num)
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
            Ok((s.root.clone(), after_choices))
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
        let choices_wire: Vec<super::ExpectedMasterChoice> = approved_choices
            .into_iter()
            .map(|(mark_id, candidate_id, candidate_file)| super::ExpectedMasterChoice {
                mark_id,
                candidate_id,
                candidate_file,
            })
            .collect();
        let choices_json = serde_json::to_string(&choices_wire)
            .map_err(|e| invalid(format!("expected_choices could not be serialized: {e}")))?;
        args.push("--expected-choices-json".into());
        args.push(choices_json);
        self.spawn_registered(generation, id, args)
    }
}
