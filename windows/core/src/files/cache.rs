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

use super::atomic::{replace, token, write_atomic};
use crate::error::{CoreError, Result};

/// The folder in a project that is the app's to fill.
pub const CACHE_DIR: &str = ".cache";
/// Marker file written atomically inside an AfterTake-owned `.cache` folder before eviction can delete entries.
pub const OWNER_MARKER: &str = ".aftertake-cache-owner";
const OWNER_MARKER_BYTES: &[u8] = b"aftertake-pcm-cache-v1\n";

pub fn cache_dir(project_root: &Path) -> PathBuf {
    project_root.join(CACHE_DIR)
}

fn is_link_meta(meta: &fs::Metadata) -> bool {
    meta.file_type().is_symlink() || is_reparse_point(meta)
}

/// A junction or other reparse point (FILE_ATTRIBUTE_REPARSE_POINT), which `is_symlink` does not report.
#[cfg(windows)]
fn is_reparse_point(meta: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
    meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
}

/// No reparse points outside Windows: a link there is a symlink, which `is_symlink` already reports.
#[cfg(not(windows))]
fn is_reparse_point(_meta: &fs::Metadata) -> bool {
    false
}

pub(crate) fn is_link_or_reparse(path: &Path) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(meta) => Ok(is_link_meta(&meta)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

pub(crate) fn ensure_not_link(path: &Path) -> Result<()> {
    if is_link_or_reparse(path).map_err(|e| CoreError::io(path, e))? {
        return Err(CoreError::io(
            path,
            io::Error::new(io::ErrorKind::InvalidInput, "symlinks and junctions are not allowed in cache"),
        ));
    }
    Ok(())
}

fn is_lower_hex16(s: &str) -> bool {
    s.len() == 16 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn is_aftertake_cache_stem(base: &str) -> bool {
    if base.len() < 24 || base.as_bytes().get(16) != Some(&b'-') || !is_lower_hex16(&base[..16]) {
        return false;
    }
    let Some(no_ch) = base[17..].strip_suffix("ch") else { return false };
    let Some((before_ch, ch)) = no_ch.rsplit_once('-') else { return false };
    if ch.len() != 1 || !matches!(ch.as_bytes()[0], b'1'..=b'8') {
        return false;
    }
    let trimmed_mtime = before_ch.trim_end_matches(|c: char| c.is_ascii_digit());
    if trimmed_mtime.len() == before_ch.len() {
        return false;
    }
    let before_mtime = if let Some(neg) = trimmed_mtime.strip_suffix("--") {
        neg
    } else if let Some(pos) = trimmed_mtime.strip_suffix('-') {
        pos
    } else {
        return false;
    };
    let Some((stem, size)) = before_mtime.rsplit_once('-') else { return false };
    !stem.is_empty() && !size.is_empty() && size.bytes().all(|b| b.is_ascii_digit())
}

fn is_aftertake_cache_f32(name: &str) -> bool {
    name.strip_suffix(".f32").is_some_and(is_aftertake_cache_stem)
}

fn is_aftertake_cache_info(name: &str) -> bool {
    name.strip_suffix(".f32.info").is_some_and(is_aftertake_cache_stem)
}

fn is_aftertake_part(name: &str) -> bool {
    let Some(stem) = name.strip_suffix(".part") else { return false };
    let body = stem.strip_prefix('.').unwrap_or(stem);
    body.len() > 17 && body.as_bytes().get(16) == Some(&b'-') && is_lower_hex16(&body[..16])
}

fn is_marker_temp(name: &str) -> bool {
    name.starts_with(&format!(".{OWNER_MARKER}.")) && name.ends_with(".tmp")
}

/// Ensures `cache_dir` is a real directory (never a symlink/junction) and stamps [`OWNER_MARKER`]
/// when empty or containing only AfterTake cache entries. Foreign files prevent adopting ownership.
pub fn ensure_safe_cache_dir(cache_dir: &Path) -> Result<()> {
    ensure_not_link(cache_dir)?;
    let meta = match fs::symlink_metadata(cache_dir) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(cache_dir).map_err(|e| CoreError::io(cache_dir, e))?;
            let created = fs::symlink_metadata(cache_dir).map_err(|e| CoreError::io(cache_dir, e))?;
            if is_link_meta(&created) || !created.is_dir() {
                return Err(CoreError::io(
                    cache_dir,
                    io::Error::new(io::ErrorKind::InvalidInput, "cache dir must be a real directory"),
                ));
            }
            let marker = cache_dir.join(OWNER_MARKER);
            ensure_not_link(&marker)?;
            return match fs::read(&marker) {
                Ok(_) => Ok(()),
                Err(e) if e.kind() == io::ErrorKind::NotFound => write_atomic(&marker, OWNER_MARKER_BYTES),
                Err(e) => Err(CoreError::io(&marker, e)),
            };
        }
        Err(e) => return Err(CoreError::io(cache_dir, e)),
    };
    if is_link_meta(&meta) || !meta.is_dir() {
        return Err(CoreError::io(
            cache_dir,
            io::Error::new(io::ErrorKind::InvalidInput, "cache dir must be a real directory"),
        ));
    }
    let marker = cache_dir.join(OWNER_MARKER);
    ensure_not_link(&marker)?;
    match fs::read(&marker) {
        Ok(_) => return Ok(()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(CoreError::io(&marker, e)),
    }
    let Ok(items) = fs::read_dir(cache_dir) else { return Ok(()) };
    for entry in items {
        let Ok(entry) = entry else { return Ok(()) };
        let path = entry.path();
        let Ok(emeta) = fs::symlink_metadata(&path) else { return Ok(()) };
        let name = entry.file_name().to_string_lossy().into_owned();
        if name == OWNER_MARKER || is_marker_temp(&name) {
            if is_link_meta(&emeta) {
                return Ok(());
            }
            continue;
        }
        if is_link_meta(&emeta) || !emeta.is_file() {
            return Ok(());
        }
        if !(is_aftertake_cache_f32(&name)
            || is_aftertake_cache_info(&name)
            || is_aftertake_part(&name)
            || name == ".DS_Store")
        {
            return Ok(());
        }
    }
    write_atomic(&marker, OWNER_MARKER_BYTES)
}

fn is_verified_owned_cache_dir(cache_dir: &Path) -> bool {
    let Ok(meta) = fs::symlink_metadata(cache_dir) else { return false };
    if is_link_meta(&meta) || !meta.is_dir() {
        return false;
    }
    let marker = cache_dir.join(OWNER_MARKER);
    let Ok(mmeta) = fs::symlink_metadata(&marker) else { return false };
    if is_link_meta(&mmeta) || !mmeta.is_file() {
        return false;
    }
    fs::read(&marker).is_ok_and(|bytes| bytes == OWNER_MARKER_BYTES)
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
    ensure_not_link(part)?;
    ensure_not_link(cache_file)?;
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
    if !is_verified_owned_cache_dir(cache_dir) {
        return;
    }
    let Ok(items) = fs::read_dir(cache_dir) else { return };
    let prefix = key.prefix();
    let keep = format!("{}.f32", key.name());
    let hour_ago = now.checked_sub(Duration::from_secs(3600));
    let mut infos: std::collections::HashMap<String, (PathBuf, u64)> = std::collections::HashMap::new();
    let mut evictable: Vec<(SystemTime, String, PathBuf, u64)> = Vec::new();
    let mut total_bytes: u64 = 0;

    for item in items.filter_map(|e| e.ok()) {
        let path = item.path();
        let Ok(meta) = fs::symlink_metadata(&path) else { continue };
        if is_link_meta(&meta) || !meta.is_file() {
            continue;
        }
        let name = item.file_name().to_string_lossy().into_owned();
        if name == OWNER_MARKER {
            continue;
        }
        let is_own_f32 = is_aftertake_cache_f32(&name);
        let is_own_info = is_aftertake_cache_info(&name);
        let is_own_part = is_aftertake_part(&name);
        // a decoded copy, and the note beside it that says what it holds (`<name>.f32.info`)
        let copy = name.strip_suffix(".info").unwrap_or(&name);
        let stale = (is_own_f32 || is_own_info) && name.starts_with(&prefix) && copy != keep;
        let leftover = is_own_part
            && (name.starts_with(&prefix) || name.starts_with(&format!(".{prefix}")))
            && match (meta.modified().ok(), hour_ago) {
                (Some(modified), Some(limit)) => modified < limit,
                _ => false,
            };
        if stale || leftover {
            let _ = fs::remove_file(&path);
            continue;
        }
        let size = meta.len();
        if is_own_info {
            let base = name.strip_suffix(".info").unwrap_or(&name);
            total_bytes = total_bytes.saturating_add(size);
            infos.insert(base.to_string(), (path, size));
        } else if is_own_f32 {
            total_bytes = total_bytes.saturating_add(size);
            if name != keep {
                let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
                evictable.push((mtime, name, path, size));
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
    ensure_safe_cache_dir(cache_dir)?;
    let cached = key.path_in(cache_dir);
    ensure_not_link(&cached)?;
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
        let mut v: Vec<String> = fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .filter(|n| n != OWNER_MARKER)
            .collect();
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
        ensure_safe_cache_dir(cache).unwrap();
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
        // Wait: ensure_safe_cache_dir marks this directory as AfterTake-owned before sweeping.
        let _ = cache;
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
        ensure_safe_cache_dir(cache).unwrap();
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

    #[test]
    fn sweep_refuses_unowned_directory_and_foreign_f32_files() {
        let dir = TestDir::new("unowned-sweep");
        let cache = dir.path();
        let now = UNIX_EPOCH + Duration::from_secs(20_000);
        let current = CacheKey::new("current", 60, now, 2);
        let current_name = format!("{}.f32", current.name());
        let old = CacheKey::new("old-fix", 50, now - Duration::from_secs(300), 2);
        let old_name = format!("{}.f32", old.name());

        fs::write(cache.join(&current_name), vec![1u8; 60]).unwrap();
        fs::write(cache.join(&old_name), vec![2u8; 50]).unwrap();
        fs::write(cache.join("unrelated.f32"), vec![9u8; 80]).unwrap();
        fs::write(cache.join("unrelated.f32.info"), b"foreign").unwrap();

        // Without OWNER_MARKER, sweep_with_budget must not delete anything even when budget is 0
        sweep_with_budget(cache, &current, now, 0);
        assert!(cache.join(&old_name).exists());
        assert!(cache.join("unrelated.f32").exists());
        assert!(cache.join("unrelated.f32.info").exists());

        // With foreign files present, ensure_safe_cache_dir refuses to stamp OWNER_MARKER onto the folder
        ensure_safe_cache_dir(cache).unwrap();
        assert!(!cache.join(OWNER_MARKER).exists());
        sweep_with_budget(cache, &current, now, 0);
        assert!(cache.join("unrelated.f32").exists());
        assert!(cache.join("unrelated.f32.info").exists());

        // In an explicitly AfterTake-owned cache dir over budget, owned old entries are evicted
        // while foreign .f32/.info files and symlinks remain untouched.
        let owned = TestDir::new("owned-foreign");
        let owned_cache = owned.path();
        ensure_safe_cache_dir(owned_cache).unwrap();
        assert!(owned_cache.join(OWNER_MARKER).is_file());
        fs::write(owned_cache.join(&current_name), vec![1u8; 60]).unwrap();
        fs::write(owned_cache.join(&old_name), vec![2u8; 50]).unwrap();
        fs::write(owned_cache.join("unrelated.f32"), vec![9u8; 80]).unwrap();
        fs::write(owned_cache.join("unrelated.f32.info"), b"foreign").unwrap();
        set_mtime(&owned_cache.join(&old_name), now - Duration::from_secs(300));
        set_mtime(&owned_cache.join("unrelated.f32"), now - Duration::from_secs(600));

        sweep_with_budget(owned_cache, &current, now, 60);
        assert!(!owned_cache.join(&old_name).exists());
        assert!(owned_cache.join(&current_name).exists());
        assert!(owned_cache.join("unrelated.f32").exists());
        assert!(owned_cache.join("unrelated.f32.info").exists());
    }

    #[cfg(unix)]
    #[test]
    fn cache_dir_symlink_is_refused_without_touching_target() {
        use std::os::unix::fs::symlink;

        let dir = TestDir::new("symlink-cache");
        let external = dir.path().join("external");
        fs::create_dir_all(&external).unwrap();
        let victim = external.join("victim.f32");
        let victim_owned_name = format!("{}.f32", CacheKey::new("old-fix", 50, UNIX_EPOCH + Duration::from_secs(100), 2).name());
        fs::write(&victim, vec![7u8; 100]).unwrap();
        fs::write(external.join(&victim_owned_name), vec![8u8; 100]).unwrap();

        let project_root = dir.path().join("proj");
        fs::create_dir_all(&project_root).unwrap();
        let link_cache = cache_dir(&project_root);
        symlink(&external, &link_cache).unwrap();

        let src = project_root.join("src.f32");
        fs::write(&src, [0u8; 16]).unwrap();
        assert!(ensure_safe_cache_dir(&link_cache).is_err());
        assert!(mirror_f32(&src, &link_cache, 2).is_err());
        let current = CacheKey::new("src", 16, UNIX_EPOCH + Duration::from_secs(500), 2);
        sweep_with_budget(&link_cache, &current, UNIX_EPOCH + Duration::from_secs(500), 0);

        assert!(victim.exists());
        assert!(external.join(&victim_owned_name).exists());
    }
}
