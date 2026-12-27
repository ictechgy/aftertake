//! Transactional file helpers inside `app/` so checked saves and deletes serialize
//! participating writers and refuse to overwrite an intervening external change.

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde::Serialize;
use serde_json::Value;

use crate::error::{CoreError, Result};
use crate::files::atomic::{temp_path, to_json_text, unlink};
#[cfg(windows)]
use crate::files::atomic::{TRIES, WAIT};
use crate::model::{guard_schema_version, AppSettingsFile};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PublishOutcome {
    Published,
    Conflict,
}

#[derive(Debug, Clone)]
pub(crate) struct WriteBytes {
    pub before: Option<Vec<u8>>,
    pub published: Vec<u8>,
}

pub(crate) fn write_raw_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let err = |e: io::Error| CoreError::io(path, e);
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        fs::create_dir_all(dir).map_err(err)?;
    }
    let tmp = temp_path(path);
    let written = (|| -> io::Result<()> {
        let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(bytes)?;
        f.flush()?;
        Ok(())
    })();
    if let Err(e) = written {
        let _ = unlink(&tmp);
        return Err(err(e));
    }
    if let Err(e) = crate::files::atomic::replace(&tmp, path) {
        let _ = unlink(&tmp);
        return Err(err(e));
    }
    Ok(())
}

enum SwapOutcome {
    Swapped(PathBuf),
    #[cfg_attr(windows, allow(dead_code))]
    Replaced,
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

/// Runs `op` while holding a project-local exclusive lock file without following symlinks.
pub(crate) fn with_named_project_lock<T>(
    root: &Path,
    lock_name: &str,
    op: impl FnOnce() -> Result<T>,
) -> Result<T> {
    fs::create_dir_all(root).map_err(|e| CoreError::io(root, e))?;
    let lock_path = root.join(lock_name);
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

/// Runs `op` while holding the project-local exclusive `.app-write.lock` file.
/// Callers must never invoke `reload_marks` / `reload_settings` inside `op` (they may re-enter writes).
pub(crate) fn with_project_write_lock<T>(root: &Path, op: impl FnOnce() -> Result<T>) -> Result<T> {
    with_named_project_lock(root, ".app-write.lock", op)
}

/// Runs `op` while holding the project-local exclusive `.link-batch.lock` file.
/// Strict lock order: `.link-batch.lock` -> `.engine.lock` -> `.app-write.lock`.
pub(crate) fn with_link_batch_lock<T>(root: &Path, op: impl FnOnce() -> Result<T>) -> Result<T> {
    with_named_project_lock(root, ".link-batch.lock", op)
}

pub(crate) fn read_raw_optional_io(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

pub(crate) fn read_raw_optional(path: &Path) -> Result<Option<Vec<u8>>> {
    read_raw_optional_io(path).map_err(|e| CoreError::io(path, e))
}

pub(crate) fn check_schema_version_bytes(file_name: &str, bytes: &[u8]) -> Result<()> {
    if let Ok(value) = serde_json::from_slice::<Value>(bytes) {
        guard_schema_version(file_name, &value)?;
    }
    Ok(())
}

/// Moves `src` to `dst` without replacing an existing file at `dst`.
pub(crate) fn move_file_exclusive(src: &Path, dst: &Path) -> io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let src_c = CString::new(src.as_os_str().as_bytes())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid source path"))?;
        let dst_c = CString::new(dst.as_os_str().as_bytes())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid destination path"))?;
        // SAFETY: both pointers are NUL-terminated paths valid for the duration of the call.
        let rc = unsafe {
            libc::renameatx_np(libc::AT_FDCWD, src_c.as_ptr(), libc::AT_FDCWD, dst_c.as_ptr(), libc::RENAME_EXCL)
        };
        if rc == 0 {
            return Ok(());
        }
        let err = io::Error::last_os_error();
        if matches!(err.raw_os_error(), Some(libc::ENOTSUP | libc::EINVAL)) {
            fs::hard_link(src, dst)?;
            let _ = unlink(src);
            return Ok(());
        }
        Err(err)
    }
    #[cfg(windows)]
    {
        win32::move_exclusive(src, dst)
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        fs::hard_link(src, dst)?;
        let _ = unlink(src);
        Ok(())
    }
}

pub(crate) fn publish_bytes_if_unchanged(
    path: &Path,
    before: Option<&[u8]>,
    new_bytes: &[u8],
) -> Result<PublishOutcome> {
    let err = |e: io::Error| CoreError::io(path, e);
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        fs::create_dir_all(dir).map_err(err)?;
    }
    let tmp = temp_path(path);
    let written = (|| -> io::Result<()> {
        let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(new_bytes)?;
        f.flush()?;
        Ok(())
    })();
    if let Err(e) = written {
        let _ = unlink(&tmp);
        return Err(err(e));
    }

    let current = match read_raw_optional(path) {
        Ok(c) => c,
        Err(e) => {
            let _ = unlink(&tmp);
            return Err(e);
        }
    };
    if current.as_deref() != before {
        let _ = unlink(&tmp);
        return Ok(PublishOutcome::Conflict);
    }

    match before {
        None => publish_create_exclusive(path, &tmp),
        Some(expected) => publish_replace_checked(path, &tmp, expected, new_bytes),
    }
}

/// Serializes `value` to a sibling temp file, re-checks destination bytes against `before`,
/// and publishes without replacing an intervening concurrent write.
pub(crate) fn publish_json_if_unchanged<T: Serialize + ?Sized>(
    path: &Path,
    file_name: &str,
    before: Option<&[u8]>,
    value: &T,
) -> Result<PublishOutcome> {
    let text = to_json_text(file_name, value)?;
    publish_bytes_if_unchanged(path, before, text.as_bytes())
}

/// Restores `path` to `before_bytes` only if it still holds `published_bytes`.
/// Returns `Ok(true)` if restored, `Ok(false)` if another writer already changed `path`.
pub(crate) fn restore_raw_if_unchanged(
    path: &Path,
    published_bytes: &[u8],
    before_bytes: Option<&[u8]>,
) -> Result<bool> {
    let current = read_raw_optional(path)?;
    if current.as_deref() != Some(published_bytes) {
        return Ok(false);
    }
    match before_bytes {
        Some(old) => {
            let tmp = temp_path(path);
            let written = (|| -> io::Result<()> {
                let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
                f.write_all(old)?;
                f.flush()?;
                Ok(())
            })();
            if let Err(e) = written {
                let _ = unlink(&tmp);
                return Err(CoreError::io(path, e));
            }
            match publish_replace_checked(path, &tmp, published_bytes, old)? {
                PublishOutcome::Published => Ok(true),
                PublishOutcome::Conflict => Ok(false),
            }
        }
        None => {
            // Re-check under the caller's `.app-write.lock` before removing a newly created file.
            let recheck = read_raw_optional(path)?;
            if recheck.as_deref() != Some(published_bytes) {
                return Ok(false);
            }
            match fs::remove_file(path) {
                Ok(()) => Ok(true),
                Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
                Err(e) => Err(CoreError::io(path, e)),
            }
        }
    }
}

const ARCHIVE_TOKENS_KEY: &str = "archive_tokens";

pub(crate) fn archive_token_of(settings: &AppSettingsFile, candidate_id: &str) -> Option<String> {
    settings
        .extra
        .get(ARCHIVE_TOKENS_KEY)?
        .as_object()?
        .get(candidate_id)?
        .as_str()
        .map(str::to_string)
}

pub(crate) fn set_archive_token(settings: &mut AppSettingsFile, candidate_id: &str) -> String {
    let tok = crate::files::atomic::token();
    let entry = settings
        .extra
        .entry(ARCHIVE_TOKENS_KEY.to_string())
        .or_insert_with(|| Value::Object(serde_json::Map::new()));
    if !entry.is_object() {
        *entry = Value::Object(serde_json::Map::new());
    }
    entry
        .as_object_mut()
        .expect("object above")
        .insert(candidate_id.to_string(), Value::String(tok.clone()));
    tok
}

pub(crate) fn clear_archive_token(settings: &mut AppSettingsFile, candidate_id: &str) {
    let remove_key = match settings.extra.get_mut(ARCHIVE_TOKENS_KEY).and_then(Value::as_object_mut) {
        Some(map) => {
            map.remove(candidate_id);
            map.is_empty()
        }
        None => false,
    };
    if remove_key {
        settings.extra.remove(ARCHIVE_TOKENS_KEY);
    }
}

/// Reads `marks.json` under the caller's project write lock without modifying memory.
pub(crate) fn read_marks_file_under_lock(root: &Path) -> Result<Option<crate::model::MarksFile>> {
    let marks_path = root.join("marks.json");
    let Some(bytes) = read_raw_optional(&marks_path)? else {
        return Ok(None);
    };
    check_schema_version_bytes("marks.json", &bytes)?;
    serde_json::from_slice::<crate::model::MarksFile>(&bytes)
        .map(Some)
        .map_err(|e| CoreError::Decode {
            file: "marks.json".to_string(),
            message: e.to_string(),
        })
}

/// Reads `app.json` under `.app-write.lock`, applies a fallible `mutate`,
/// and publishes conditionally so unrelated concurrent edits are never reverted,
/// returning the exact bytes written when a publish occurred.
pub(crate) fn update_app_settings_checked_capturing(
    root: &Path,
    mut mutate: impl FnMut(&mut AppSettingsFile) -> Result<bool>,
) -> Result<(Option<WriteBytes>, AppSettingsFile)> {
    let app_path = root.join("app.json");
    with_project_write_lock(root, || {
        for _ in 0..3 {
            let before = read_raw_optional(&app_path)?;
            let mut disk = match before.as_deref() {
                None => AppSettingsFile::default(),
                Some(bytes) => {
                    check_schema_version_bytes("app.json", bytes)?;
                    serde_json::from_slice::<AppSettingsFile>(bytes).map_err(|e| CoreError::Decode {
                        file: "app.json".to_string(),
                        message: e.to_string(),
                    })?
                }
            };
            if !mutate(&mut disk)? {
                return Ok((None, disk));
            }
            let text = to_json_text("app.json", &disk)?;
            let published = text.into_bytes();
            match publish_bytes_if_unchanged(&app_path, before.as_deref(), &published)? {
                PublishOutcome::Published => {
                    return Ok((Some(WriteBytes { before, published }), disk));
                }
                PublishOutcome::Conflict => continue,
            }
        }
        Err(CoreError::io(&app_path, io::Error::other("app.json changed concurrently")))
    })
}

/// Reads `app.json` under `.app-write.lock`, applies a fallible `mutate`,
/// and publishes conditionally so unrelated concurrent edits are never reverted.
pub(crate) fn update_app_settings_checked(
    root: &Path,
    mutate: impl FnMut(&mut AppSettingsFile) -> Result<bool>,
) -> Result<(bool, AppSettingsFile)> {
    let (wb, disk) = update_app_settings_checked_capturing(root, mutate)?;
    Ok((wb.is_some(), disk))
}

/// Reads `app.json` under `.app-write.lock`, applies `mutate` to only the caller's fields,
/// and publishes conditionally so unrelated concurrent edits (such as master settings or
/// lyrics offset from another session) are never reverted.
pub(crate) fn update_app_settings_on_disk(
    root: &Path,
    mut mutate: impl FnMut(&mut AppSettingsFile) -> bool,
) -> Result<(bool, AppSettingsFile)> {
    update_app_settings_checked(root, |disk| Ok(mutate(disk)))
}

/// Removes `candidate_id` from `archived_candidates` in `app.json` if present,
/// preserving all other fields on disk. Returns `Some(updated)` only when a write occurred.
#[cfg(test)]
pub(crate) fn unarchive_candidate_on_disk(root: &Path, candidate_id: &str) -> Result<Option<AppSettingsFile>> {
    if !root.join("app.json").exists() {
        return Ok(None);
    }
    let (written, disk) = update_app_settings_on_disk(root, |disk| {
        let Some(list) = disk.archived_candidates.as_mut() else {
            return false;
        };
        let before = list.len();
        list.retain(|x| x != candidate_id);
        let removed = list.len() != before;
        if list.is_empty() {
            disk.archived_candidates = None;
        }
        if removed {
            clear_archive_token(disk, candidate_id);
        }
        removed
    })?;
    Ok(written.then_some(disk))
}

/// Removes `candidate_id` only if no newer explicit archive/unarchive token superseded the retry.
pub(crate) fn unarchive_candidate_on_disk_if_token(
    root: &Path,
    candidate_id: &str,
    expected_token: Option<&str>,
) -> Result<Option<AppSettingsFile>> {
    if !root.join("app.json").exists() {
        return Ok(None);
    }
    let (written, disk) = update_app_settings_on_disk(root, |disk| {
        let disk_token = archive_token_of(disk, candidate_id);
        if let Some(dt) = disk_token.as_deref() {
            if expected_token != Some(dt) {
                return false;
            }
        }
        let Some(list) = disk.archived_candidates.as_mut() else {
            return false;
        };
        let before = list.len();
        list.retain(|x| x != candidate_id);
        let removed = list.len() != before;
        if list.is_empty() {
            disk.archived_candidates = None;
        }
        if removed {
            clear_archive_token(disk, candidate_id);
        }
        removed
    })?;
    Ok(written.then_some(disk))
}

fn publish_create_exclusive(path: &Path, tmp: &Path) -> Result<PublishOutcome> {
    let err = |e: io::Error| CoreError::io(path, e);
    #[cfg(target_os = "macos")]
    {
        match move_file_exclusive(tmp, path) {
            Ok(()) => Ok(PublishOutcome::Published),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists || e.raw_os_error() == Some(libc::EEXIST) => {
                let _ = unlink(tmp);
                Ok(PublishOutcome::Conflict)
            }
            Err(e) => {
                let _ = unlink(tmp);
                Err(err(e))
            }
        }
    }
    #[cfg(windows)]
    {
        let mut left = TRIES.max(1);
        loop {
            match win32::move_exclusive(tmp, path) {
                Ok(()) => return Ok(PublishOutcome::Published),
                Err(e) if win32::is_exists(&e) => {
                    let _ = unlink(tmp);
                    return Ok(PublishOutcome::Conflict);
                }
                Err(e) if win32::is_held_create(&e) && left > 1 => {
                    left -= 1;
                    std::thread::sleep(WAIT);
                }
                Err(e) => {
                    let _ = unlink(tmp);
                    return Err(err(e));
                }
            }
        }
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        match fs::hard_link(tmp, path) {
            Ok(()) => {
                let _ = unlink(tmp);
                Ok(PublishOutcome::Published)
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                let _ = unlink(tmp);
                Ok(PublishOutcome::Conflict)
            }
            Err(e) => {
                let _ = unlink(tmp);
                Err(err(e))
            }
        }
    }
}

#[cfg(any(target_os = "macos", test))]
fn check_nested_swap_backup(bak: &Path, expected_bak: &[u8]) -> io::Result<()> {
    match fs::read(bak) {
        Ok(after_fwd) if after_fwd == expected_bak => Ok(()),
        Ok(_) => Err(io::Error::other("nested rollback conflicted with a newer concurrent write")),
        Err(e) => Err(e),
    }
}

fn recovery_backup_err(path: &Path, bak: &Path, detail: impl std::fmt::Display) -> CoreError {
    CoreError::io(path, io::Error::other(format!("{detail}; competing copy preserved at {}", bak.display())))
}

#[allow(clippy::too_many_arguments)]
fn publish_replace_with_ops(
    path: &Path,
    tmp: &Path,
    expected: &[u8],
    new_bytes: &[u8],
    tries: u32,
    wait: Duration,
    is_held_err: impl Fn(&io::Error) -> bool,
    mut swap_or_backup: impl FnMut(&Path, &Path) -> io::Result<SwapOutcome>,
    mut rollback: impl FnMut(&Path, &Path, &[u8]) -> io::Result<()>,
) -> Result<PublishOutcome> {
    let total = tries.max(1);
    for attempt in 0..total {
        let has_more = attempt + 1 < total;
        match read_raw_optional_io(path) {
            Ok(current) => {
                if current.as_deref() != Some(expected) {
                    let _ = unlink(tmp);
                    return Ok(PublishOutcome::Conflict);
                }
            }
            Err(e) if is_held_err(&e) && has_more => {
                std::thread::sleep(wait);
                continue;
            }
            Err(e) => {
                let _ = unlink(tmp);
                return Err(CoreError::io(path, e));
            }
        }
        match swap_or_backup(tmp, path) {
            Ok(SwapOutcome::Swapped(bak)) => {
                let swapped = fs::read(&bak);
                if swapped.as_deref().ok() == Some(expected) {
                    let _ = unlink(&bak);
                    return Ok(PublishOutcome::Published);
                }
                match read_raw_optional_io(path) {
                    Ok(Some(ref cur)) if cur.as_slice() != new_bytes => {
                        let _ = unlink(&bak);
                        return Ok(PublishOutcome::Conflict);
                    }
                    Ok(None) => match move_file_exclusive(&bak, path) {
                        Ok(()) => return Ok(PublishOutcome::Conflict),
                        Err(e) if e.kind() == io::ErrorKind::AlreadyExists || matches!(e.raw_os_error(), Some(17 | 80 | 183)) => {
                            match read_raw_optional_io(path) {
                                Ok(Some(ref cur)) if cur.as_slice() != new_bytes => {
                                    let _ = unlink(&bak);
                                    return Ok(PublishOutcome::Conflict);
                                }
                                _ => return Err(recovery_backup_err(path, &bak, format!("could not restore after conflict ({e})"))),
                            }
                        }
                        Err(e) => return Err(recovery_backup_err(path, &bak, format!("could not restore after conflict ({e})"))),
                    },
                    Ok(Some(_)) => match rollback(&bak, path, new_bytes) {
                        Ok(()) => {
                            let _ = unlink(&bak);
                            return Ok(PublishOutcome::Conflict);
                        }
                        Err(e) => {
                            return Err(recovery_backup_err(path, &bak, format!("rollback failed ({e})")));
                        }
                    },
                    Err(e) => {
                        return Err(recovery_backup_err(path, &bak, format!("could not verify destination after conflict ({e})")));
                    }
                }
            }
            Ok(SwapOutcome::Replaced) => return Ok(PublishOutcome::Published),
            Ok(SwapOutcome::Conflict) => {
                let _ = unlink(tmp);
                return Ok(PublishOutcome::Conflict);
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                let _ = unlink(tmp);
                return Ok(PublishOutcome::Conflict);
            }
            Err(e) if is_held_err(&e) && has_more => {
                std::thread::sleep(wait);
                continue;
            }
            Err(e) => {
                let _ = unlink(tmp);
                return Err(CoreError::io(path, e));
            }
        }
    }
    let _ = unlink(tmp);
    Ok(PublishOutcome::Conflict)
}

#[cfg(target_os = "macos")]
fn publish_replace_checked(path: &Path, tmp: &Path, expected: &[u8], new_bytes: &[u8]) -> Result<PublishOutcome> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    let tmp_c = match CString::new(tmp.as_os_str().as_bytes()) {
        Ok(c) => c,
        Err(_) => {
            let _ = unlink(tmp);
            return Err(CoreError::InvalidArgument { message: "invalid temp path".into() });
        }
    };
    let target_c = match CString::new(path.as_os_str().as_bytes()) {
        Ok(c) => c,
        Err(_) => {
            let _ = unlink(tmp);
            return Err(CoreError::InvalidArgument { message: "invalid target path".into() });
        }
    };

    publish_replace_with_ops(
        path,
        tmp,
        expected,
        new_bytes,
        1,
        Duration::ZERO,
        |_| false,
        |src, dst| {
            // SAFETY: both pointers are NUL-terminated paths valid for the duration of the call.
            let rc = unsafe {
                libc::renameatx_np(libc::AT_FDCWD, tmp_c.as_ptr(), libc::AT_FDCWD, target_c.as_ptr(), libc::RENAME_SWAP)
            };
            if rc == 0 {
                return Ok(SwapOutcome::Swapped(src.to_path_buf()));
            }
            let os_err = io::Error::last_os_error();
            match os_err.raw_os_error() {
                Some(libc::ENOENT) => Ok(SwapOutcome::Conflict),
                Some(libc::ENOTSUP | libc::EINVAL | libc::EXDEV) => {
                    if read_raw_optional_io(dst)?.as_deref() != Some(expected) {
                        return Ok(SwapOutcome::Conflict);
                    }
                    fs::rename(src, dst)?;
                    Ok(SwapOutcome::Replaced)
                }
                _ => Err(os_err),
            }
        },
        |bak, _dst, expected_new| {
            let bak_bytes = fs::read(bak)?;
            // SAFETY: both pointers remain valid NUL-terminated paths.
            let back = unsafe {
                libc::renameatx_np(libc::AT_FDCWD, tmp_c.as_ptr(), libc::AT_FDCWD, target_c.as_ptr(), libc::RENAME_SWAP)
            };
            if back != 0 {
                return Err(io::Error::last_os_error());
            }
            match fs::read(bak) {
                Ok(post) if post.as_slice() == expected_new => Ok(()),
                Ok(_) => {
                    // An even newer external write arrived during rollback; swap it back atomically.
                    // SAFETY: both pointers remain valid NUL-terminated paths.
                    let fwd = unsafe {
                        libc::renameatx_np(libc::AT_FDCWD, tmp_c.as_ptr(), libc::AT_FDCWD, target_c.as_ptr(), libc::RENAME_SWAP)
                    };
                    if fwd != 0 {
                        return Err(io::Error::last_os_error());
                    }
                    check_nested_swap_backup(bak, &bak_bytes)
                }
                Err(e) => Err(e),
            }
        },
    )
}

#[cfg(windows)]
fn publish_replace_checked(path: &Path, tmp: &Path, expected: &[u8], new_bytes: &[u8]) -> Result<PublishOutcome> {
    publish_replace_with_ops(
        path,
        tmp,
        expected,
        new_bytes,
        TRIES,
        WAIT,
        win32::is_held_replace,
        win32::replace_with_backup,
        win32::rollback_from_backup,
    )
}

#[cfg(all(unix, not(target_os = "macos")))]
fn publish_replace_checked(path: &Path, tmp: &Path, expected: &[u8], new_bytes: &[u8]) -> Result<PublishOutcome> {
    publish_replace_with_ops(
        path,
        tmp,
        expected,
        new_bytes,
        1,
        Duration::ZERO,
        |_| false,
        |src, dst| {
            fs::rename(src, dst)?;
            Ok(SwapOutcome::Replaced)
        },
        |_, _, _| Ok(()),
    )
}

#[cfg(windows)]
mod win32 {
    use super::*;
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStrExt;

    const ERROR_FILE_NOT_FOUND: i32 = 2;
    const ERROR_PATH_NOT_FOUND: i32 = 3;
    const ERROR_ACCESS_DENIED: i32 = 5;
    const ERROR_SHARING_VIOLATION: i32 = 32;
    const ERROR_FILE_EXISTS: i32 = 80;
    const ERROR_ALREADY_EXISTS: i32 = 183;
    const ERROR_UNABLE_TO_REMOVE_REPLACED: i32 = 1175;
    const ERROR_UNABLE_TO_MOVE_REPLACEMENT: i32 = 1176;
    const ERROR_UNABLE_TO_MOVE_REPLACEMENT_2: i32 = 1177;
    const ERROR_USER_MAPPED_FILE: i32 = 1224;
    const REPLACEFILE_IGNORE_MERGE_ERRORS: u32 = 0x2;

    #[link(name = "kernel32")]
    extern "system" {
        fn MoveFileExW(existing_file_name: *const u16, new_file_name: *const u16, flags: u32) -> i32;
        fn ReplaceFileW(
            replaced_file_name: *const u16,
            replacement_file_name: *const u16,
            backup_file_name: *const u16,
            replace_flags: u32,
            exclude: *mut c_void,
            reserved: *mut c_void,
        ) -> i32;
    }

    fn wide(path: &Path) -> Vec<u16> {
        path.as_os_str().encode_wide().chain(std::iter::once(0)).collect()
    }

    pub(super) fn is_exists(err: &io::Error) -> bool {
        err.kind() == io::ErrorKind::AlreadyExists
            || matches!(err.raw_os_error(), Some(ERROR_FILE_EXISTS | ERROR_ALREADY_EXISTS))
    }

    pub(super) fn is_held_create(err: &io::Error) -> bool {
        matches!(
            err.raw_os_error(),
            Some(ERROR_ACCESS_DENIED | ERROR_SHARING_VIOLATION | ERROR_USER_MAPPED_FILE)
        )
    }

    pub(super) fn is_held_replace(err: &io::Error) -> bool {
        matches!(
            err.raw_os_error(),
            Some(
                ERROR_ACCESS_DENIED
                    | ERROR_SHARING_VIOLATION
                    | ERROR_UNABLE_TO_REMOVE_REPLACED
                    | ERROR_UNABLE_TO_MOVE_REPLACEMENT
                    | ERROR_USER_MAPPED_FILE
            )
        )
    }

    pub(super) fn move_exclusive(src: &Path, dst: &Path) -> io::Result<()> {
        let src_w = wide(src);
        let dst_w = wide(dst);
        // SAFETY: both slices are NUL-terminated UTF-16 buffers valid for the call.
        let ok = unsafe { MoveFileExW(src_w.as_ptr(), dst_w.as_ptr(), 0) };
        if ok != 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }

    pub(super) fn replace_with_backup(tmp: &Path, dst: &Path) -> io::Result<SwapOutcome> {
        let bak = temp_path(dst);
        let dst_w = wide(dst);
        let tmp_w = wide(tmp);
        let bak_w = wide(&bak);
        // SAFETY: all three slices are NUL-terminated UTF-16 buffers valid for the call.
        let ok = unsafe {
            ReplaceFileW(
                dst_w.as_ptr(),
                tmp_w.as_ptr(),
                bak_w.as_ptr(),
                REPLACEFILE_IGNORE_MERGE_ERRORS,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        if ok != 0 {
            return Ok(SwapOutcome::Swapped(bak));
        }
        let err = io::Error::last_os_error();
        match err.raw_os_error() {
            Some(ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND) => {
                let _ = unlink(&bak);
                Ok(SwapOutcome::Conflict)
            }
            Some(ERROR_UNABLE_TO_MOVE_REPLACEMENT_2) => {
                if bak.exists() && !dst.exists() {
                    let _ = move_exclusive(&bak, dst);
                }
                Err(err)
            }
            _ => {
                let _ = unlink(&bak);
                Err(err)
            }
        }
    }

    fn replace_if_exact(src: &Path, dst: &Path, expected_dst: &[u8]) -> io::Result<()> {
        for attempt in 0..TRIES {
            match read_raw_optional_io(dst) {
                Ok(Some(cur)) if cur.as_slice() == expected_dst => {}
                Ok(Some(_)) => {
                    return Err(io::Error::other(format!(
                        "nested rollback superseded by newer write; copy preserved at {}",
                        src.display()
                    )));
                }
                Ok(None) => match move_exclusive(src, dst) {
                    Ok(()) => return Ok(()),
                    Err(e) if is_exists(&e) => continue,
                    Err(e) => return Err(e),
                },
                Err(e) if is_held_replace(&e) && attempt + 1 < TRIES => {
                    std::thread::sleep(WAIT);
                    continue;
                }
                Err(e) => return Err(e),
            }
            let rb2 = temp_path(dst);
            let dst_w = wide(dst);
            let src_w = wide(src);
            let rb2_w = wide(&rb2);
            // SAFETY: all three slices are NUL-terminated UTF-16 buffers valid for the call.
            let ok = unsafe {
                ReplaceFileW(
                    dst_w.as_ptr(),
                    src_w.as_ptr(),
                    rb2_w.as_ptr(),
                    REPLACEFILE_IGNORE_MERGE_ERRORS,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                )
            };
            if ok != 0 {
                if fs::read(&rb2).as_deref().ok() == Some(expected_dst) {
                    let _ = unlink(&rb2);
                    return Ok(());
                }
                return Err(io::Error::other(format!(
                    "nested rollback conflicted with newer write; copy preserved at {}",
                    rb2.display()
                )));
            }
            let err = io::Error::last_os_error();
            if err.raw_os_error() == Some(ERROR_UNABLE_TO_MOVE_REPLACEMENT_2) {
                if rb2.exists() && !dst.exists() {
                    if let Err(move_err) = move_exclusive(&rb2, dst) {
                        return Err(io::Error::other(format!(
                            "nested rollback failed ({err}) and restoring backup failed ({move_err}); copy preserved at {}",
                            rb2.display()
                        )));
                    }
                    return Err(err);
                }
                if rb2.exists() {
                    return Err(io::Error::other(format!(
                        "nested rollback failed ({err}); copy preserved at {}",
                        rb2.display()
                    )));
                }
            } else {
                let _ = unlink(&rb2);
            }
            if matches!(err.raw_os_error(), Some(ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND)) {
                continue;
            }
            if is_held_replace(&err) && attempt + 1 < TRIES {
                std::thread::sleep(WAIT);
                continue;
            }
            return Err(err);
        }
        Err(io::Error::other("nested rollback retries exhausted"))
    }

    pub(super) fn rollback_from_backup(bak: &Path, dst: &Path, expected_new: &[u8]) -> io::Result<()> {
        let bak_bytes = fs::read(bak)?;
        for attempt in 0..TRIES {
            let cur = read_raw_optional_io(dst);
            match cur {
                Ok(Some(bytes)) if bytes == expected_new => {}
                Ok(Some(_)) => return Ok(()),
                Ok(None) => match move_exclusive(bak, dst) {
                    Ok(()) => return Ok(()),
                    Err(e) if is_exists(&e) => continue,
                    Err(e) => return Err(e),
                },
                Err(e) if is_held_replace(&e) && attempt + 1 < TRIES => {
                    std::thread::sleep(WAIT);
                    continue;
                }
                Err(e) => return Err(e),
            }
            let rb_bak = temp_path(dst);
            let dst_w = wide(dst);
            let bak_w = wide(bak);
            let rb_bak_w = wide(&rb_bak);
            // SAFETY: all three slices are NUL-terminated UTF-16 buffers valid for the call.
            let ok = unsafe {
                ReplaceFileW(
                    dst_w.as_ptr(),
                    bak_w.as_ptr(),
                    rb_bak_w.as_ptr(),
                    REPLACEFILE_IGNORE_MERGE_ERRORS,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                )
            };
            if ok != 0 {
                match fs::read(&rb_bak) {
                    Ok(post) if post.as_slice() == expected_new => {
                        let _ = unlink(&rb_bak);
                        return Ok(());
                    }
                    Ok(_) => {
                        // An even newer external write landed during rollback; restore only if dst still holds bak_bytes.
                        return replace_if_exact(&rb_bak, dst, &bak_bytes);
                    }
                    Err(e) => {
                        return Err(io::Error::other(format!(
                            "could not verify rollback backup ({e}); copy preserved at {}",
                            rb_bak.display()
                        )));
                    }
                }
            }
            let err = io::Error::last_os_error();
            if err.raw_os_error() == Some(ERROR_UNABLE_TO_MOVE_REPLACEMENT_2) {
                if rb_bak.exists() && !dst.exists() {
                    if let Err(move_err) = move_exclusive(&rb_bak, dst) {
                        return Err(io::Error::other(format!(
                            "rollback replace failed ({err}) and restoring backup failed ({move_err}); copy preserved at {}",
                            rb_bak.display()
                        )));
                    }
                    return Err(err);
                }
                if rb_bak.exists() {
                    return Err(io::Error::other(format!(
                        "rollback replace failed ({err}); copy preserved at {}",
                        rb_bak.display()
                    )));
                }
            } else {
                let _ = unlink(&rb_bak);
            }
            if matches!(err.raw_os_error(), Some(ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND)) {
                continue;
            }
            if is_held_replace(&err) && attempt + 1 < TRIES {
                std::thread::sleep(WAIT);
                continue;
            }
            return Err(err);
        }
        Err(io::Error::other("rollback retries exhausted"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::atomic::testdir::TestDir;

    #[test]
    fn held_replace_retry_revalidates_and_preserves_competing_write() {
        let dir = TestDir::new("file-tx-held");
        let path = dir.path().join("marks.json");
        let tmp = temp_path(&path);
        fs::write(&path, b"orig").unwrap();
        fs::write(&tmp, b"mine").unwrap();

        let other_path = path.clone();
        let mut attempts = 0u32;
        let outcome = publish_replace_with_ops(
            &path,
            &tmp,
            b"orig",
            b"mine",
            5,
            Duration::from_millis(15),
            |e| e.raw_os_error() == Some(32),
            |_src, _dst| {
                attempts += 1;
                if attempts == 1 {
                    let p = other_path.clone();
                    std::thread::spawn(move || {
                        std::thread::sleep(Duration::from_millis(5));
                        fs::write(&p, b"other-save").unwrap();
                    })
                    .join()
                    .unwrap();
                    Err(io::Error::from_raw_os_error(32))
                } else {
                    panic!("retry must revalidate and conflict before attempting a second replace");
                }
            },
            |_, _, _| panic!("rollback must not run when replace was refused"),
        )
        .unwrap();

        assert_eq!(outcome, PublishOutcome::Conflict);
        assert_eq!(attempts, 1);
        assert_eq!(fs::read(&path).unwrap(), b"other-save");
        assert!(!tmp.exists());
    }

    #[test]
    fn check_to_swap_race_rolls_back_and_preserves_competing_write() {
        let dir = TestDir::new("file-tx-swap-race");
        let path = dir.path().join("marks.json");
        let tmp = temp_path(&path);
        let bak = temp_path(&path);
        fs::write(&path, b"orig").unwrap();
        fs::write(&tmp, b"mine").unwrap();

        let mut rolled_back = false;
        let outcome = publish_replace_with_ops(
            &path,
            &tmp,
            b"orig",
            b"mine",
            1,
            Duration::ZERO,
            |_| false,
            |src, dst| {
                // Simulate a competing write landing between re-read and swap.
                fs::write(&bak, b"other-save").unwrap();
                fs::rename(src, dst)?;
                Ok(SwapOutcome::Swapped(bak.clone()))
            },
            |backup, dst, expected_new| {
                rolled_back = true;
                assert_eq!(fs::read(dst).unwrap(), expected_new);
                fs::rename(backup, dst).unwrap();
                Ok(())
            },
        )
        .unwrap();

        assert_eq!(outcome, PublishOutcome::Conflict);
        assert!(rolled_back);
        assert_eq!(fs::read(&path).unwrap(), b"other-save");
        assert!(!tmp.exists());
        assert!(!bak.exists());
    }

    #[test]
    fn failed_rollback_preserves_backup_and_returns_error() {
        let dir = TestDir::new("file-tx-rollback-fail");
        let path = dir.path().join("marks.json");
        let tmp = temp_path(&path);
        let bak = temp_path(&path);
        fs::write(&path, b"orig").unwrap();
        fs::write(&tmp, b"mine").unwrap();

        let err = publish_replace_with_ops(
            &path,
            &tmp,
            b"orig",
            b"mine",
            1,
            Duration::ZERO,
            |_| false,
            |src, dst| {
                fs::write(&bak, b"other-save").unwrap();
                fs::rename(src, dst)?;
                Ok(SwapOutcome::Swapped(bak.clone()))
            },
            |_backup, _dst, _expected_new| Err(io::Error::other("simulated reverse swap failure")),
        )
        .unwrap_err();

        let msg = err.to_string();
        assert!(msg.contains(&bak.display().to_string()), "error must preserve backup path: {msg}");
        assert_eq!(fs::read(&bak).unwrap(), b"other-save");
    }

    #[test]
    fn unreadable_destination_after_swap_preserves_backup() {
        let dir = TestDir::new("file-tx-dest-unreadable");
        let path = dir.path().join("marks.json");
        let tmp = temp_path(&path);
        let bak = temp_path(&path);
        fs::write(&path, b"orig").unwrap();
        fs::write(&tmp, b"mine").unwrap();

        let err = publish_replace_with_ops(
            &path,
            &tmp,
            b"orig",
            b"mine",
            1,
            Duration::ZERO,
            |_| false,
            |_src, dst| {
                fs::write(&bak, b"other-save").unwrap();
                // Replace destination with a directory so read_raw_optional_io fails.
                fs::remove_file(dst)?;
                fs::create_dir(dst)?;
                Ok(SwapOutcome::Swapped(bak.clone()))
            },
            |_, _, _| panic!("rollback must not run when destination cannot be verified"),
        )
        .unwrap_err();

        let msg = err.to_string();
        assert!(msg.contains(&bak.display().to_string()), "error must preserve backup path: {msg}");
        assert_eq!(fs::read(&bak).unwrap(), b"other-save");
        fs::remove_dir(&path).unwrap();
    }

    #[test]
    fn nested_rollback_fourth_write_preserves_backup_and_returns_error() {
        let dir = TestDir::new("file-tx-nested-fourth");
        let path = dir.path().join("marks.json");
        let tmp = temp_path(&path);
        let bak = temp_path(&path);
        fs::write(&path, b"orig").unwrap();
        fs::write(&tmp, b"mine").unwrap();

        let err = publish_replace_with_ops(
            &path,
            &tmp,
            b"orig",
            b"mine",
            1,
            Duration::ZERO,
            |_| false,
            |src, dst| {
                fs::write(&bak, b"other-save").unwrap();
                fs::rename(src, dst)?;
                Ok(SwapOutcome::Swapped(bak.clone()))
            },
            |backup, dst, _expected_new| {
                let bak_bytes = fs::read(backup)?;
                // Simulate third arriving before reverse swap and fourth arriving before forward swap.
                fs::write(dst, b"third")?;
                fs::write(backup, b"fourth")?;
                check_nested_swap_backup(backup, &bak_bytes)
            },
        )
        .unwrap_err();

        let msg = err.to_string();
        assert!(msg.contains(&bak.display().to_string()), "error must preserve backup path: {msg}");
        assert_eq!(fs::read(&bak).unwrap(), b"fourth");
        assert_eq!(fs::read(&path).unwrap(), b"third");
    }

    #[cfg(windows)]
    #[test]
    fn windows_held_destination_revalidates_before_retry_and_preserves_other_save() {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_SHARE_READ: u32 = 0x1;
        const FILE_SHARE_WRITE: u32 = 0x2;

        let dir = TestDir::new("file-tx-win-held");
        let path = dir.path().join("marks.json");
        fs::write(&path, b"\"orig\"\n").unwrap();

        // Hold destination without FILE_SHARE_DELETE so ReplaceFileW fails with a sharing violation.
        let holder = fs::OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
            .open(&path)
            .unwrap();
        let writer_path = path.clone();
        let writer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(25));
            fs::write(&writer_path, b"\"other-save\"\n").unwrap();
            drop(holder);
        });

        let outcome = publish_json_if_unchanged(&path, "marks.json", Some(b"\"orig\"\n"), &"mine").unwrap();
        writer.join().unwrap();

        assert_eq!(outcome, PublishOutcome::Conflict);
        assert_eq!(fs::read(&path).unwrap(), b"\"other-save\"\n");
        let tmps = fs::read_dir(dir.path())
            .unwrap()
            .filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().ends_with(".tmp"))
            .count();
        assert_eq!(tmps, 0);
    }

    #[cfg(windows)]
    #[test]
    fn windows_create_exclusive_refuses_existing_destination() {
        let dir = TestDir::new("file-tx-win-create");
        let path = dir.path().join("marks.json");
        fs::write(&path, b"\"existing\"\n").unwrap();
        let tmp = temp_path(&path);
        fs::write(&tmp, b"\"mine\"\n").unwrap();
        let outcome = publish_create_exclusive(&path, &tmp).unwrap();
        assert_eq!(outcome, PublishOutcome::Conflict);
        assert_eq!(fs::read(&path).unwrap(), b"\"existing\"\n");
        assert!(!tmp.exists());
    }
}
