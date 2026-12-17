//! User-global custom external stem separation runner registry (`stem_runners.json`).
//!
//! Aligned 1:1 with `engine/src/aftertake_engine/stems_custom.py` and the Mac app's
//! `CustomStemRunnerStore`: lives only in the global settings folder (`Host::stem_runners_path`),
//! never inside a project directory or exposed over MCP.

use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::error::{CoreError, Result};

use super::atomic::write_json_atomic;

pub const SCHEMA_VERSION: i64 = 1;
pub const SAMPLE_LOCKED_MODES: [&str; 3] = ["auto", "require", "off"];
pub const DEFAULT_TIMEOUT_SECONDS: u64 = 1800;
pub const MIN_TIMEOUT_SECONDS: u64 = 10;
pub const MAX_TIMEOUT_SECONDS: u64 = 7200;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StemRunner {
    pub id: String,
    pub name: String,
    pub executable: String,
    pub args: Vec<String>,
    pub sample_locked: String,
    pub terms_url: String,
    pub commercial_cleared: bool,
    pub timeout_seconds: u64,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct RunnersFile {
    #[serde(default = "default_schema_version")]
    schema_version: i64,
    #[serde(default)]
    runners: Vec<Value>,
}

fn default_schema_version() -> i64 {
    SCHEMA_VERSION
}

fn invalid(msg: impl Into<String>) -> CoreError {
    CoreError::InvalidArgument { message: msg.into() }
}

pub fn ensure_no_symlink(path: &Path) -> Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => Err(invalid(format!("symlinks are not allowed: {}", path.display()))),
        Ok(_) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(CoreError::io(path, e)),
    }
}

pub fn is_valid_runner_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    let first = bytes[0];
    if !(first.is_ascii_lowercase() || first.is_ascii_digit()) {
        return false;
    }
    bytes
        .iter()
        .all(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_' | b'-'))
}

pub fn slugify_runner_id(name: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = true;
    for ch in name.trim().to_ascii_lowercase().chars() {
        if ch.is_ascii_lowercase() || ch.is_ascii_digit() || matches!(ch, '.' | '_' | '-') {
            out.push(ch);
            prev_dash = false;
        } else if !prev_dash {
            out.push('-');
            prev_dash = true;
        }
    }
    let trimmed = out.trim_matches(['.', '_', '-']);
    if trimmed.is_empty() {
        return "custom-runner".to_string();
    }
    let slice = &trimmed[..trimmed.len().min(64)];
    if is_valid_runner_id(slice) {
        slice.to_string()
    } else {
        "custom-runner".to_string()
    }
}

fn opt_str_field(obj: &serde_json::Map<String, Value>, key: &str) -> Result<Option<String>> {
    match obj.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(_) => Err(invalid(format!("runner.{key} must be a string"))),
    }
}

pub fn validate_runner_value(raw: &Value, existing_ids: Option<&BTreeSet<String>>) -> Result<StemRunner> {
    let obj = raw.as_object().ok_or_else(|| invalid("runner config must be a JSON object"))?;

    let name_raw = opt_str_field(obj, "name")?.unwrap_or_default();
    let name = name_raw.trim().to_string();
    if name.is_empty() || name.chars().count() > 80 || name.contains(['\0', '\r', '\n']) {
        return Err(invalid("runner.name must be 1..80 single-line characters"));
    }

    let id_raw = opt_str_field(obj, "id")?.unwrap_or_default();
    let mut rid = id_raw.trim().to_ascii_lowercase();
    if rid.is_empty() {
        rid = slugify_runner_id(&name);
        if let Some(existing) = existing_ids {
            let base = rid[..rid.len().min(56)].to_string();
            let mut n = 2usize;
            while existing.contains(&rid) {
                rid = format!("{base}-{n}");
                n += 1;
            }
        }
    }
    if !is_valid_runner_id(&rid) {
        return Err(invalid(format!("invalid runner.id {rid:?}")));
    }

    let exe_raw = opt_str_field(obj, "executable")?.unwrap_or_default();
    let executable = exe_raw.trim().to_string();
    if executable.is_empty() || executable.contains(['\0', '\r', '\n']) {
        return Err(invalid("runner.executable must be a non-empty single-line path or command"));
    }

    let raw_args = obj
        .get("args")
        .and_then(Value::as_array)
        .ok_or_else(|| invalid("runner.args must be a non-empty string array"))?;
    if raw_args.is_empty() {
        return Err(invalid("runner.args must contain {input} and {output_dir}"));
    }
    let mut args = Vec::with_capacity(raw_args.len());
    for item in raw_args {
        let s = item.as_str().ok_or_else(|| invalid("runner.args items must be strings"))?;
        if s.contains('\0') {
            return Err(invalid("runner.args items must not contain NUL bytes"));
        }
        args.push(s.to_string());
    }
    let joined = args.join(" ");
    if !joined.contains("{input}") || !joined.contains("{output_dir}") {
        return Err(invalid("runner.args must contain both {input} and {output_dir}"));
    }

    let sample_locked = opt_str_field(obj, "sample_locked")?
        .unwrap_or_else(|| "auto".to_string())
        .trim()
        .to_ascii_lowercase();
    let sample_locked = if sample_locked.is_empty() { "auto".to_string() } else { sample_locked };
    if !SAMPLE_LOCKED_MODES.contains(&sample_locked.as_str()) {
        return Err(invalid(format!("runner.sample_locked must be auto, require, or off (got {sample_locked:?})")));
    }

    let terms_url = opt_str_field(obj, "terms_url")?.unwrap_or_default().trim().to_string();
    if !terms_url.is_empty() && !terms_url.starts_with("http://") && !terms_url.starts_with("https://") {
        return Err(invalid(format!("runner.terms_url must start with http:// or https:// (got {terms_url:?})")));
    }

    let commercial_cleared = match obj.get("commercial_cleared") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(_) => return Err(invalid("runner.commercial_cleared must be a boolean")),
    };

    let timeout_seconds = match obj.get("timeout_seconds") {
        None | Some(Value::Null) => DEFAULT_TIMEOUT_SECONDS,
        Some(Value::Number(n)) => {
            let v = if let Some(u) = n.as_u64() {
                u
            } else if let Some(f) = n.as_f64().filter(|f| f.is_finite() && *f >= 0.0) {
                f as u64
            } else {
                return Err(invalid("runner.timeout_seconds must be an integer in 10..=7200"));
            };
            if !(MIN_TIMEOUT_SECONDS..=MAX_TIMEOUT_SECONDS).contains(&v) {
                return Err(invalid("runner.timeout_seconds must be an integer in 10..=7200"));
            }
            v
        }
        Some(_) => return Err(invalid("runner.timeout_seconds must be an integer in 10..=7200")),
    };

    Ok(StemRunner {
        id: rid,
        name,
        executable,
        args,
        sample_locked,
        terms_url,
        commercial_cleared,
        timeout_seconds,
    })
}

pub fn load_runners(path: &Path) -> Result<Vec<StemRunner>> {
    ensure_no_symlink(path)?;
    let bytes = match fs::read(path) {
        Ok(b) => b,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(CoreError::io(path, e)),
    };
    let file_name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "stem_runners.json".to_string());
    let parsed: RunnersFile = serde_json::from_slice(&bytes).map_err(|e| CoreError::Decode {
        file: file_name.clone(),
        message: e.to_string(),
    })?;
    if parsed.schema_version > SCHEMA_VERSION {
        return Err(CoreError::UnsupportedSchemaVersion {
            file: file_name,
            found: parsed.schema_version,
            supported: SCHEMA_VERSION,
        });
    }
    let mut seen = BTreeSet::new();
    let mut out = Vec::with_capacity(parsed.runners.len());
    for raw in &parsed.runners {
        let clean = validate_runner_value(raw, None)?;
        if !seen.insert(clean.id.clone()) {
            return Err(invalid(format!("duplicate runner id {:?}", clean.id)));
        }
        out.push(clean);
    }
    Ok(out)
}

pub fn save_runners(path: &Path, runners: &[StemRunner]) -> Result<Vec<StemRunner>> {
    ensure_no_symlink(path)?;
    let mut seen = BTreeSet::new();
    let mut clean_list = Vec::with_capacity(runners.len());
    for runner in runners {
        let val = serde_json::to_value(runner).map_err(|e| CoreError::Encode {
            file: "stem_runners.json".to_string(),
            message: e.to_string(),
        })?;
        let clean = validate_runner_value(&val, None)?;
        if !seen.insert(clean.id.clone()) {
            return Err(invalid(format!("duplicate runner id {:?}", clean.id)));
        }
        clean_list.push(clean);
    }
    write_json_atomic(
        path,
        &serde_json::json!({
            "schema_version": SCHEMA_VERSION,
            "runners": clean_list,
        }),
    )?;
    Ok(clean_list)
}

pub fn upsert_runner(path: &Path, raw: &Value) -> Result<StemRunner> {
    let mut current = load_runners(path)?;
    let existing: BTreeSet<String> = current.iter().map(|r| r.id.clone()).collect();
    let clean = validate_runner_value(raw, Some(&existing))?;
    if let Some(slot) = current.iter_mut().find(|r| r.id == clean.id) {
        *slot = clean.clone();
    } else {
        current.push(clean.clone());
    }
    save_runners(path, &current)?;
    Ok(clean)
}

pub fn remove_runner(path: &Path, runner_id: &str) -> Result<bool> {
    let rid = runner_id.trim().to_ascii_lowercase();
    if rid.is_empty() {
        return Ok(false);
    }
    ensure_no_symlink(path)?;
    if !path.exists() {
        return Ok(false);
    }
    let mut current = load_runners(path)?;
    let before = current.len();
    current.retain(|r| r.id != rid);
    if current.len() == before {
        return Ok(false);
    }
    save_runners(path, &current)?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::atomic::testdir::TestDir;
    use serde_json::json;

    #[test]
    fn runners_crud_and_validation_match_python_contract() {
        let dir = TestDir::new("runners");
        let path = dir.path().join("stem_runners.json");
        assert!(load_runners(&path).unwrap().is_empty());

        let saved = upsert_runner(
            &path,
            &json!({
                "name": "My Audio Separator",
                "executable": "audio-separator",
                "args": ["--output_dir={output_dir}", "{input}"],
                "sample_locked": "require",
                "terms_url": "https://example.com/terms",
                "commercial_cleared": true,
                "timeout_seconds": 120,
            }),
        )
        .unwrap();
        assert_eq!(saved.id, "my-audio-separator");
        assert_eq!(saved.sample_locked, "require");
        assert!(saved.commercial_cleared);

        let second = upsert_runner(
            &path,
            &json!({
                "name": "My Audio Separator",
                "executable": "demucs",
                "args": ["-o", "{output_dir}", "{input}"],
            }),
        )
        .unwrap();
        assert_eq!(second.id, "my-audio-separator-2");
        assert_eq!(second.sample_locked, "auto");
        assert_eq!(second.timeout_seconds, DEFAULT_TIMEOUT_SECONDS);
        assert_eq!(load_runners(&path).unwrap().len(), 2);

        // Missing placeholders or bad URL or bad id are refused.
        assert!(upsert_runner(&path, &json!({"name": "bad", "executable": "x", "args": ["{input}"]})).is_err());
        assert!(upsert_runner(&path, &json!({"id": "../bad", "name": "bad", "executable": "x", "args": ["{input}", "{output_dir}"]})).is_err());
        assert!(upsert_runner(&path, &json!({"name": "bad", "executable": "x", "args": ["{input}", "{output_dir}"], "terms_url": "javascript:alert(1)"})).is_err());
        assert!(upsert_runner(&path, &json!({"name": "bad", "executable": "x", "args": ["{input}", "{output_dir}"], "timeout_seconds": 5})).is_err());

        assert!(remove_runner(&path, "my-audio-separator").unwrap());
        assert!(!remove_runner(&path, "missing").unwrap());
        let left = load_runners(&path).unwrap();
        assert_eq!(left.len(), 1);
        assert_eq!(left[0].id, "my-audio-separator-2");
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_runners_file_is_refused() {
        let dir = TestDir::new("runners-sym");
        let target = dir.path().join("real.json");
        std::fs::write(&target, b"{}").unwrap();
        let link = dir.path().join("stem_runners.json");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(load_runners(&link).is_err());
        assert!(upsert_runner(&link, &json!({"name": "x", "executable": "y", "args": ["{input}", "{output_dir}"]})).is_err());
    }
}
