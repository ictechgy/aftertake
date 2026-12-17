//! Audio the phone can play and keep small: an asset asked for with `?format=alac` (what the iPhone app
//! asks) or `?format=aac` is made into an `.m4a` once, kept in the app's own cache (never in the project),
//! and served from there until the source file changes (`alacURLIfPossible` on the Mac).
//!
//! The Mac app uses `afconvert`; on Windows there is none, so FFmpeg does it (the one beside the app, the
//! engine's, or one on `PATH`: [`crate::audio::pcm::find_ffmpeg`]). A Mac running these tests uses
//! `afconvert`, else FFmpeg. With neither, or when making it fails, the original file is served.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use super::crypto::sha256_hex;

/// The formats a transcode makes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Codec {
    /// Apple Lossless in M4A: what the iPhone app asks for
    Alac,
    /// AAC 256 kbps in M4A
    Aac,
}

impl Codec {
    pub fn from_query(format: &str) -> Option<Codec> {
        match format.to_ascii_lowercase().as_str() {
            "alac" => Some(Codec::Alac),
            "aac" | "m4a" => Some(Codec::Aac),
            _ => None,
        }
    }

    fn name(self) -> &'static str {
        match self {
            Codec::Alac => "alac",
            Codec::Aac => "aac",
        }
    }
}

/// The program that makes an M4A.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Tool {
    Ffmpeg(PathBuf),
    Afconvert(PathBuf),
}

impl Tool {
    /// The tool at a path the caller named: `afconvert` by its name, anything else is taken as an FFmpeg.
    pub fn at(path: &Path) -> Tool {
        let name = path.file_stem().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default();
        if name == "afconvert" {
            Tool::Afconvert(path.to_path_buf())
        } else {
            Tool::Ffmpeg(path.to_path_buf())
        }
    }

    /// The one this machine has: `afconvert` on a Mac, else FFmpeg; None without either.
    pub fn find() -> Option<Tool> {
        #[cfg(target_os = "macos")]
        {
            let af = Path::new("/usr/bin/afconvert");
            if af.is_file() {
                return Some(Tool::Afconvert(af.to_path_buf()));
            }
        }
        crate::audio::pcm::find_ffmpeg().map(Tool::Ffmpeg)
    }

    fn command(&self, codec: Codec, source: &Path, out: &Path) -> Command {
        match self {
            Tool::Ffmpeg(p) => {
                let mut c = Command::new(p);
                c.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i"]).arg(source).args(["-vn", "-map_metadata", "-1"]);
                match codec {
                    Codec::Alac => c.args(["-c:a", "alac"]),
                    Codec::Aac => c.args(["-c:a", "aac", "-b:a", "256k"]),
                };
                c.args(["-f", "ipod"]).arg(out);
                c
            }
            Tool::Afconvert(p) => {
                let mut c = Command::new(p);
                match codec {
                    Codec::Alac => c.args(["-f", "m4af", "-d", "alac"]),
                    Codec::Aac => c.args(["-f", "m4af", "-d", "aac", "-b", "256000"]),
                };
                c.arg(source).arg(out);
                c
            }
        }
    }
}

/// The extensions a transcode is made from (a raw `.f32` codec preview is served as it is).
const SOURCES: [&str; 6] = ["wav", "aiff", "aif", "caf", "flac", "mp3"];
/// The most transcodes at once.
const AT_ONCE: usize = 2;
const TIMEOUT: Duration = Duration::from_secs(120);
pub const CACHE_BUDGET_BYTES: u64 = 512 * 1024 * 1024;
const STALE_TEMP_AGE: Duration = Duration::from_secs(600);

/// Removes expired temp `.tmp.m4a` files and evicts oldest `.m4a` cache files when total exceeds `max_bytes`.
pub fn prune_cache(dir: &Path, max_bytes: u64, keep: Option<&Path>, stale_temp_age: Duration) {
    let Ok(root_meta) = std::fs::symlink_metadata(dir) else { return };
    if root_meta.file_type().is_symlink() || !root_meta.is_dir() {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let now = SystemTime::now();
    let mut total_bytes: u64 = 0;
    let mut evictable: Vec<(PathBuf, u64, SystemTime)> = Vec::new();

    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        if meta.file_type().is_symlink() || !meta.is_file() {
            continue;
        }
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        let modified = meta.modified().unwrap_or(UNIX_EPOCH);
        if name_str.starts_with('.') && name_str.ends_with(".tmp.m4a") {
            if now.duration_since(modified).unwrap_or_default() >= stale_temp_age {
                let _ = std::fs::remove_file(&path);
            }
            continue;
        }
        let is_m4a = path.extension().is_some_and(|e| e.eq_ignore_ascii_case("m4a"));
        if !is_m4a || name_str.starts_with('.') {
            continue;
        }
        let size = meta.len();
        total_bytes = total_bytes.saturating_add(size);
        if keep != Some(path.as_path()) {
            evictable.push((path, size, modified));
        }
    }
    if total_bytes <= max_bytes {
        return;
    }
    evictable.sort_by_key(|(_, _, mtime)| *mtime);
    for (path, size, _) in evictable {
        if total_bytes <= max_bytes {
            break;
        }
        if std::fs::remove_file(&path).is_ok() {
            total_bytes = total_bytes.saturating_sub(size);
        }
    }
}

/// The cache of made M4As, with at most two being made at once and one file never made twice at once.
#[derive(Debug)]
pub struct Transcoder {
    dir: PathBuf,
    tool: Option<Tool>,
    running: Mutex<usize>,
    slots: Condvar,
    making: Mutex<HashSet<String>>,
    made: Condvar,
}

impl Transcoder {
    pub fn new(dir: PathBuf, tool: Option<Tool>) -> Transcoder {
        Transcoder { dir, tool, running: Mutex::new(0), slots: Condvar::new(), making: Mutex::new(HashSet::new()), made: Condvar::new() }
    }

    pub fn prune(&self) {
        prune_cache(&self.dir, CACHE_BUDGET_BYTES, None, STALE_TEMP_AGE);
    }

    pub fn tool(&self) -> Option<&Tool> {
        self.tool.as_ref()
    }

    /// The cached M4A of `source` in `codec`, made now if it is not there yet; `source` itself when it is not
    /// one to transcode, there is no tool, or making it fails.
    pub fn serve(&self, source: &Path, codec: Codec) -> PathBuf {
        let ext = source.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
        let Some(tool) = self.tool.as_ref().filter(|_| SOURCES.contains(&ext.as_str())) else { return source.to_path_buf() };
        let Ok(meta) = std::fs::metadata(source) else { return source.to_path_buf() };
        let mtime_ns = meta.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map_or(0, |d| d.as_nanos());
        let key = sha256_hex(&format!("{}|{}|{mtime_ns}|{}", source.to_string_lossy(), meta.len(), codec.name()));
        let dest = self.dir.join(format!("{key}.m4a"));
        if dest.is_file() {
            return dest;
        }
        // one maker per file: a second ask waits for the first and takes its result
        {
            let mut making = self.making.lock().unwrap_or_else(|e| e.into_inner());
            while making.contains(&key) {
                making = self.made.wait(making).unwrap_or_else(|e| e.into_inner());
            }
            if dest.is_file() {
                return dest;
            }
            making.insert(key.clone());
        }
        let made = self.make(tool, codec, source, &dest, &key);
        self.making.lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
        self.made.notify_all();
        if made {
            dest
        } else {
            source.to_path_buf()
        }
    }

    fn make(&self, tool: &Tool, codec: Codec, source: &Path, dest: &Path, key: &str) -> bool {
        {
            let mut running = self.running.lock().unwrap_or_else(|e| e.into_inner());
            while *running >= AT_ONCE {
                running = self.slots.wait(running).unwrap_or_else(|e| e.into_inner());
            }
            *running += 1;
        }
        let ok = self.run(tool, codec, source, dest, key);
        *self.running.lock().unwrap_or_else(|e| e.into_inner()) -= 1;
        self.slots.notify_one();
        ok
    }

    fn run(&self, tool: &Tool, codec: Codec, source: &Path, dest: &Path, key: &str) -> bool {
        if std::fs::create_dir_all(&self.dir).is_err() {
            return false;
        }
        let tmp = self.dir.join(format!(".{key}.{}.tmp.m4a", crate::files::atomic::token()));
        let mut command = tool.command(codec, source, &tmp);
        command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(crate::engine::CREATE_NO_WINDOW);
        }
        let Ok(mut child) = command.spawn() else { return false };
        let started = Instant::now();
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break Some(status),
                Ok(None) if started.elapsed() < TIMEOUT => std::thread::sleep(Duration::from_millis(20)),
                _ => {
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
            }
        };
        let ok = status.is_some_and(|s| s.success()) && tmp.is_file() && crate::files::replace(&tmp, dest).is_ok();
        if !ok {
            let _ = std::fs::remove_file(&tmp);
        } else {
            prune_cache(&self.dir, CACHE_BUDGET_BYTES, Some(dest), STALE_TEMP_AGE);
        }
        ok && dest.is_file()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_asked_and_what_is_used() {
        assert_eq!(Codec::from_query("ALAC"), Some(Codec::Alac));
        assert_eq!(Codec::from_query("aac"), Some(Codec::Aac));
        assert_eq!(Codec::from_query("wav"), None);
        assert_eq!(Tool::at(Path::new("/usr/bin/afconvert")), Tool::Afconvert("/usr/bin/afconvert".into()));
        assert_eq!(Tool::at(Path::new(r"C:\AfterTake\ffmpeg.exe")), Tool::Ffmpeg(r"C:\AfterTake\ffmpeg.exe".into()));
        // a raw codec preview, or no tool: the file itself
        let t = Transcoder::new(std::env::temp_dir().join("aftertake-none"), None);
        assert_eq!(t.serve(Path::new("/p/audio.wav"), Codec::Alac), PathBuf::from("/p/audio.wav"));
        let t = Transcoder::new(std::env::temp_dir().join("aftertake-none"), Some(Tool::Ffmpeg("/nowhere/ffmpeg".into())));
        assert_eq!(t.serve(Path::new("/p/work/codec-apple.f32"), Codec::Alac), PathBuf::from("/p/work/codec-apple.f32"));
    }

    #[test]
    fn prune_cache_evicts_oldest_m4a_and_stale_temps() {
        let dir = crate::files::atomic::testdir::TestDir::new("transcode-prune");
        let old_m4a = dir.path().join("old.m4a");
        let new_m4a = dir.path().join("new.m4a");
        let keep_m4a = dir.path().join("keep.m4a");
        let stale_tmp = dir.path().join(".dead.tmp.m4a");
        let fresh_tmp = dir.path().join(".live.tmp.m4a");
        let other = dir.path().join("notes.txt");
        for p in [&old_m4a, &new_m4a, &keep_m4a, &stale_tmp, &fresh_tmp, &other] {
            std::fs::write(p, vec![0x42u8; 100]).unwrap();
        }
        let old_time = SystemTime::now() - Duration::from_secs(3600);
        let mid_time = SystemTime::now() - Duration::from_secs(1200);
        std::fs::OpenOptions::new().write(true).open(&old_m4a).unwrap().set_modified(old_time).unwrap();
        std::fs::OpenOptions::new().write(true).open(&new_m4a).unwrap().set_modified(mid_time).unwrap();
        std::fs::OpenOptions::new().write(true).open(&stale_tmp).unwrap().set_modified(old_time).unwrap();

        prune_cache(dir.path(), 200, Some(&keep_m4a), Duration::from_secs(600));

        assert!(!old_m4a.exists());
        assert!(new_m4a.exists());
        assert!(keep_m4a.exists());
        assert!(!stale_tmp.exists());
        assert!(fresh_tmp.exists());
        assert!(other.exists());
    }
}
