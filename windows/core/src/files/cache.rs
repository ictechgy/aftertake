//! Copies of engine-owned audio, in the project's `.cache/` (the app's folder: DESIGN.md).
//!
//! The Mac app maps the engine's files in place: a codec preview's `.f32`, a fix's WAV decoded into the cache
//! once. On macOS a mapped file can still be replaced or removed by the engine. On Windows it cannot: a
//! mapping (or any open handle without delete sharing) makes the engine's rename fail with error 1224 or 32
//! until the app lets go, so a new master could not be published while the old one plays.
//!
//! The rule on Windows, then: **the app never maps or holds open a file the engine owns.** It copies (a raw
//! `.f32`) or decodes (a WAV; the decoder is Part 2's) into `.cache/` under a key made from the source's
//! name, size and time, and maps that. The engine's file is open only for the length of the copy; if the
//! engine replaces it meanwhile, the key no longer matches and the next load makes a new copy.
//!
//! The leading token identifies the relative source path, including folders and extension.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use super::atomic::{replace, token};
use crate::error::{CoreError, Result};

/// The folder in a project that is the app's to fill.
pub const CACHE_DIR: &str = ".cache";

pub fn cache_dir(project_root: &Path) -> PathBuf {
    project_root.join(CACHE_DIR)
}

/// Names a cached copy by what it was made from, so a changed source gets a new copy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CacheKey {
    /// the source's file name without its extension
    pub stem: String,
    source_hash: u64,
    pub size: u64,
    /// modification time, microseconds since 1970
    pub mtime_us: i64,
    pub channels: u32,
}

impl CacheKey {
    pub fn new(source: &str, size: u64, mtime: SystemTime, channels: u32) -> CacheKey {
        Self::from_path(Path::new(source), size, mtime, channels)
    }

    pub(crate) fn for_source(source: &Path, cache: &Path, size: u64, mtime: SystemTime, channels: u32) -> CacheKey {
        let relative = cache.parent().and_then(|root| source.strip_prefix(root).ok()).unwrap_or(source);
        Self::from_path(relative, size, mtime, channels)
    }

    fn from_path(source: &Path, size: u64, mtime: SystemTime, channels: u32) -> CacheKey {
        // Stable FNV-1a over native components. components() normalizes repeated separators
        // and embedded dots. Retain case for case-sensitive project directories.
        let mut source_hash = 0xcbf29ce484222325u64;
        for component in source.components().filter(|c| *c != std::path::Component::CurDir) {
            for &byte in component.as_os_str().as_encoded_bytes().iter().chain([0].iter()) {
                source_hash = (source_hash ^ u64::from(byte)).wrapping_mul(0x100000001b3);
            }
        }
        let stem = source.file_stem().unwrap_or_default().to_string_lossy().into_owned();
        let mtime_us = match mtime.duration_since(UNIX_EPOCH) {
            Ok(d) => d.as_micros() as i64,
            Err(e) => -(e.duration().as_micros() as i64),
        };
        CacheKey { stem, source_hash, size, mtime_us, channels }
    }

    /// The key for a file as it is on disk now.
    pub fn for_file(source: &Path, channels: u32) -> Result<CacheKey> {
        let meta = fs::metadata(source).map_err(|e| CoreError::io(source, e))?;
        let mtime = meta.modified().map_err(|e| CoreError::io(source, e))?;
        Ok(Self::from_path(source, meta.len(), mtime, channels))
    }

    /// `<source hash>-<name>-<size>-<mtime µs>-<channels>ch`
    pub fn name(&self) -> String {
        format!("{}{}-{}-{}ch", self.prefix(), self.size, self.mtime_us, self.channels)
    }

    /// The cached raw float32 file for this key.
    pub fn path_in(&self, cache_dir: &Path) -> PathBuf {
        cache_dir.join(format!("{}.f32", self.name()))
    }

    /// What every key of the same source starts with (older copies of it are found by this).
    fn prefix(&self) -> String {
        format!("{:016x}-{}-", self.source_hash, self.stem)
    }
}

/// A temp file of the caller's own to decode or copy into, beside the final cache file:
/// `.<key>.f32.<8 hex>.part`. Two loads of one file at once each get their own.
pub fn part_path(cache_file: &Path) -> PathBuf {
    let name = cache_file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    cache_file.with_file_name(format!(".{name}.{}.part", token()))
}

/// Puts a finished temp file in place. When another load got there first, its file stays and ours is
/// removed (both hold the same audio); either way the cache file exists afterwards.
pub fn publish_part(part: &Path, cache_file: &Path) -> Result<()> {
    if cache_file.exists() {
        let _ = fs::remove_file(part);
        return Ok(());
    }
    match replace(part, cache_file) {
        Ok(()) => Ok(()),
        // on Windows the first copy may already be mapped by the other load: it is there, which is all we need
        Err(_) if cache_file.exists() => {
            let _ = fs::remove_file(part);
            Ok(())
        }
        Err(e) => {
            let _ = fs::remove_file(part);
            Err(CoreError::io(cache_file, e))
        }
    }
}

/// Default total byte cap for a project's `.cache/` directory (2 GiB).
pub const DEFAULT_CACHE_BUDGET_BYTES: u64 = 2 * 1024 * 1024 * 1024;

/// Removes older copies of the same source, temp files a load left behind more than an hour ago (the
/// app quit mid-way), and oldest other cached copies when `.cache/` exceeds [`DEFAULT_CACHE_BUDGET_BYTES`].
/// A copy that is still mapped on Windows cannot be removed; it is tried again next time.
pub fn sweep(cache_dir: &Path, key: &CacheKey, now: SystemTime) {
    sweep_with_budget(cache_dir, key, now, DEFAULT_CACHE_BUDGET_BYTES);
}

pub fn sweep_with_budget(cache_dir: &Path, key: &CacheKey, now: SystemTime, max_bytes: u64) {
    let Ok(items) = fs::read_dir(cache_dir) else { return };
    let prefix = key.prefix();
    let keep = format!("{}.f32", key.name());
    let hour_ago = now.checked_sub(Duration::from_secs(3600));
    let mut infos: std::collections::HashMap<String, (PathBuf, u64)> = std::collections::HashMap::new();
    let mut evictable: Vec<(SystemTime, String, PathBuf, u64)> = Vec::new();
    let mut total_bytes: u64 = 0;

    for item in items.filter_map(|e| e.ok()) {
        let name = item.file_name().to_string_lossy().into_owned();
        // a decoded copy, and the note beside it that says what it holds (`<name>.f32.info`)
        let copy = name.strip_suffix(".info").unwrap_or(&name);
        let stale = name.starts_with(&prefix) && copy.ends_with(".f32") && copy != keep;
        let meta = item.metadata().ok();
        let leftover = (name.starts_with(&prefix) || name.starts_with(&format!(".{prefix}")))
            && name.ends_with(".part")
            && match (meta.as_ref().and_then(|m| m.modified().ok()), hour_ago) {
                (Some(modified), Some(limit)) => modified < limit,
                _ => false,
            };
        if stale || leftover {
            let _ = fs::remove_file(item.path());
            continue;
        }
        let Some(meta) = meta else { continue };
        if !meta.is_file() {
            continue;
        }
        let size = meta.len();
        if let Some(base) = name.strip_suffix(".info") {
            if base.ends_with(".f32") {
                total_bytes = total_bytes.saturating_add(size);
                infos.insert(base.to_string(), (item.path(), size));
            }
        } else if name.ends_with(".f32") {
            total_bytes = total_bytes.saturating_add(size);
            if name != keep {
                let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
                evictable.push((mtime, name, item.path(), size));
            }
        }
    }

    if total_bytes <= max_bytes {
        return;
    }
    evictable.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    for (_, name, path, size) in evictable {
        if total_bytes <= max_bytes {
            break;
        }
        if fs::remove_file(&path).is_ok() {
            total_bytes = total_bytes.saturating_sub(size);
            if let Some((info_path, info_size)) = infos.remove(&name) {
                if fs::remove_file(&info_path).is_ok() {
                    total_bytes = total_bytes.saturating_sub(info_size);
                }
            }
        }
    }
}

/// A copy of an engine-owned raw float32 file in `cache_dir`, made once per version of the source. Returns
/// the copy's path: map that, never `source`.
///
/// The length is checked against the channel count (whole frames only), as `PCM.map` does.
pub fn mirror_f32(source: &Path, cache_dir: &Path, channels: u32) -> Result<PathBuf> {
    if channels == 0 {
        return Err(CoreError::InvalidAudio { message: "0 channels".into() });
    }
    let meta = fs::metadata(source).map_err(|e| CoreError::io(source, e))?;
    let key = CacheKey::for_source(source, cache_dir, meta.len(), meta.modified().map_err(|e| CoreError::io(source, e))?, channels);
    let frame_bytes = 4 * u64::from(channels);
    if key.size == 0 || key.size % frame_bytes != 0 {
        return Err(CoreError::InvalidAudio { message: format!("{} bytes is not whole {channels}-channel float32 frames", key.size) });
    }
    fs::create_dir_all(cache_dir).map_err(|e| CoreError::io(cache_dir, e))?;
    let cached = key.path_in(cache_dir);
    if cached.exists() {
        return Ok(cached);
    }
    let part = part_path(&cached);
    let copied = fs::copy(source, &part).and_then(|n| {
        // the engine replaced the file under the copy: the bytes are not the ones the key names
        if n == key.size { Ok(()) } else { Err(io::Error::new(io::ErrorKind::Interrupted, "the source changed while it was copied")) }
    });
    if let Err(e) = copied {
        let _ = fs::remove_file(&part);
        return Err(CoreError::io(source, e));
    }
    publish_part(&part, &cached)?;
    sweep(cache_dir, &key, SystemTime::now());
    Ok(cached)
}

#[cfg(test)]
mod tests {
    use super::super::atomic::testdir::TestDir;
    use super::*;

    fn names(dir: &Path) -> Vec<String> {
        let mut v: Vec<String> = fs::read_dir(dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        v.sort();
        v
    }

    fn set_mtime(path: &Path, t: SystemTime) {
        fs::File::options().write(true).open(path).unwrap().set_modified(t).unwrap();
    }

    #[test]
    fn the_key_includes_the_source_and_version() {
        let t = UNIX_EPOCH + Duration::from_micros(1_796_088_674_765_432);
        let key = CacheKey::new("codec-aac-256", 1_536_000, t, 2);
        assert!(key.name().ends_with("-codec-aac-256-1536000-1796088674765432-2ch"));
        assert_eq!(key.path_in(Path::new("p/.cache")), Path::new("p/.cache").join(format!("{}.f32", key.name())));
        assert_eq!(cache_dir(Path::new("p")), Path::new("p/.cache"));
    }

    #[test]
    fn an_engine_file_is_copied_once_per_version() {
        let dir = TestDir::new("cache");
        let work = dir.path().join("work");
        let cache = cache_dir(dir.path());
        fs::create_dir_all(&work).unwrap();
        let source = work.join("codec-aac.f32");
        let audio: Vec<u8> = (0..64u8).collect();                         // 8 stereo frames
        fs::write(&source, &audio).unwrap();
        let t0 = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        set_mtime(&source, t0);

        let first = mirror_f32(&source, &cache, 2).unwrap();
        assert!(first.to_string_lossy().ends_with("-codec-aac-64-1700000000000000-2ch.f32"));
        assert_eq!(fs::read(&first).unwrap(), audio);
        assert_eq!(mirror_f32(&source, &cache, 2).unwrap(), first);       // the same version: the same copy
        assert_eq!(names(&cache).len(), 1);

        // the engine replaces its file: a new copy, and the old one is swept
        let newer: Vec<u8> = (100..132u8).collect();
        fs::write(&source, &newer).unwrap();
        set_mtime(&source, t0 + Duration::from_secs(5));
        let second = mirror_f32(&source, &cache, 2).unwrap();
        assert_ne!(second, first);
        assert_eq!(fs::read(&second).unwrap(), newer);
        assert_eq!(names(&cache), [second.file_name().unwrap().to_string_lossy()]);
        // and the engine's own file was never touched or held
        fs::rename(&source, work.join("moved.f32")).unwrap();
    }

    #[test]
    fn audio_that_is_not_whole_frames_is_refused() {
        let dir = TestDir::new("frames");
        let source = dir.path().join("a.f32");
        fs::write(&source, [0u8; 12]).unwrap();
        assert_eq!(mirror_f32(&source, &cache_dir(dir.path()), 2).unwrap_err().code(), "invalid_audio");
        assert_eq!(mirror_f32(&source, &cache_dir(dir.path()), 0).unwrap_err().code(), "invalid_audio");
        fs::write(&source, []).unwrap();
        assert_eq!(mirror_f32(&source, &cache_dir(dir.path()), 1).unwrap_err().code(), "invalid_audio");
        assert_eq!(mirror_f32(&dir.path().join("none.f32"), &cache_dir(dir.path()), 2).unwrap_err().code(), "io");
        assert!(!cache_dir(dir.path()).exists() || names(&cache_dir(dir.path())).is_empty());
    }

    #[test]
    fn the_sweep_takes_old_copies_and_old_leftovers_only() {
        let dir = TestDir::new("sweep");
        let cache = dir.path();
        let key = CacheKey::new("audio", 10, UNIX_EPOCH + Duration::from_secs(50), 2);
        let now = SystemTime::now();
        let old = now - Duration::from_secs(2 * 3600);
        let fresh_part = format!(".{}.f32.aaaaaaaa.part", key.name());
        for (name, mtime) in [
            ("audio-10-50000000-2ch.f32", now),              // the current copy: kept
            ("audio-9-40000000-2ch.f32", now),               // an older version: removed
            (".audio-9-40000000-2ch.f32.bbbbbbbb.part", old), // a decode that never finished: removed
            (fresh_part.as_str(), now),                      // a decode running now: kept
            ("audio-old.part", old),                         // removed
            ("audiobook-1-1-2ch.f32", now),                  // another source: kept
            ("vocals-1-1-2ch.f32", old),                     // kept
            (".vocals-1-1-2ch.f32.cccccccc.part", old),      // another source's leftover: kept (its own sweep takes it)
        ] {
            let name = if name == fresh_part { name.to_string() } else { name.replace("audio-", &key.prefix()) };
            fs::write(cache.join(&name), b"x").unwrap();
            set_mtime(&cache.join(name), mtime);
        }
        sweep(cache, &key, now);
        let mut want = vec![".vocals-1-1-2ch.f32.cccccccc.part".to_string(), fresh_part, format!("{}.f32", key.name()),
                            "audiobook-1-1-2ch.f32".into(), "vocals-1-1-2ch.f32".into()];
        want.sort();
        assert_eq!(names(cache), want);
    }

    #[test]
    fn sweep_isolates_shared_stems_prefixes_and_relative_paths() {
        let dir = TestDir::new("isolation");
        let cache = cache_dir(dir.path());
        let mut copies = Vec::new();
        for (i, path) in ["vocals.f32", "vocals-dry.f32", "one/vocals.f32", "two/vocals.f32"].iter().enumerate() {
            let source = dir.path().join(path);
            fs::create_dir_all(source.parent().unwrap()).unwrap();
            fs::write(&source, [i as u8; 16]).unwrap();
            set_mtime(&source, UNIX_EPOCH + Duration::from_secs(500));
            copies.push(mirror_f32(&source, &cache, 2).unwrap());
        }
        let source = dir.path().join("vocals.f32");
        fs::write(&source, [5; 32]).unwrap();
        mirror_f32(&source, &cache, 2).unwrap();
        assert!(!copies[0].exists());
        for (i, copy) in copies.iter().enumerate().skip(1) {
            assert_eq!(fs::read(copy).unwrap(), [i as u8; 16]);
        }
        let key = |name| CacheKey::new(name, 1, UNIX_EPOCH, 2).name();
        assert_eq!(key("one/vocals.wav"), key("./one//./vocals.wav"));
        assert_ne!(key("one/vocals.wav"), key("one/vocals.f32"));
        assert_ne!(key("one/vocals.wav"), key("two/vocals.wav"));
    }

    #[test]
    fn the_first_finished_load_wins() {
        let dir = TestDir::new("publish");
        let cached = dir.path().join("a-1-1-2ch.f32");
        let (one, two) = (part_path(&cached), part_path(&cached));
        assert_ne!(one, two);
        fs::write(&one, b"same audio").unwrap();
        fs::write(&two, b"same audio").unwrap();
        publish_part(&one, &cached).unwrap();
        publish_part(&two, &cached).unwrap();
        assert_eq!(names(dir.path()), ["a-1-1-2ch.f32"]);
        assert_eq!(publish_part(&dir.path().join("missing.part"), &dir.path().join("b.f32")).unwrap_err().code(), "io");
    }

    #[test]
    fn sweep_with_budget_evicts_oldest_other_sources_and_keeps_current() {
        let dir = TestDir::new("budget");
        let cache = dir.path();
        let now = UNIX_EPOCH + Duration::from_secs(10_000);
        let current = CacheKey::new("current", 60, now, 2);
        let current_name = format!("{}.f32", current.name());
        fs::write(cache.join(&current_name), vec![1u8; 60]).unwrap();
        set_mtime(&cache.join(&current_name), now);

        let old = CacheKey::new("old-fix", 50, now - Duration::from_secs(300), 2);
        let old_name = format!("{}.f32", old.name());
        fs::write(cache.join(&old_name), vec![2u8; 50]).unwrap();
        fs::write(cache.join(format!("{old_name}.info")), vec![2u8; 10]).unwrap();
        set_mtime(&cache.join(&old_name), now - Duration::from_secs(300));

        let mid = CacheKey::new("mid-fix", 50, now - Duration::from_secs(200), 2);
        let mid_name = format!("{}.f32", mid.name());
        fs::write(cache.join(&mid_name), vec![3u8; 50]).unwrap();
        set_mtime(&cache.join(&mid_name), now - Duration::from_secs(200));

        let recent = CacheKey::new("recent-fix", 40, now - Duration::from_secs(60), 2);
        let recent_name = format!("{}.f32", recent.name());
        fs::write(cache.join(&recent_name), vec![4u8; 40]).unwrap();
        set_mtime(&cache.join(&recent_name), now - Duration::from_secs(60));

        // Total is 210 bytes; with budget 110, old (50+10) and mid (50) must be evicted, leaving current (60) + recent (40) = 100
        sweep_with_budget(cache, &current, now, 110);
        let mut expected = vec![current_name.clone(), recent_name];
        expected.sort();
        assert_eq!(names(cache), expected);

        // Even if the current file alone exceeds max_bytes, it is never evicted by its own sweep
        sweep_with_budget(cache, &current, now, 10);
        assert_eq!(names(cache), vec![current_name]);
    }
}
