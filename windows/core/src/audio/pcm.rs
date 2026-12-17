//! Interleaved float32 PCM, memory-mapped from a raw cache file so many full-length sources cost little RAM
//! (`PCM.swift`).
//!
//! A [`Pcm`] is shared (it is an `Arc`): the player's slots, a tail still fading out and the level meter can
//! all hold the same mapping, and the file is unmapped when the last of them lets go. The render thread
//! never is that last holder (`render.rs` keeps finished tails until a control thread takes them).
//!
//! **Windows and open files.** A mapped file cannot be replaced or removed on Windows, so nothing here maps
//! a file the engine owns: [`Pcm::load`] decodes a WAV (or anything ffmpeg reads) into the project's
//! `.cache/` and maps that, and [`Pcm::map_engine_file`] copies an engine-written `.f32` there first
//! (`files::cache::mirror_f32`). [`Pcm::map`] maps a file where it lies: for the cache's own files, and for
//! tests.

use std::fs::{self, File};
use std::io::{self, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::SystemTime;

use crate::error::{CoreError, Result};
use crate::files::cache::{self, CacheKey};

#[cfg(target_endian = "big")]
compile_error!("the PCM cache is little-endian float32, read in place: a big-endian build needs a byte swap here");

enum Backing {
    Owned(#[allow(dead_code)] Vec<f32>),
    Mapped(#[allow(dead_code)] memmap2::Mmap),
}

struct Inner {
    frames: usize,
    channels: usize,
    sample_rate: f64,
    /// The first sample. Holds as long as `backing` does: a `Vec` never moved or grown, or a mapping.
    base: *const f32,
    _backing: Backing,
}

// The samples are never written after construction, and the pointer lives exactly as long as the backing.
unsafe impl Send for Inner {}
unsafe impl Sync for Inner {}

/// A sound in memory: `frames` frames of `channels` interleaved float32 samples.
#[derive(Clone)]
pub struct Pcm(Arc<Inner>);

impl std::fmt::Debug for Pcm {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Pcm({} frames, {} ch, {} Hz)", self.frames(), self.channels(), self.sample_rate())
    }
}

fn unreadable(path: &Path, why: impl std::fmt::Display) -> CoreError {
    CoreError::InvalidAudio { message: format!("{}: {why}", path.display()) }
}

impl Pcm {
    /// Samples held in memory (a preview, a test). `samples` holds `frames * channels` values; more are
    /// ignored and fewer are an error.
    pub fn from_samples(channels: usize, sample_rate: f64, samples: Vec<f32>) -> Result<Pcm> {
        if channels == 0 || !(sample_rate > 0.0) {
            return Err(CoreError::InvalidAudio { message: format!("{channels} channels at {sample_rate} Hz") });
        }
        if samples.len() % channels != 0 {
            return Err(CoreError::InvalidAudio { message: format!("{} samples is not whole {channels}-channel frames", samples.len()) });
        }
        let frames = samples.len() / channels;
        let base = samples.as_ptr();
        Ok(Pcm(Arc::new(Inner { frames, channels, sample_rate, base, _backing: Backing::Owned(samples) })))
    }

    pub fn frames(&self) -> usize {
        self.0.frames
    }

    pub fn channels(&self) -> usize {
        self.0.channels
    }

    pub fn sample_rate(&self) -> f64 {
        self.0.sample_rate
    }

    pub fn duration(&self) -> f64 {
        self.0.frames as f64 / self.0.sample_rate
    }

    /// Every sample, interleaved (what the analysis takes).
    pub fn samples(&self) -> &[f32] {
        // SAFETY: `base` points at `frames * channels` samples that live as long as `self`
        unsafe { std::slice::from_raw_parts(self.0.base, self.0.frames * self.0.channels) }
    }

    pub(crate) fn base(&self) -> *const f32 {
        self.0.base
    }

    /// One sample; a channel the sound does not have reads its last one (mono heard on both sides).
    /// Panics on a frame outside the sound.
    #[inline]
    pub fn sample(&self, frame: usize, ch: usize) -> f32 {
        self.samples()[frame * self.0.channels + ch.min(self.0.channels - 1)]
    }

    /// Whether two handles are the same sound in memory.
    pub fn same(&self, other: &Pcm) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }

    /// Mono RMS over the frames [a, b).
    pub fn rms(&self, a: i64, b: i64) -> f64 {
        let lo = a.max(0) as usize;
        let hi = (b.max(0) as usize).min(self.0.frames);
        if hi <= lo {
            return 0.0;
        }
        let ch = self.0.channels;
        let s = self.samples();
        let mut acc = 0.0f64;
        for f in lo..hi {
            let mut m = 0.0f32;
            for c in 0..ch {
                m += s[f * ch + c];
            }
            let v = f64::from(m) / ch as f64;
            acc += v * v;
        }
        (acc / (hi - lo) as f64).sqrt()
    }

    /// Maps a raw interleaved float32 file as it lies. The length must be whole frames, and not empty.
    ///
    /// Not for a file the engine owns (see the module's note): use [`Pcm::map_engine_file`] for those.
    pub fn map(path: &Path, channels: usize, sample_rate: f64) -> Result<Pcm> {
        if channels == 0 || !(sample_rate > 0.0) {
            return Err(unreadable(path, format!("{channels} channels at {sample_rate} Hz")));
        }
        let file = File::open(path).map_err(|e| CoreError::io(path, e))?;
        let len = file.metadata().map_err(|e| CoreError::io(path, e))?.len() as usize;
        let frames = len / (4 * channels);
        if frames == 0 || len % (4 * channels) != 0 {
            return Err(unreadable(path, format!("{len} bytes is not whole {channels}-channel float32 frames")));
        }
        Pcm::map_frames(&file, path, frames, channels, sample_rate)
    }

    fn map_frames(file: &File, path: &Path, frames: usize, channels: usize, sample_rate: f64) -> Result<Pcm> {
        // SAFETY: the file is the cache's own (or a test's): written once under a temp name and moved into
        // place, never written again. Nothing else in this process maps it writable.
        let map = unsafe { memmap2::Mmap::map(file) }.map_err(|e| CoreError::io(path, e))?;
        if map.len() < frames * channels * 4 || (map.as_ptr() as usize) % std::mem::align_of::<f32>() != 0 {
            return Err(unreadable(path, "the mapping is short or misaligned"));
        }
        let base = map.as_ptr().cast::<f32>();
        Ok(Pcm(Arc::new(Inner { frames, channels, sample_rate, base, _backing: Backing::Mapped(map) })))
    }

    /// A raw float32 file the engine wrote to be played as it is (코덱 미리듣기): copied into `cache_dir`
    /// once per version of the file, and the copy mapped. The engine's own file is open only while it is copied.
    pub fn map_engine_file(source: &Path, cache_dir: &Path, channels: usize, sample_rate: f64) -> Result<Pcm> {
        if channels == 0 || !(sample_rate > 0.0) {
            return Err(unreadable(source, format!("{channels} channels at {sample_rate} Hz")));
        }
        let copy = cache::mirror_f32(source, cache_dir, channels as u32)?;
        Pcm::map(&copy, channels, sample_rate)
    }

    /// Decodes `audio` into `<cache_dir>/<key>.f32` once, then maps that. A WAV with plain PCM or float
    /// samples is read here; anything else (MP3, M4A, FLAC, an unusual WAV) goes through ffmpeg.
    ///
    /// Loads of one file at once each decode into a temp file of their own; the first to finish puts its
    /// file in place and the others map that one.
    pub fn load(audio: &Path, cache_dir: &Path) -> Result<Pcm> {
        Pcm::load_with(audio, cache_dir, None)
    }

    /// [`Pcm::load`] with the ffmpeg to use for what is not a plain WAV (`None`: found by [`find_ffmpeg`]).
    pub fn load_with(audio: &Path, cache_dir: &Path, ffmpeg: Option<&Path>) -> Result<Pcm> {
        let meta = fs::metadata(audio).map_err(|e| CoreError::io(audio, e))?;
        let mtime = meta.modified().map_err(|e| CoreError::io(audio, e))?;
        cache::ensure_safe_cache_dir(cache_dir)?;

        match wav::probe(audio) {
            Ok(Some(fmt)) => {
                let key = CacheKey::for_source(audio, cache_dir, meta.len(), mtime, fmt.channels as u32);
                let cached = key.path_in(cache_dir);
                cache::ensure_not_link(&cached)?;
                let created = !cached.exists();
                if created {
                    let part = cache::part_path(&cached);
                    if let Err(e) = wav::decode(audio, &fmt, &part) {
                        let _ = fs::remove_file(&part);
                        return Err(e);
                    }
                    cache::publish_part(&part, &cached)?;
                }
                // mapped before anything is cleaned up: a mapping holds its file even if another load removes it later
                let pcm = Pcm::map_cache(&cached, fmt.channels, f64::from(fmt.sample_rate), audio)?;
                if created {
                    cache::sweep(cache_dir, &key, SystemTime::now());
                }
                Ok(pcm)
            }
            // not a WAV, or one this reader does not take: ffmpeg
            Ok(None) => Pcm::load_through_ffmpeg(audio, cache_dir, meta.len(), mtime, ffmpeg),
            Err(e) => Err(e),
        }
    }

    /// The compressed formats: ffmpeg writes a float32 WAV beside the cache file, whose header says the
    /// channel count and the rate (the key needs the first, the player the second), and its samples are
    /// moved into the cache. The rate is kept in `<key>.f32.info`, since a raw file cannot say it.
    fn load_through_ffmpeg(audio: &Path, cache_dir: &Path, size: u64, mtime: SystemTime, ffmpeg: Option<&Path>) -> Result<Pcm> {
        // a copy decoded before: any channel count, with its rate beside it
        for channels in 1..=8u32 {
            let key = CacheKey::for_source(audio, cache_dir, size, mtime, channels);
            let cached = key.path_in(cache_dir);
            cache::ensure_not_link(&cached)?;
            if let (true, Some(rate)) = (cached.exists(), read_info(&cached)) {
                return Pcm::map_cache(&cached, channels as usize, rate, audio);
            }
        }
        let exe = match ffmpeg {
            Some(p) => p.to_path_buf(),
            None => find_ffmpeg().ok_or_else(|| unreadable(audio, "not a plain WAV, and no ffmpeg was found to decode it"))?,
        };
        let probe = CacheKey::for_source(audio, cache_dir, size, mtime, 0).path_in(cache_dir);
        let wav_tmp = cache::part_path(&probe).with_extension("wav.part");
        let result = (|| {
            run_ffmpeg(&exe, audio, &wav_tmp)?;
            let fmt = wav::probe(&wav_tmp)?.ok_or_else(|| unreadable(audio, "ffmpeg did not write a WAV this reader takes"))?;
            let key = CacheKey::for_source(audio, cache_dir, size, mtime, fmt.channels as u32);
            let cached = key.path_in(cache_dir);
            cache::ensure_not_link(&cached)?;
            let info = info_path(&cached);
            cache::ensure_not_link(&info)?;
            let created = !cached.exists() || read_info(&cached).is_none();
            if created {
                let part = cache::part_path(&cached);
                if let Err(e) = wav::decode(&wav_tmp, &fmt, &part) {
                    let _ = fs::remove_file(&part);
                    return Err(e);
                }
                // the rate first: a cache file without it is decoded again, one with it is whole
                crate::files::write_atomic(&info, format!("{}\n", fmt.sample_rate).as_bytes())?;
                cache::publish_part(&part, &cached)?;
            }
            let pcm = Pcm::map_cache(&cached, fmt.channels, f64::from(fmt.sample_rate), audio)?;
            if created {
                cache::sweep(cache_dir, &key, SystemTime::now());
            }
            Ok(pcm)
        })();
        let _ = fs::remove_file(&wav_tmp);
        result
    }

    /// Maps a cache file: whole frames as far as it goes (the Mac app's `mapCache` drops a cut-off last frame).
    fn map_cache(cache_file: &Path, channels: usize, sample_rate: f64, source: &Path) -> Result<Pcm> {
        cache::ensure_not_link(cache_file)?;
        if channels == 0 || !(sample_rate > 0.0) {
            return Err(unreadable(source, format!("{channels} channels at {sample_rate} Hz")));
        }
        let file = File::open(cache_file).map_err(|e| CoreError::io(cache_file, e))?;
        let len = file.metadata().map_err(|e| CoreError::io(cache_file, e))?.len() as usize;
        let frames = len / (4 * channels);
        if frames == 0 {
            return Err(unreadable(source, "no audio in it"));
        }
        Pcm::map_frames(&file, cache_file, frames, channels, sample_rate)
    }
}

fn info_path(cache_file: &Path) -> PathBuf {
    let mut name = cache_file.file_name().map(|n| n.to_os_string()).unwrap_or_default();
    name.push(".info");
    cache_file.with_file_name(name)
}

fn read_info(cache_file: &Path) -> Option<f64> {
    let text = fs::read_to_string(info_path(cache_file)).ok()?;
    text.trim().parse::<f64>().ok().filter(|r| *r > 0.0)
}

/// The level of what is heard at a time, per channel (left, right), as 0…1 over −48…0 dBFS: the peak of the
/// next 40 ms of `sounds` added up (one sound, or the instruments heard), or of `minus − sounds` while a
/// difference is heard. `gain` is the level the slot plays at. It reads the sounds themselves, not what the
/// player put out (`AppModel.levels(at:)`).
pub fn levels_at(sounds: &[Pcm], minus: Option<&Pcm>, gain: f64, time: f64) -> [f64; 2] {
    let Some(first) = sounds.first() else { return [0.0, 0.0] };
    let f0 = ((time * first.sample_rate()) as i64).max(0) as usize;
    let n = (first.sample_rate() * 0.04) as usize;
    let mut out = [0.0f64; 2];
    for (c, level) in out.iter_mut().enumerate() {
        let mut top = 0.0f32;
        for k in 0..n {
            let f = f0 + k;
            let mut v = 0.0f32;
            for pcm in sounds {
                if f < pcm.frames() {
                    v += pcm.sample(f, c);
                }
            }
            if let Some(o) = minus {
                if f < o.frames() {
                    v = o.sample(f, c) - v;
                }
            }
            top = top.max(v.abs());
        }
        let db = 20.0 * (f64::from(top) * gain).max(1e-6).log10();
        *level = ((db + 48.0) / 48.0).clamp(0.0, 1.0);
    }
    out
}

// MARK: ffmpeg

/// Where to look for ffmpeg, in order: `AFTERTAKE_FFMPEG`; beside the app (`ffmpeg`, `engine/ffmpeg`); the
/// one the engine's `imageio-ffmpeg` package carries, under the engine's environment (`AFTERTAKE_ENGINE_DIR`,
/// or an `engine/` folder above the app); then `PATH`.
pub fn find_ffmpeg() -> Option<PathBuf> {
    let exe_dir = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf));
    find_ffmpeg_from(exe_dir.as_deref(), &|k| std::env::var_os(k).map(PathBuf::from))
}

fn is_packaged_bundle(dir: &Path) -> bool {
    dir.join("bundle-manifest.json").is_file()
        || dir.join("engine").join("python.exe").is_file()
        || dir.join("engine").join("python3").is_file()
        || dir.join("engine").join("python").join("python.exe").is_file()
        || dir.join("engine").join("python").join("python3").is_file()
}

pub fn find_ffmpeg_from(exe_dir: Option<&Path>, env: &dyn Fn(&str) -> Option<PathBuf>) -> Option<PathBuf> {
    let name = if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" };
    if let Some(p) = env("AFTERTAKE_FFMPEG").filter(|p| p.is_file()) {
        return Some(p);
    }
    let packaged = exe_dir.is_some_and(is_packaged_bundle);
    let mut engine_dirs: Vec<PathBuf> = if packaged { Vec::new() } else { env("AFTERTAKE_ENGINE_DIR").into_iter().collect() };
    if let Some(dir) = exe_dir {
        for p in [dir.join(name), dir.join("engine").join(name)] {
            if p.is_file() {
                return Some(p);
            }
        }
        if packaged {
            if let Some(p) = imageio_ffmpeg_in(&dir.join("engine")) {
                return Some(p);
            }
            engine_dirs.push(dir.join("engine"));
        } else {
            engine_dirs.extend(dir.ancestors().map(|a| a.join("engine")).filter(|e| e.join("pyproject.toml").is_file()));
        }
    }
    for engine in engine_dirs {
        if let Some(p) = imageio_ffmpeg_in(&engine.join(".venv")) {
            return Some(p);
        }
    }
    if packaged {
        return None;
    }
    let path = env("PATH")?;
    std::env::split_paths(&path).map(|d| d.join(name)).find(|p| p.is_file())
}

/// `site-packages/imageio_ffmpeg/binaries/ffmpeg-*` in a Python environment (`lib/python3.x/` on a Mac,
/// `Lib/` on Windows).
fn imageio_ffmpeg_in(venv: &Path) -> Option<PathBuf> {
    let mut site: Vec<PathBuf> = vec![venv.join("Lib").join("site-packages")];
    if let Ok(items) = fs::read_dir(venv.join("lib")) {
        site.extend(items.filter_map(|e| e.ok()).map(|e| e.path().join("site-packages")));
    }
    for s in site {
        let Ok(items) = fs::read_dir(s.join("imageio_ffmpeg").join("binaries")) else { continue };
        let mut found: Vec<PathBuf> = items
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .filter(|p| p.is_file() && p.file_name().is_some_and(|n| n.to_string_lossy().starts_with("ffmpeg")))
            .collect();
        found.sort();
        if let Some(p) = found.pop() {
            return Some(p);
        }
    }
    None
}

fn run_ffmpeg(exe: &Path, audio: &Path, wav_out: &Path) -> Result<()> {
    let mut cmd = Command::new(exe);
    cmd.args(["-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-i"])
        .arg(audio)
        .args(["-map", "0:a:0", "-vn", "-c:a", "pcm_f32le", "-f", "wav"])
        .arg(wav_out)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(crate::engine::CREATE_NO_WINDOW);
    }
    let out = cmd.output().map_err(|e| CoreError::EngineSpawn { program: exe.to_path_buf(), source: e })?;
    if !out.status.success() {
        let said = String::from_utf8_lossy(&out.stderr);
        let last: Vec<&str> = said.lines().rev().take(3).collect();
        return Err(unreadable(audio, format!("ffmpeg could not decode it: {}", last.into_iter().rev().collect::<Vec<_>>().join(" / "))));
    }
    Ok(())
}

// MARK: WAV

pub mod wav {
    //! Reading and writing RIFF WAVE files with plain samples: 8/16/24/32-bit integers and 32/64-bit floats,
    //! with the plain or the extensible header. RF64 (ffmpeg writes it past 4 GB) is read too.

    use super::*;

    #[derive(Debug, Clone, PartialEq)]
    pub struct Format {
        pub channels: usize,
        pub sample_rate: u32,
        pub bits: u16,
        pub float: bool,
        /// bytes of one frame in the file
        pub block_align: usize,
        pub data_offset: u64,
        /// bytes of samples, cut to whole frames and to what the file really holds
        pub data_len: u64,
    }

    impl Format {
        pub fn frames(&self) -> u64 {
            self.data_len / self.block_align as u64
        }
    }

    fn le16(b: &[u8]) -> u16 {
        u16::from_le_bytes([b[0], b[1]])
    }
    fn le32(b: &[u8]) -> u32 {
        u32::from_le_bytes([b[0], b[1], b[2], b[3]])
    }
    fn le64(b: &[u8]) -> u64 {
        u64::from_le_bytes(b[..8].try_into().unwrap())
    }

    /// The file's format when it is a WAV this module decodes; `None` for anything else (another container,
    /// a compressed WAV, a header that does not add up): those go to ffmpeg.
    pub fn probe(path: &Path) -> Result<Option<Format>> {
        let mut f = File::open(path).map_err(|e| CoreError::io(path, e))?;
        let file_len = f.metadata().map_err(|e| CoreError::io(path, e))?.len();
        let mut head = [0u8; 12];
        if f.read_exact(&mut head).is_err() {
            return Ok(None);
        }
        let rf64 = &head[0..4] == b"RF64";
        if !(rf64 || &head[0..4] == b"RIFF") || &head[8..12] != b"WAVE" {
            return Ok(None);
        }
        let mut fmt: Option<(u16, usize, u32, usize, u16)> = None;
        let mut data64: Option<u64> = None;
        let mut at = 12u64;
        loop {
            let mut ch = [0u8; 8];
            if f.seek(SeekFrom::Start(at)).is_err() || f.read_exact(&mut ch).is_err() {
                return Ok(None);
            }
            let size = u64::from(le32(&ch[4..8]));
            let body = at + 8;
            match &ch[0..4] {
                b"ds64" => {
                    let mut b = [0u8; 28];
                    if size >= 28 && f.read_exact(&mut b).is_ok() {
                        data64 = Some(le64(&b[8..16]));
                    }
                }
                b"fmt " => {
                    let mut b = [0u8; 40];
                    let n = size.min(40) as usize;
                    if n < 16 || f.read_exact(&mut b[..n]).is_err() {
                        return Ok(None);
                    }
                    let mut tag = le16(&b[0..2]);
                    // the extensible header keeps the real tag in the first two bytes of its sub-format
                    if tag == 0xFFFE {
                        if n < 26 {
                            return Ok(None);
                        }
                        tag = le16(&b[24..26]);
                    }
                    fmt = Some((tag, le16(&b[2..4]) as usize, le32(&b[4..8]), le16(&b[12..14]) as usize, le16(&b[14..16])));
                }
                b"data" => {
                    let Some((tag, channels, sample_rate, block_align, bits)) = fmt else { return Ok(None) };
                    let float = tag == 3;
                    let known = (tag == 1 && matches!(bits, 8 | 16 | 24 | 32)) || (float && matches!(bits, 32 | 64));
                    if !known || channels == 0 || channels > 64 || sample_rate == 0 || block_align != channels * usize::from(bits) / 8 {
                        return Ok(None);
                    }
                    let mut len = if size == 0xFFFF_FFFF { data64.unwrap_or(u64::MAX) } else { size };
                    // a size of 0 is a file still being written, or one written to a pipe: what is there is the audio
                    if len == 0 || len > file_len.saturating_sub(body) {
                        len = file_len.saturating_sub(body);
                    }
                    len -= len % block_align as u64;
                    if len == 0 {
                        return Err(unreadable(path, "no audio in it"));
                    }
                    return Ok(Some(Format { channels, sample_rate, bits, float, block_align, data_offset: body, data_len: len }));
                }
                _ => {}
            }
            at = body + size + (size & 1);
            if at >= file_len {
                return Ok(None);
            }
        }
    }

    /// Writes the WAV's samples to `out` as raw interleaved float32.
    pub fn decode(path: &Path, fmt: &Format, out: &Path) -> Result<()> {
        let mut f = File::open(path).map_err(|e| CoreError::io(path, e))?;
        f.seek(SeekFrom::Start(fmt.data_offset)).map_err(|e| CoreError::io(path, e))?;
        let mut w = BufWriter::with_capacity(1 << 20, File::create(out).map_err(|e| CoreError::io(out, e))?);
        let bytes = usize::from(fmt.bits) / 8;
        let mut left = fmt.data_len;
        let mut raw = vec![0u8; (1 << 16) * bytes];
        let mut conv = vec![0u8; (1 << 16) * 4];
        while left > 0 {
            let want = (raw.len() as u64).min(left) as usize;
            f.read_exact(&mut raw[..want]).map_err(|e| CoreError::io(path, e))?;
            left -= want as u64;
            if fmt.float && fmt.bits == 32 {
                w.write_all(&raw[..want]).map_err(|e| CoreError::io(out, e))?;
                continue;
            }
            let n = want / bytes;
            for i in 0..n {
                let b = &raw[i * bytes..(i + 1) * bytes];
                let v: f32 = match (fmt.float, fmt.bits) {
                    (true, _) => f64::from_le_bytes(b.try_into().unwrap()) as f32,
                    (false, 8) => (f32::from(b[0]) - 128.0) / 128.0,
                    (false, 16) => f32::from(i16::from_le_bytes([b[0], b[1]])) / 32768.0,
                    (false, 24) => (i32::from_le_bytes([0, b[0], b[1], b[2]]) >> 8) as f32 / 8_388_608.0,
                    _ => i32::from_le_bytes([b[0], b[1], b[2], b[3]]) as f32 / 2_147_483_648.0,
                };
                conv[i * 4..i * 4 + 4].copy_from_slice(&v.to_le_bytes());
            }
            w.write_all(&conv[..n * 4]).map_err(|e| CoreError::io(out, e))?;
        }
        w.flush().map_err(|e| CoreError::io(out, e))?;
        Ok(())
    }

    fn header(tag: u16, channels: usize, sample_rate: u32, bits: u16, data_len: usize) -> Vec<u8> {
        let block = channels * usize::from(bits) / 8;
        let mut h = Vec::with_capacity(44);
        h.extend_from_slice(b"RIFF");
        h.extend_from_slice(&((36 + data_len) as u32).to_le_bytes());
        h.extend_from_slice(b"WAVEfmt ");
        h.extend_from_slice(&16u32.to_le_bytes());
        h.extend_from_slice(&tag.to_le_bytes());
        h.extend_from_slice(&(channels as u16).to_le_bytes());
        h.extend_from_slice(&sample_rate.to_le_bytes());
        h.extend_from_slice(&(sample_rate * block as u32).to_le_bytes());
        h.extend_from_slice(&(block as u16).to_le_bytes());
        h.extend_from_slice(&bits.to_le_bytes());
        h.extend_from_slice(b"data");
        h.extend_from_slice(&(data_len as u32).to_le_bytes());
        h
    }

    fn write(path: &Path, head: Vec<u8>, body: &[u8]) -> Result<()> {
        let mut bytes = head;
        bytes.extend_from_slice(body);
        let mut f = File::create(path).map_err(|e| CoreError::io(path, e))?;
        f.write_all(&bytes).map_err(|e: io::Error| CoreError::io(path, e))
    }

    /// A float32 WAV of interleaved samples (tests, and a caller that needs a sound on disk).
    pub fn write_f32(path: &Path, channels: usize, sample_rate: u32, samples: &[f32]) -> Result<()> {
        let file = File::create(path).map_err(|e| CoreError::io(path, e))?;
        write_f32_to(file, channels, sample_rate, samples).map_err(|e| CoreError::io(path, e))
    }

    pub(crate) fn write_f32_to(mut file: File, channels: usize, sample_rate: u32, samples: &[f32]) -> io::Result<()> {
        file.write_all(&header(3, channels, sample_rate, 32, std::mem::size_of_val(samples)))?;
        for chunk in samples.chunks(4096) {
            let body: Vec<u8> = chunk.iter().flat_map(|v| v.to_le_bytes()).collect();
            file.write_all(&body)?;
        }
        Ok(())
    }

    /// A 16-bit WAV of interleaved samples (clipped to full scale).
    pub fn write_i16(path: &Path, channels: usize, sample_rate: u32, samples: &[f32]) -> Result<()> {
        let body: Vec<u8> =
            samples.iter().flat_map(|v| ((v.clamp(-1.0, 1.0) * 32767.0).round() as i16).to_le_bytes()).collect();
        write(path, header(1, channels, sample_rate, 16, body.len()), &body)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::atomic::testdir::TestDir;

    fn names(dir: &Path) -> Vec<String> {
        let mut v: Vec<String> = fs::read_dir(dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        v.sort();
        v
    }

    #[test]
    fn a_sound_in_memory_reads_back_and_mono_is_heard_on_both_sides() {
        let p = Pcm::from_samples(2, 48000.0, vec![0.25, -0.25, 1.5, -1.25]).unwrap();
        assert_eq!((p.frames(), p.channels()), (2, 2));
        assert_eq!((p.sample(1, 0), p.sample(1, 1), p.sample(1, 7)), (1.5, -1.25, -1.25));
        let mono = Pcm::from_samples(1, 44100.0, vec![0.5, 0.25]).unwrap();
        assert_eq!((mono.sample(1, 0), mono.sample(1, 1)), (0.25, 0.25));
        assert!((mono.duration() - 2.0 / 44100.0).abs() < 1e-12);
        assert!(Pcm::from_samples(2, 48000.0, vec![0.0; 3]).is_err());
        assert!(Pcm::from_samples(0, 48000.0, vec![]).is_err());
        assert!(p.same(&p.clone()) && !p.same(&mono));
    }

    #[test]
    fn every_plain_wav_decodes_to_the_same_samples() {
        let dir = TestDir::new("pcm-wav");
        let samples: Vec<f32> = (0..2000).flat_map(|i| [(i as f32 / 2000.0) - 0.5, 0.25]).collect();
        // 16-bit, written by this module
        let p16 = dir.path().join("a16.wav");
        wav::write_i16(&p16, 2, 44100, &samples).unwrap();
        let a = Pcm::load(&p16, &dir.path().join(".cache")).unwrap();
        assert_eq!((a.frames(), a.channels(), a.sample_rate()), (2000, 2, 44100.0));
        assert!((a.sample(1500, 0) - samples[3000]).abs() < 1.0 / 32000.0);
        assert!((a.sample(1500, 1) - 0.25).abs() < 1.0 / 32000.0);
        // 24-bit with the extensible header and a chunk before the data, by hand
        let mut bytes: Vec<u8> = Vec::new();
        let body: Vec<u8> = samples.iter().flat_map(|v| { let i = (v * 8_388_607.0).round() as i32; [i as u8, (i >> 8) as u8, (i >> 16) as u8] }).collect();
        bytes.extend_from_slice(b"RIFF");
        bytes.extend_from_slice(&0u32.to_le_bytes());
        bytes.extend_from_slice(b"WAVELIST");
        bytes.extend_from_slice(&3u32.to_le_bytes());
        bytes.extend_from_slice(b"abc\0"); // an odd chunk is padded to an even length
        bytes.extend_from_slice(b"fmt ");
        bytes.extend_from_slice(&40u32.to_le_bytes());
        bytes.extend_from_slice(&0xFFFEu16.to_le_bytes());
        bytes.extend_from_slice(&2u16.to_le_bytes());
        bytes.extend_from_slice(&48000u32.to_le_bytes());
        bytes.extend_from_slice(&(48000u32 * 6).to_le_bytes());
        bytes.extend_from_slice(&6u16.to_le_bytes());
        bytes.extend_from_slice(&24u16.to_le_bytes());
        bytes.extend_from_slice(&22u16.to_le_bytes());
        bytes.extend_from_slice(&24u16.to_le_bytes());
        bytes.extend_from_slice(&3u32.to_le_bytes());
        bytes.extend_from_slice(&[1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71]);
        bytes.extend_from_slice(b"data");
        bytes.extend_from_slice(&(body.len() as u32).to_le_bytes());
        bytes.extend_from_slice(&body);
        let p24 = dir.path().join("b24.wav");
        fs::write(&p24, &bytes).unwrap();
        let b = Pcm::load(&p24, &dir.path().join(".cache")).unwrap();
        assert_eq!((b.frames(), b.sample_rate()), (2000, 48000.0));
        assert!((b.sample(10, 0) - samples[20]).abs() < 1e-6 && (b.sample(1999, 1) - 0.25).abs() < 1e-6);
        // float32: the bytes as they are
        let pf = dir.path().join("c32.wav");
        wav::write_f32(&pf, 2, 48000, &samples).unwrap();
        let c = Pcm::load(&pf, &dir.path().join(".cache")).unwrap();
        assert_eq!(c.samples(), &samples[..]);
    }

    #[test]
    fn a_changed_file_gets_a_new_copy_and_the_old_one_goes() {
        let dir = TestDir::new("pcm-stale");
        let cache = dir.path().join(".cache");
        let p = dir.path().join("fix.wav");
        wav::write_f32(&p, 2, 48000, &[0.1; 200]).unwrap();
        assert_eq!(Pcm::load(&p, &cache).unwrap().frames(), 100);
        wav::write_f32(&p, 2, 48000, &[0.2; 400]).unwrap();
        let again = Pcm::load(&p, &cache).unwrap();
        assert_eq!((again.frames(), again.sample(0, 0)), (200, 0.2));
        let left = names(&cache);
        // on Windows the first copy would still be mapped were its Pcm alive; here it was dropped
        assert_eq!(left.iter().filter(|n| n.ends_with(".f32")).count(), 1, "{left:?}");
    }

    #[test]
    fn what_is_not_audio_is_refused() {
        let dir = TestDir::new("pcm-bad");
        let cache = dir.path().join(".cache");
        let txt = dir.path().join("notes.wav");
        fs::write(&txt, b"RIFF....WAVEdata").unwrap();
        // not a WAV this reader takes: it would go to ffmpeg, and the one named here is not there
        let e = Pcm::load_with(&txt, &cache, Some(Path::new("/no/such/ffmpeg"))).unwrap_err();
        assert!(matches!(e, CoreError::EngineSpawn { .. }), "{e}");
        assert!(matches!(Pcm::load(&dir.path().join("missing.wav"), &cache), Err(CoreError::Io { .. })));
        assert_eq!(names(&cache).iter().filter(|n| !n.starts_with('.')).count(), 0);
    }

    #[test]
    fn an_engine_file_is_copied_before_it_is_mapped() {
        let dir = TestDir::new("pcm-mirror");
        let engine = dir.path().join("work").join("codec-aac.f32");
        fs::create_dir_all(engine.parent().unwrap()).unwrap();
        let samples = [0.25f32, -0.25, 1.5, -1.25];
        fs::write(&engine, samples.iter().flat_map(|v| v.to_le_bytes()).collect::<Vec<u8>>()).unwrap();
        let p = Pcm::map_engine_file(&engine, &dir.path().join(".cache"), 2, 48000.0).unwrap();
        assert_eq!(p.samples(), &samples);
        // the engine can replace and remove its file while the copy plays
        fs::write(&engine, b"").unwrap();
        fs::remove_file(&engine).unwrap();
        assert_eq!(p.sample(1, 0), 1.5);
    }

    #[test]
    fn the_meter_reads_the_next_40_ms_of_what_is_heard() {
        let sr = 48000.0;
        let mut s = vec![0.0f32; 48000 * 2];
        s[2 * 1000] = 0.5; // left only, at frame 1000
        s[2 * 3000 + 1] = 1.0; // right only, at frame 3000: past 40 ms from 0, inside from frame 1100
        let song = Pcm::from_samples(2, sr, s).unwrap();
        let at0 = levels_at(std::slice::from_ref(&song), None, 1.0, 0.0);
        assert!((at0[0] - (20.0 * 0.5f64.log10() + 48.0) / 48.0).abs() < 1e-9);
        assert_eq!(at0[1], 0.0);
        let later = levels_at(std::slice::from_ref(&song), None, 1.0, 1100.0 / sr);
        assert_eq!((later[0], later[1]), (0.0, 1.0));
        // the slot's level counts, full scale is the top
        assert_eq!(levels_at(std::slice::from_ref(&song), None, 4.0, 0.0)[0], 1.0);
        // a difference: the other side minus this one; the same sound twice is silence
        assert_eq!(levels_at(std::slice::from_ref(&song), Some(&song), 1.0, 0.0), [0.0, 0.0]);
        // instruments add up
        let two = levels_at(&[song.clone(), song.clone()], None, 1.0, 0.0);
        assert_eq!(two[0], 1.0);
        assert_eq!(levels_at(&[], None, 1.0, 0.0), [0.0, 0.0]);
        assert_eq!(levels_at(&[song], None, 1.0, 99.0), [0.0, 0.0]);
    }

    /// A file that is not a plain WAV goes through the real ffmpeg (the engine's own, in its environment):
    /// FLAC here, which gives back the 16-bit samples exactly. A path with Hangul and a space in it, as a
    /// song's is.
    #[test]
    fn a_compressed_file_is_decoded_by_ffmpeg_into_the_cache() {
        let Some(ffmpeg) = find_ffmpeg() else {
            assert!(std::env::var_os("AFTERTAKE_REQUIRE_ENGINE").is_none(), "AFTERTAKE_REQUIRE_ENGINE is set, and no ffmpeg was found (the engine's imageio-ffmpeg)");
            eprintln!("no ffmpeg found: the decode through ffmpeg was not run");
            return;
        };
        let dir = TestDir::new("pcm-flac");
        let folder = dir.path().join("가상의 노래");
        fs::create_dir_all(&folder).unwrap();
        let samples: Vec<f32> = (0..4800).flat_map(|i| [(i as f32 * 0.05).sin() * 0.5, (i as f32 * 0.03).cos() * 0.25]).collect();
        let source = folder.join("source.wav");
        wav::write_i16(&source, 2, 44100, &samples).unwrap();
        let flac = folder.join("audio.flac");
        let made = Command::new(&ffmpeg).args(["-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-i"]).arg(&source).args(["-c:a", "flac"]).arg(&flac).output().unwrap();
        assert!(made.status.success(), "{}", String::from_utf8_lossy(&made.stderr));

        let cache = folder.join(".cache");
        let pcm = Pcm::load_with(&flac, &cache, Some(&ffmpeg)).unwrap();
        assert_eq!((pcm.frames(), pcm.channels(), pcm.sample_rate()), (4800, 2, 44100.0));
        let worst = pcm.samples().iter().zip(&samples).map(|(a, b)| (a - b).abs()).fold(0.0f32, f32::max);
        assert!(worst <= 1.0 / 32767.0, "FLAC is lossless: off by {worst}");
        // what is mapped is the app's own copy, and the file the engine owns is not held
        assert!(fs::read_dir(&cache).unwrap().filter_map(|e| e.ok()).any(|e| e.file_name().to_string_lossy().ends_with(".f32")));
        fs::remove_file(&flac).unwrap();
        // and what ffmpeg cannot read is refused, with what ffmpeg said
        fs::write(&flac, b"fLaC and nothing after it").unwrap();
        let Err(refused) = Pcm::load_with(&flac, &cache, Some(&ffmpeg)) else { panic!("what is not audio was loaded") };
        assert_eq!(refused.code(), "invalid_audio");
        assert!(refused.to_string().contains("ffmpeg could not decode it"), "{refused}");
    }

    #[test]
    fn ffmpeg_is_looked_for_where_the_engine_keeps_it() {
        let dir = TestDir::new("pcm-ffmpeg");
        let name = if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" };
        let none = |_: &str| None;
        assert_eq!(find_ffmpeg_from(Some(dir.path()), &none), None);
        // the engine's environment, a few folders above the app
        let engine = dir.path().join("engine");
        let site = if cfg!(windows) { engine.join(".venv").join("Lib") } else { engine.join(".venv").join("lib").join("python3.12") };
        let bin = site.join("site-packages").join("imageio_ffmpeg").join("binaries");
        fs::create_dir_all(&bin).unwrap();
        fs::write(engine.join("pyproject.toml"), "").unwrap();
        fs::write(bin.join("ffmpeg-macos-arm64-v7.1"), "").unwrap();
        fs::write(bin.join("README.md"), "").unwrap();
        let app = dir.path().join("windows").join("target").join("debug");
        fs::create_dir_all(&app).unwrap();
        assert_eq!(find_ffmpeg_from(Some(&app), &none), Some(bin.join("ffmpeg-macos-arm64-v7.1")));
        // beside the app wins over the engine's, and the variable over both
        fs::write(app.join(name), "").unwrap();
        assert_eq!(find_ffmpeg_from(Some(&app), &none), Some(app.join(name)));
        let named = dir.path().join("my-ffmpeg");
        fs::write(&named, "").unwrap();
        let env = |k: &str| (k == "AFTERTAKE_FFMPEG").then(|| named.clone());
        assert_eq!(find_ffmpeg_from(Some(&app), &env), Some(named.clone()));
    }

    #[test]
    fn packaged_bundle_does_not_fall_back_to_path_or_parent_venv() {
        let dir = TestDir::new("pcm-packaged");
        let name = if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" };

        // A parent workspace engine/.venv and a PATH directory both exist
        let parent_bin = dir.path().join("engine").join(".venv").join("Lib").join("site-packages").join("imageio_ffmpeg").join("binaries");
        fs::create_dir_all(&parent_bin).unwrap();
        fs::write(dir.path().join("engine").join("pyproject.toml"), "").unwrap();
        fs::write(parent_bin.join("ffmpeg-win-x86_64"), "").unwrap();

        let path_dir = dir.path().join("pathbin");
        fs::create_dir_all(&path_dir).unwrap();
        fs::write(path_dir.join(name), "").unwrap();

        let bundle = dir.path().join("dist").join("AfterTake-win-x64");
        fs::create_dir_all(&bundle).unwrap();
        fs::write(bundle.join("bundle-manifest.json"), "{}").unwrap();

        let with_path = |k: &str| (k == "PATH").then(|| path_dir.clone());
        assert_eq!(find_ffmpeg_from(Some(&bundle), &with_path), None);

        // Bundled engine/ffmpeg(.exe) is accepted even when packaged
        let bundled = bundle.join("engine").join(name);
        fs::create_dir_all(bundled.parent().unwrap()).unwrap();
        fs::write(&bundled, "").unwrap();
        assert_eq!(find_ffmpeg_from(Some(&bundle), &with_path), Some(bundled));
    }
}
