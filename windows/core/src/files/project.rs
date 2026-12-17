//! One project folder (`ProjectFiles.swift`): read a file, write a file, and tell whether a file changed
//! since this side last read or wrote it.
//!
//! The app and the engine share state only through these files, one writer per file (DESIGN.md). Nothing
//! here watches the folder with an OS API: the Mac app polls `(mtime, size)`, and so does this, which
//! behaves the same on a network share, under a sync client, and on both systems.

use std::collections::HashMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime};

use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;

use super::atomic::write_json_atomic;
use super::names::refuse_relative;
use crate::error::{CoreError, Result};
use crate::model::guard_schema_version;

/// What says "this file changed": its modification time and its size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FileStamp {
    pub mtime: SystemTime,
    pub size: u64,
}

impl FileStamp {
    pub fn at(path: &Path) -> Option<FileStamp> {
        let meta = fs::metadata(path).ok()?;
        Some(FileStamp { mtime: meta.modified().ok()?, size: meta.len() })
    }
}

#[derive(Debug)]
pub struct ProjectFiles {
    root: PathBuf,
    last_seen: HashMap<String, Option<FileStamp>>,
}

impl ProjectFiles {
    pub fn new(root: impl Into<PathBuf>) -> ProjectFiles {
        ProjectFiles { root: root.into(), last_seen: HashMap::new() }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    /// The path of a file of the project (`"marks.json"`, `"candidates/c1.wav"`).
    pub fn path(&self, name: &str) -> PathBuf {
        name.split('/').fold(self.root.clone(), |p, part| p.join(part))
    }

    /// Whether the file is there (`read` gives None both for a missing file and one that does not decode).
    pub fn exists(&self, name: &str) -> bool {
        self.path(name).exists()
    }

    /// The file, or None when it is missing or is not what the contract says (as the Mac app reads: a file
    /// half understood is not used).
    pub fn read<T: DeserializeOwned>(&self, name: &str) -> Option<T> {
        self.read_checked(name).ok().flatten()
    }

    /// The file; `Ok(None)` when it is not there, an error when it is there and cannot be read or decoded.
    pub fn read_checked<T: DeserializeOwned>(&self, name: &str) -> Result<Option<T>> {
        let path = self.path(name);
        let bytes = match fs::read(&path) {
            Ok(b) => b,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(CoreError::io(path, e)),
        };
        serde_json::from_slice(&bytes)
            .map(Some)
            .map_err(|e| CoreError::Decode { file: name.to_string(), message: e.to_string() })
    }

    /// Writes a file of this side's own, atomically, and remembers its stamp (so `changed` does not report
    /// our own write).
    ///
    /// Refused, with nothing written, when the file on disk says a newer `schema_version` than this build
    /// knows: a newer app wrote it, and writing our older shape over it would lose what it added.
    pub fn write<T: Serialize + ?Sized>(&mut self, name: &str, value: &T) -> Result<()> {
        if let Some(why) = refuse_relative(name) {
            return Err(CoreError::InvalidName { name: name.to_string(), why });
        }
        let path = self.path(name);
        match fs::read(&path) {
            Ok(bytes) => {
                // a file that is not JSON guards nothing: it is replaced, as on the Mac
                if let Ok(on_disk) = serde_json::from_slice::<Value>(&bytes) {
                    guard_schema_version(name, &on_disk)?;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(CoreError::io(&path, e)),
        }
        let out = write_json_atomic(&path, value);
        // as on the Mac: written or not, the file on disk is what the next check compares against
        self.last_seen.insert(name.to_string(), FileStamp::at(&path));
        out
    }

    pub fn mark_seen(&mut self, name: &str) {
        self.last_seen.insert(name.to_string(), FileStamp::at(&self.path(name)));
    }

    pub fn stamp(&self, name: &str) -> Option<FileStamp> {
        FileStamp::at(&self.path(name))
    }

    /// The stamp the file had when it was last read or written through this value (none: never, or not there).
    pub fn seen(&self, name: &str) -> Option<FileStamp> {
        self.last_seen.get(name).copied().flatten()
    }

    /// True when the file changed since we last read or wrote it (and records the new stamp). A file never
    /// asked about counts as changed once it exists.
    pub fn changed(&mut self, name: &str) -> bool {
        let now = self.stamp(name);
        let before = self.last_seen.get(name).copied().flatten();
        if now != before {
            self.last_seen.insert(name.to_string(), now);
            return true;
        }
        false
    }
}

/// The project folders in a projects folder: those with a `project.json`, not hidden, by name.
pub fn list_projects(projects_dir: &Path) -> Vec<PathBuf> {
    let Ok(items) = fs::read_dir(projects_dir) else { return Vec::new() };
    let mut found: Vec<PathBuf> = items
        .filter_map(|e| e.ok())
        .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
        .map(|e| e.path())
        .filter(|p| p.join("project.json").is_file())
        .collect();
    found.sort_by_key(|p| p.file_name().map(|n| n.to_os_string()));
    found
}

/// Asks about several files at once: which of them changed since the last ask.
#[derive(Debug)]
pub struct Poller {
    files: ProjectFiles,
    names: Vec<String>,
}

impl Poller {
    /// Starts from the files as they are now: the first `poll` reports only what changes after this.
    pub fn new(root: impl Into<PathBuf>, names: &[&str]) -> Poller {
        let mut files = ProjectFiles::new(root);
        let names: Vec<String> = names.iter().map(|n| n.to_string()).collect();
        for name in &names {
            files.changed(name);
        }
        Poller { files, names }
    }

    /// The names that changed (appeared, were replaced, or went away) since the last call, in the given order.
    pub fn poll(&mut self) -> Vec<String> {
        let files = &mut self.files;
        self.names.iter().filter(|name| files.changed(name)).cloned().collect()
    }

    /// Polls on a thread of its own every `interval` and hands each non-empty set of names to `on_change`.
    /// Stops when the handle is stopped or dropped.
    pub fn spawn(mut self, interval: Duration, mut on_change: impl FnMut(Vec<String>) + Send + 'static) -> PollHandle {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let thread = std::thread::Builder::new()
            .name("aftertake-poll".into())
            .spawn(move || {
                // sleep in short steps so a stop is answered quickly whatever the interval
                let step = interval.min(Duration::from_millis(20)).max(Duration::from_millis(1));
                let mut waited = Duration::ZERO;
                while !flag.load(Ordering::Relaxed) {
                    std::thread::sleep(step);
                    waited += step;
                    if waited < interval {
                        continue;
                    }
                    waited = Duration::ZERO;
                    let changed = self.poll();
                    if !changed.is_empty() {
                        on_change(changed);
                    }
                }
            })
            .ok();
        PollHandle { stop, thread }
    }
}

/// A running poll. Dropping it stops the thread and waits for it.
#[derive(Debug)]
pub struct PollHandle {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl PollHandle {
    pub fn stop(mut self) {
        self.finish();
    }

    fn finish(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

impl Drop for PollHandle {
    fn drop(&mut self) {
        self.finish();
    }
}

#[cfg(test)]
mod tests {
    use super::super::atomic::testdir::TestDir;
    use super::*;
    use crate::model::{MarksFile, SCHEMA_VERSION};
    use serde_json::json;
    use std::sync::mpsc;

    /// Rewrites a file with a later mtime than it had (a write within the clock's step would look unchanged
    /// when the size is the same too).
    fn touch_later(path: &Path, text: &str) {
        let before = FileStamp::at(path).map(|s| s.mtime);
        fs::write(path, text).unwrap();
        let later = before.unwrap_or_else(SystemTime::now) + Duration::from_secs(2);
        fs::File::options().write(true).open(path).unwrap().set_modified(later).unwrap();
    }

    #[test]
    fn a_file_reads_back_and_our_own_write_is_no_change() {
        let dir = TestDir::new("project");
        let mut files = ProjectFiles::new(dir.path());
        assert!(!files.exists("marks.json"));
        assert_eq!(files.read::<MarksFile>("marks.json"), None);
        assert!(!files.changed("marks.json"));                 // not there, and never was

        let marks = MarksFile::new(vec![]);
        files.write("marks.json", &marks).unwrap();
        assert!(files.exists("marks.json"));
        assert!(!files.changed("marks.json"));                 // we wrote it
        assert_eq!(files.read::<MarksFile>("marks.json"), Some(marks));
        assert!(fs::read_to_string(files.path("marks.json")).unwrap().ends_with("}\n"));

        touch_later(&files.path("marks.json"), "{\"schema_version\": 1, \"marks\": []}");
        assert!(files.changed("marks.json"));                  // someone else did
        assert!(!files.changed("marks.json"));                 // told once
        fs::remove_file(files.path("marks.json")).unwrap();
        assert!(files.changed("marks.json"));                  // gone is a change too
    }

    #[test]
    fn a_file_that_does_not_decode_reads_as_none_and_says_why_when_asked() {
        let dir = TestDir::new("decode");
        let files = ProjectFiles::new(dir.path());
        fs::write(files.path("marks.json"), "{\"marks\": []}").unwrap();       // schema_version is required
        assert_eq!(files.read::<MarksFile>("marks.json"), None);
        let e = files.read_checked::<MarksFile>("marks.json").unwrap_err();
        assert_eq!(e.code(), "decode");
        assert!(e.to_string().contains("schema_version"), "{e}");
        assert!(files.read_checked::<MarksFile>("none.json").unwrap().is_none());
    }

    #[test]
    fn a_newer_file_is_not_written_over() {
        let dir = TestDir::new("guard");
        let mut files = ProjectFiles::new(dir.path());
        let newer = format!("{{\"schema_version\": {}.0, \"marks\": [], \"added_later\": true}}", SCHEMA_VERSION + 1);
        fs::write(files.path("marks.json"), &newer).unwrap();
        let e = files.write("marks.json", &MarksFile::new(vec![])).unwrap_err();
        match &e {
            CoreError::UnsupportedSchemaVersion { file, found, supported } => {
                assert_eq!((file.as_str(), *found, *supported), ("marks.json", SCHEMA_VERSION + 1, SCHEMA_VERSION));
            }
            other => panic!("{other}"),
        }
        assert_eq!(fs::read_to_string(files.path("marks.json")).unwrap(), newer);
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);              // and no temp file
        // the same version, an older one, no version, and a file that is not JSON are all written over
        for old in ["{\"schema_version\": 1}", "{\"schema_version\": 0}", "{}", "not json", "[1, 2]"] {
            fs::write(files.path("marks.json"), old).unwrap();
            files.write("marks.json", &MarksFile::new(vec![])).unwrap();
            assert_eq!(files.read::<MarksFile>("marks.json"), Some(MarksFile::new(vec![])), "{old}");
        }
    }

    #[test]
    fn a_name_outside_the_folder_or_unfit_for_windows_is_refused() {
        let dir = TestDir::new("names");
        let mut files = ProjectFiles::new(dir.path().join("p"));
        for bad in ["../x.json", "nul.json", "a:b.json", "sub/con", ""] {
            assert_eq!(files.write(bad, &json!({})).unwrap_err().code(), "invalid_name", "{bad}");
        }
        files.write("sub/폴더/x.json", &json!({"a": 1})).unwrap();                // folders are made
        assert_eq!(files.read::<Value>("sub/폴더/x.json"), Some(json!({"a": 1})));
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn projects_are_the_folders_with_a_project_json() {
        let dir = TestDir::new("list");
        for name in ["나-곡", "가-곡", ".hidden", "empty"] {
            fs::create_dir_all(dir.path().join(name)).unwrap();
        }
        for name in ["나-곡", "가-곡", ".hidden"] {
            fs::write(dir.path().join(name).join("project.json"), "{}").unwrap();
        }
        fs::write(dir.path().join("project.json"), "{}").unwrap();
        let names: Vec<String> = list_projects(dir.path()).iter().map(|p| p.file_name().unwrap().to_string_lossy().into_owned()).collect();
        assert_eq!(names, ["가-곡", "나-곡"]);
        assert!(list_projects(&dir.path().join("nowhere")).is_empty());
    }

    #[test]
    fn the_poller_reports_what_changed_since_it_was_last_asked() {
        let dir = TestDir::new("poll");
        fs::write(dir.path().join("candidates.json"), "{}").unwrap();
        let mut poller = Poller::new(dir.path(), &["candidates.json", "master.json", "stems.json"]);
        assert!(poller.poll().is_empty());                     // what was there at the start is not news
        fs::write(dir.path().join("master.json"), "{}").unwrap();
        touch_later(&dir.path().join("candidates.json"), "{ }");
        assert_eq!(poller.poll(), ["candidates.json", "master.json"]);
        assert!(poller.poll().is_empty());

        let (tx, rx) = mpsc::channel();
        let handle = poller.spawn(Duration::from_millis(10), move |names| {
            let _ = tx.send(names);
        });
        fs::write(dir.path().join("stems.json"), "{}").unwrap();
        assert_eq!(rx.recv_timeout(Duration::from_secs(10)).unwrap(), ["stems.json"]);
        handle.stop();
        fs::write(dir.path().join("master.json"), "{\"later\": 1}").unwrap();
        assert!(rx.recv_timeout(Duration::from_millis(100)).is_err());   // stopped: no more news
    }
}
