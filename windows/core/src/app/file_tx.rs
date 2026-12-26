//! Transactional file helpers inside `app/` so checked saves and deletes serialize
//! participating writers and refuse to overwrite an intervening external change.

use std::fs;
use std::io::{self, Write};
use std::path::Path;

use serde::Serialize;
use serde_json::Value;

use crate::error::{CoreError, Result};
use crate::files::atomic::{replace, temp_path, to_json_text};
use crate::model::guard_schema_version;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PublishOutcome {
    Published,
    Conflict,
}

struct LockGuard {
    file: fs::File,
}

impl Drop for LockGuard {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

/// Runs `op` while holding the project-local exclusive `.app-write.lock` file.
/// Callers must never invoke `reload_marks` / `reload_settings` inside `op` (they may re-enter writes).
pub(crate) fn with_project_write_lock<T>(root: &Path, op: impl FnOnce() -> Result<T>) -> Result<T> {
    fs::create_dir_all(root).map_err(|e| CoreError::io(root, e))?;
    let lock_path = root.join(".app-write.lock");
    match fs::symlink_metadata(&lock_path) {
        Ok(meta) if meta.file_type().is_symlink() => {
            return Err(CoreError::InvalidArgument {
                message: format!("symlinks are not allowed: {}", lock_path.display()),
            });
        }
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(CoreError::io(&lock_path, e)),
    }
    let mut opts = fs::OpenOptions::new();
    opts.create(true).read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW).mode(0o600);
    }
    let file = opts.open(&lock_path).map_err(|e| CoreError::io(&lock_path, e))?;
    let meta = file.metadata().map_err(|e| CoreError::io(&lock_path, e))?;
    if !meta.is_file() {
        return Err(CoreError::InvalidArgument {
            message: format!("lock path is not a regular file: {}", lock_path.display()),
        });
    }
    file.lock().map_err(|e| CoreError::io(&lock_path, e))?;
    let _guard = LockGuard { file };
    op()
}

pub(crate) fn read_raw_optional(path: &Path) -> Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(CoreError::io(path, e)),
    }
}

pub(crate) fn check_schema_version_bytes(file_name: &str, bytes: &[u8]) -> Result<()> {
    if let Ok(value) = serde_json::from_slice::<Value>(bytes) {
        guard_schema_version(file_name, &value)?;
    }
    Ok(())
}

/// Serializes `value` to a sibling temp file, re-checks destination bytes against `before`,
/// and publishes without replacing an intervening concurrent write.
pub(crate) fn publish_json_if_unchanged<T: Serialize + ?Sized>(
    path: &Path,
    file_name: &str,
    before: Option<&[u8]>,
    value: &T,
) -> Result<PublishOutcome> {
    let err = |e: io::Error| CoreError::io(path, e);
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        fs::create_dir_all(dir).map_err(err)?;
    }
    let text = to_json_text(file_name, value)?;
    let new_bytes = text.as_bytes();
    let tmp = temp_path(path);
    let written = (|| -> io::Result<()> {
        let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(new_bytes)?;
        f.flush()?;
        Ok(())
    })();
    if let Err(e) = written {
        let _ = fs::remove_file(&tmp);
        return Err(err(e));
    }

    let current = match read_raw_optional(path) {
        Ok(c) => c,
        Err(e) => {
            let _ = fs::remove_file(&tmp);
            return Err(e);
        }
    };
    if current.as_deref() != before {
        let _ = fs::remove_file(&tmp);
        return Ok(PublishOutcome::Conflict);
    }

    match before {
        None => match fs::hard_link(&tmp, path) {
            Ok(()) => {
                let _ = fs::remove_file(&tmp);
                Ok(PublishOutcome::Published)
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                let _ = fs::remove_file(&tmp);
                Ok(PublishOutcome::Conflict)
            }
            Err(_) => {
                if path.exists() {
                    let _ = fs::remove_file(&tmp);
                    return Ok(PublishOutcome::Conflict);
                }
                match replace(&tmp, path) {
                    Ok(()) => Ok(PublishOutcome::Published),
                    Err(e) => {
                        let _ = fs::remove_file(&tmp);
                        Err(err(e))
                    }
                }
            }
        },
        Some(expected) => publish_replace_checked(path, &tmp, expected, new_bytes),
    }
}

#[cfg(target_os = "macos")]
fn publish_replace_checked(path: &Path, tmp: &Path, expected: &[u8], new_bytes: &[u8]) -> Result<PublishOutcome> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    let err = |e: io::Error| CoreError::io(path, e);
    let tmp_c = match CString::new(tmp.as_os_str().as_bytes()) {
        Ok(c) => c,
        Err(_) => {
            let _ = fs::remove_file(tmp);
            return Err(CoreError::InvalidArgument { message: "invalid temp path".into() });
        }
    };
    let target_c = match CString::new(path.as_os_str().as_bytes()) {
        Ok(c) => c,
        Err(_) => {
            let _ = fs::remove_file(tmp);
            return Err(CoreError::InvalidArgument { message: "invalid target path".into() });
        }
    };
    // SAFETY: both pointers are NUL-terminated paths valid for the duration of the call.
    let rc = unsafe {
        libc::renameatx_np(libc::AT_FDCWD, tmp_c.as_ptr(), libc::AT_FDCWD, target_c.as_ptr(), libc::RENAME_SWAP)
    };
    if rc == 0 {
        let swapped = fs::read(tmp);
        if swapped.as_deref().ok() == Some(expected) {
            let _ = fs::remove_file(tmp);
            return Ok(PublishOutcome::Published);
        }
        // Competing external inode landed between check and swap: roll back atomically.
        // SAFETY: both pointers remain valid NUL-terminated paths.
        let back = unsafe {
            libc::renameatx_np(libc::AT_FDCWD, tmp_c.as_ptr(), libc::AT_FDCWD, target_c.as_ptr(), libc::RENAME_SWAP)
        };
        if back == 0 {
            let post = fs::read(tmp);
            if post.as_deref().ok() == Some(new_bytes) {
                let _ = fs::remove_file(tmp);
            } else {
                // An even newer external write arrived during rollback; let it win.
                let _ = replace(tmp, path);
                let _ = fs::remove_file(tmp);
            }
        } else {
            let _ = fs::remove_file(tmp);
        }
        return Ok(PublishOutcome::Conflict);
    }

    let os_err = io::Error::last_os_error();
    match os_err.raw_os_error() {
        Some(libc::ENOENT) => {
            let _ = fs::remove_file(tmp);
            Ok(PublishOutcome::Conflict)
        }
        Some(libc::ENOTSUP | libc::EINVAL | libc::EXDEV) => {
            let again = match read_raw_optional(path) {
                Ok(c) => c,
                Err(e) => {
                    let _ = fs::remove_file(tmp);
                    return Err(e);
                }
            };
            if again.as_deref() != Some(expected) {
                let _ = fs::remove_file(tmp);
                return Ok(PublishOutcome::Conflict);
            }
            match replace(tmp, path) {
                Ok(()) => Ok(PublishOutcome::Published),
                Err(e) => {
                    let _ = fs::remove_file(tmp);
                    Err(err(e))
                }
            }
        }
        _ => {
            let _ = fs::remove_file(tmp);
            Err(err(os_err))
        }
    }
}

#[cfg(not(target_os = "macos"))]
fn publish_replace_checked(path: &Path, tmp: &Path, expected: &[u8], _new_bytes: &[u8]) -> Result<PublishOutcome> {
    let err = |e: io::Error| CoreError::io(path, e);
    let again = match read_raw_optional(path) {
        Ok(c) => c,
        Err(e) => {
            let _ = fs::remove_file(tmp);
            return Err(e);
        }
    };
    if again.as_deref() != Some(expected) {
        let _ = fs::remove_file(tmp);
        return Ok(PublishOutcome::Conflict);
    }
    match replace(tmp, path) {
        Ok(()) => Ok(PublishOutcome::Published),
        Err(e) => {
            let _ = fs::remove_file(tmp);
            Err(err(e))
        }
    }
}
