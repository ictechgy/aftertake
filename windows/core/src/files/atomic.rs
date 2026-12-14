//! Writes that are never seen half done: a temp file in the same folder, then a rename over the target
//! (DESIGN.md: "Writes are temp file + rename"). Text is written with LF on every system, so the Mac app,
//! the Windows app and the engine write the same bytes for the same data.
//!
//! On Windows a rename fails while another program holds the target (a virus scanner, a sync client, the
//! other side reading it): errors 5 (access denied), 32 (sharing violation) and 1224 (a user-mapped section
//! is open). Those are tried again for about 2 s, as the engine's `_os.replace` does. Every other error, and
//! every error on macOS, is returned at once.

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::Serialize;

use crate::error::{CoreError, Result};

/// The Windows errors that mean "held by someone else for a moment": ERROR_ACCESS_DENIED,
/// ERROR_SHARING_VIOLATION, ERROR_USER_MAPPED_FILE.
pub const HELD: [i32; 3] = [5, 32, 1224];
pub const TRIES: u32 = 40;
pub const WAIT: Duration = Duration::from_millis(50);

/// Whether an error is Windows saying the file is held. Never true elsewhere (there 5 is EIO and 32 EPIPE).
pub fn is_held(err: &io::Error) -> bool {
    cfg!(windows) && err.raw_os_error().is_some_and(|code| HELD.contains(&code))
}

/// The retry loop, with the operation and the "held" test given (so it is tested on a Mac).
pub fn retry_held<T>(tries: u32, wait: Duration, held: impl Fn(&io::Error) -> bool, mut op: impl FnMut() -> io::Result<T>) -> io::Result<T> {
    let mut left = tries.max(1);
    loop {
        match op() {
            Ok(v) => return Ok(v),
            Err(e) => {
                left -= 1;
                if left == 0 || !held(&e) {
                    return Err(e);
                }
            }
        }
        std::thread::sleep(wait);
    }
}

/// Renames `src` over `dst` (replacing it), trying again while Windows holds the target.
pub fn replace(src: &Path, dst: &Path) -> io::Result<()> {
    retry_held(TRIES, WAIT, is_held, || fs::rename(src, dst))
}

/// Removes a file. True when it is gone (or was not there), false when Windows still holds it after the
/// tries (the caller decides whether that matters).
pub fn unlink(path: &Path) -> io::Result<bool> {
    match retry_held(8, WAIT, is_held, || fs::remove_file(path)) {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(true),
        Err(e) if is_held(&e) => Ok(false),
        Err(e) => Err(e),
    }
}

static COUNTER: AtomicU64 = AtomicU64::new(0);

/// Eight hex digits no other write of this process, and hardly any other process, is using now.
pub(crate) fn token() -> String {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let mut x = nanos ^ (u64::from(std::process::id()) << 32) ^ n.wrapping_mul(0x9E37_79B9_7F4A_7C15);
    x ^= x >> 33;
    x = x.wrapping_mul(0xFF51_AFD7_ED55_8CCD);
    x ^= x >> 33;
    format!("{:08x}", x as u32)
}

/// The temp file a write of `target` goes through: `.<name>.<8 hex>.tmp` beside it (the Mac app's and the
/// engine's shape, so each side's clean-up knows the other's leftovers).
pub fn temp_path(target: &Path) -> PathBuf {
    let name = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    target.with_file_name(format!(".{name}.{}.tmp", token()))
}

/// Writes `bytes` to `path` so a reader sees the old file or the new one, never a part. Makes the folder.
pub fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let err = |e: io::Error| CoreError::io(path, e);
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        fs::create_dir_all(dir).map_err(err)?;
    }
    let tmp = temp_path(path);
    let written = (|| {
        let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(bytes)?;
        f.flush()?;
        drop(f); // closed before the rename: Windows will not move an open file
        replace(&tmp, path)
    })();
    if let Err(e) = written {
        let _ = fs::remove_file(&tmp);
        return Err(err(e));
    }
    Ok(())
}

/// A value as the project files hold it: pretty, keys sorted, no escaped slashes, LF, a final newline.
/// (Sorted keys, as the Mac app writes: a file written twice from the same data is the same bytes.)
pub fn to_json_text<T: Serialize + ?Sized>(file: &str, value: &T) -> Result<String> {
    let encode = |e: serde_json::Error| CoreError::Encode { file: file.to_string(), message: e.to_string() };
    // through a Value: its objects are ordered maps, so the keys come out sorted whatever the struct's order
    let doc = serde_json::to_value(value).map_err(encode)?;
    let mut text = serde_json::to_string_pretty(&doc).map_err(encode)?;
    text.push('\n');
    Ok(text)
}

/// Writes a value as JSON, atomically.
pub fn write_json_atomic<T: Serialize + ?Sized>(path: &Path, value: &T) -> Result<()> {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    write_atomic(path, to_json_text(&name, value)?.as_bytes())
}

#[cfg(test)]
pub(crate) mod testdir {
    use std::path::{Path, PathBuf};

    /// A folder of this test's own under the system temp folder, removed when dropped.
    pub struct TestDir(pub PathBuf);

    impl TestDir {
        pub fn new(label: &str) -> TestDir {
            let dir = std::env::temp_dir().join(format!("aftertake-core-{label}-{}", super::token()));
            std::fs::create_dir_all(&dir).unwrap();
            TestDir(dir)
        }

        pub fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::testdir::TestDir;
    use super::*;
    use serde_json::json;
    use std::cell::Cell;

    fn os_error(code: i32) -> io::Error {
        io::Error::from_raw_os_error(code)
    }

    #[test]
    fn a_held_file_is_tried_again_and_anything_else_is_not() {
        let held = |e: &io::Error| e.raw_os_error().is_some_and(|c| HELD.contains(&c));
        for code in HELD {
            let calls = Cell::new(0);
            let out = retry_held(40, Duration::ZERO, held, || {
                calls.set(calls.get() + 1);
                if calls.get() < 4 { Err(os_error(code)) } else { Ok("done") }
            });
            assert_eq!((out.unwrap(), calls.get()), ("done", 4), "{code}");
        }
        let calls = Cell::new(0);
        let out: io::Result<()> = retry_held(40, Duration::ZERO, held, || {
            calls.set(calls.get() + 1);
            Err(os_error(2))
        });
        assert_eq!((out.unwrap_err().raw_os_error(), calls.get()), (Some(2), 1));
        // held to the end: the last error comes back after exactly `tries` attempts
        let calls = Cell::new(0);
        let out: io::Result<()> = retry_held(5, Duration::ZERO, held, || {
            calls.set(calls.get() + 1);
            Err(os_error(32))
        });
        assert_eq!((out.unwrap_err().raw_os_error(), calls.get()), (Some(32), 5));
        let calls = Cell::new(0);
        let _ = retry_held(0, Duration::ZERO, held, || -> io::Result<()> {
            calls.set(calls.get() + 1);
            Err(os_error(5))
        });
        assert_eq!(calls.get(), 1);
    }

    #[test]
    fn only_windows_reads_these_codes_as_held() {
        assert_eq!(is_held(&os_error(32)), cfg!(windows));
        assert!(!is_held(&os_error(2)));
        assert!(!is_held(&io::Error::new(io::ErrorKind::PermissionDenied, "no code")));
    }

    #[test]
    fn a_write_replaces_the_file_and_leaves_nothing_behind() {
        let dir = TestDir::new("atomic");
        let path = dir.path().join("새 폴더").join("marks.json");
        write_atomic(&path, b"one").unwrap();
        write_atomic(&path, b"two").unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"two");
        let names: Vec<String> = fs::read_dir(path.parent().unwrap()).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        assert_eq!(names, ["marks.json"]);
        assert!(unlink(&path).unwrap());
        assert!(unlink(&path).unwrap());                       // already gone is gone
        // a target that cannot be replaced (it is a folder with something in it): an error, and no temp file left
        let blocked = dir.path().join("blocked");
        fs::create_dir_all(blocked.join("inside")).unwrap();
        let e = write_atomic(&blocked, b"x").unwrap_err();
        assert_eq!(e.code(), "io");
        assert_eq!(fs::read_dir(dir.path()).unwrap().filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().ends_with(".tmp")).count(), 0);
    }

    #[test]
    fn json_is_written_sorted_with_lf_and_korean_as_it_is() {
        #[derive(Serialize)]
        struct Out {
            zebra: i64,
            alpha: &'static str,
            #[serde(flatten)]
            extra: std::collections::BTreeMap<String, serde_json::Value>,
        }
        let value = Out { zebra: 1, alpha: "가/나", extra: [("mid".to_string(), json!({"b": 1, "a": [1.5, 2]}))].into() };
        let text = to_json_text("x.json", &value).unwrap();
        assert_eq!(text, "{\n  \"alpha\": \"가/나\",\n  \"mid\": {\n    \"a\": [\n      1.5,\n      2\n    ],\n    \"b\": 1\n  },\n  \"zebra\": 1\n}\n");
        assert!(!text.contains('\r'));
        let dir = TestDir::new("json");
        let path = dir.path().join("x.json");
        write_json_atomic(&path, &value).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), text);
    }

    #[test]
    fn temp_names_differ_and_sit_beside_the_target() {
        let a = temp_path(Path::new("/p/곡/marks.json"));
        let b = temp_path(Path::new("/p/곡/marks.json"));
        assert_ne!(a, b);
        let name = a.file_name().unwrap().to_string_lossy().into_owned();
        assert!(name.starts_with(".marks.json.") && name.ends_with(".tmp") && name.len() == ".marks.json.".len() + 8 + 4, "{name}");
        assert_eq!(a.parent(), Some(Path::new("/p/곡")));
    }
}
