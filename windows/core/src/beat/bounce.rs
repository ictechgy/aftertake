//! Deterministic WAV bounce and Beat-to-Song export.

use std::fs::{self, File};
use std::io::{BufWriter, Read, Write};
use std::path::Path;

use serde_json::{json, Value};

use crate::error::{CoreError, Result};
use crate::files::atomic::{replace, temp_path, write_json_atomic};
use crate::link::crypto::{hex, sha256, Sha256};
use crate::model::beat::{BeatDocument, BeatProjectMeta};
use crate::model::iso;
use crate::model::song::{ProjectMeta, ProjectSource};
use crate::model::stems::{classify_license, LicenseTier, StemPart, StemsFile, StemsSource};
use crate::model::SCHEMA_VERSION;

use super::app::BeatApp;
use super::{BeatMixer, Schedule};

const BLOCK_FRAMES: usize = 2048;

pub fn bounce_wav(app: &mut BeatApp) -> Result<Value> {
    bounce_wav_from(&app.root, &app.doc)
}

pub fn bounce_wav_from(root: &Path, doc: &BeatDocument) -> Result<Value> {
    if doc.needs_mac_audio() { return Err(CoreError::MacBeatAudio); }
    let hash = render_hash(doc)?;
    let frames = Schedule::compile(doc).total_frames;
    let path = root.join("bases").join(format!("beat-{hash}.wav"));
    if !path.is_file() {
        let mut mixer = BeatMixer::new(doc.clone());
        mixer.play();
        write_rendered_wav(&path, frames, &mut mixer)?;
    }
    Ok(json!({"path": path.to_string_lossy(), "frames": frames,
        "duration": frames as f64 / f64::from(crate::beat::schedule::SAMPLE_RATE), "sha256": file_sha(&path)?}))
}

pub fn export_to_song(app: &mut BeatApp, title: Option<&str>, output_dir: Option<&Path>) -> Result<Value> {
    export_to_song_from(&app.root, &app.meta, &app.doc, title, output_dir)
}

pub fn export_to_song_from(
    root: &Path,
    meta: &BeatProjectMeta,
    doc: &BeatDocument,
    title: Option<&str>,
    output_dir: Option<&Path>,
) -> Result<Value> {
    let _ = bounce_wav_from(root, doc)?;
    let frames = usize::try_from(Schedule::compile(doc).total_frames)
        .map_err(|_| CoreError::InvalidAudio { message: "the Beat export is too large for this platform".into() })?;
    let data_bytes = frames.checked_mul(6).filter(|x| *x <= u32::MAX as usize - 36)
        .ok_or_else(|| CoreError::InvalidAudio { message: "a Beat export is too large for RIFF".into() })? as u32;
    let instrument_ids: Vec<String> = doc.instruments.as_deref().unwrap_or_default().iter().map(|i| i.id.clone()).collect();
    let groups: Vec<(String, Vec<String>)> = vec![
        ("drums".into(), doc.tracks.iter().map(|t| t.id.clone()).collect()),
        ("keys".into(), vec!["keys".into()]),
        ("bass".into(), vec!["bass".into()]),
        ("instruments".into(), instrument_ids),
    ].into_iter().filter(|(_, rows)| !rows.is_empty()).collect();
    // Measure first, then render again with a shared scale. The second pass keeps exports bounded
    // in memory even for long arrangements while preserving a sample-locked integer stem sum.
    let peak = measure_export_peak(doc, &groups, frames);
    let scale = if peak > 0.94 { 0.94 / peak } else { 1.0 };
    let source_hash = render_hash(doc)?;
    let slug = slugify(title.unwrap_or(&meta.title));
    let song_title = title.map(str::to_owned).unwrap_or_else(|| format!("{} (Song)", meta.title));
    let target = if let Some(dir) = output_dir {
        let dir = dir.to_path_buf();
        let parent = dir.parent().unwrap_or_else(|| Path::new("."));
        fs::create_dir_all(parent).map_err(|e| CoreError::io(parent, e))?;
        fs::create_dir(&dir).map_err(|e| if e.kind() == std::io::ErrorKind::AlreadyExists {
            CoreError::InvalidArgument { message: format!("song folder already exists: {}", dir.display()) }
        } else { CoreError::io(&dir, e) })?;
        dir
    } else {
        let parent = root.parent().unwrap_or(root);
        fs::create_dir_all(parent).map_err(|e| CoreError::io(parent, e))?;
        let base: String = format!("{}-song", slug.chars().take(80).collect::<String>());
        let mut chosen = None;
        for retry in 0..1000 {
            let name = if retry == 0 { base.clone() } else { format!("{base}-{}", retry + 1) };
            let candidate = parent.join(&name);
            match fs::create_dir(&candidate) {
                Ok(()) => { chosen = Some(candidate); break; }
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(CoreError::io(&candidate, e)),
            }
        }
        chosen.ok_or_else(|| CoreError::InvalidArgument { message: format!("no free song folder name for {base}") })?
    };
    let actual_slug = target.file_name().and_then(|n| n.to_str()).unwrap_or(&slug).to_string();
    let result = (|| {
        let stems_dir = target.join("stems");
        fs::create_dir_all(&stems_dir).map_err(|e| CoreError::io(&stems_dir, e))?;
        let mut master_writer = Pcm24Writer::create(&target.join("audio.wav"), data_bytes)?;
        let mut parts = Vec::with_capacity(groups.len());
        let mut writers = Vec::with_capacity(groups.len());
        for (name, _) in &groups {
            let file = format!("{name}.wav");
            writers.push(Pcm24Writer::create(&stems_dir.join(&file), data_bytes)?);
            parts.push(StemPart {
                part: name.clone(), name: name.clone(), file: Some(format!("stems/{file}")),
                fix: Some(true), pitch_ok: Some(true),
                extra: [("sample_locked".into(), json!(true))].into(),
                ..Default::default()
            });
        }
        let mut mixers = group_mixers(doc, &groups);
        let mut group_audio = vec![0.0f32; BLOCK_FRAMES * 2];
        let mut group_pcm = vec![0i32; BLOCK_FRAMES * 2];
        let mut integer_sum = vec![0i32; BLOCK_FRAMES * 2];
        for start in (0..frames).step_by(BLOCK_FRAMES) {
            let block_frames = (frames - start).min(BLOCK_FRAMES);
            let block_samples = block_frames * 2;
            integer_sum[..block_samples].fill(0);
            for ((_, mixer), writer) in mixers.iter_mut().zip(writers.iter_mut()) {
                mixer.render_interleaved(&mut group_audio[..block_samples], 2);
                for i in 0..block_samples {
                    let sample = quantize(group_audio[i] * scale);
                    group_pcm[i] = sample;
                    integer_sum[i] = integer_sum[i].saturating_add(sample);
                }
                writer.write_samples(&group_pcm[..block_samples])?;
            }
            master_writer.write_samples(&integer_sum[..block_samples])?;
        }
        for writer in writers { writer.finish()?; }
        master_writer.finish()?;
        let audio_sha = file_sha(&target.join("audio.wav"))?;
        let weights = doc.stems_weights_license.clone().filter(|s| !s.trim().is_empty());
        let tier = classify_license(None, weights.as_deref(), None, Some("aftertake-beat"), None);
        let stems = StemsFile {
            schema_version: Some(SCHEMA_VERSION), generation: Some(source_hash.clone()),
            source: Some(StemsSource {
                provider: Some("aftertake-beat".into()), mode: Some("beat".into()), sample_locked: Some(true),
                commercial_safe: Some(tier == LicenseTier::Cleared), license_tier: Some(tier.as_str().into()),
                weights_license: weights, ..Default::default()
            }),
            parts, audio_sha256: Some(audio_sha.clone()), at: Some(iso::now()),
            backup: None, leftover_db: None, extra: Default::default(),
        };
        write_json_atomic(&target.join("stems.json"), &stems)?;
        write_json_atomic(&target.join("marks.json"), &json!({"schema_version": SCHEMA_VERSION, "marks": []}))?;
        write_json_atomic(&target.join("candidates.json"), &json!({"schema_version": SCHEMA_VERSION, "numbering": {}, "candidates": []}))?;
        let project_meta = ProjectMeta {
            title: song_title.clone(), slug: actual_slug.clone(), audio: "audio.wav".into(), sample_rate: 48_000,
            channels: 2, duration: frames as f64 / f64::from(crate::beat::schedule::SAMPLE_RATE),
            audio_sha256: Some(audio_sha), kind: None, linked_beat: Some(meta.slug.clone()),
            source: Some(ProjectSource { song_dir: None, beat: Some(meta.slug.clone()), audio: Some("audio.wav".into()),
                imported_at: Some(iso::now()), extra: Default::default() }), schema_version: Some(SCHEMA_VERSION), extra: Default::default(),
        };
        write_json_atomic(&target.join("project.json"), &project_meta)?;
        Ok(())
    })();
    if let Err(error) = result { let _ = fs::remove_dir_all(&target); return Err(error); }
    Ok(json!({"project": target.to_string_lossy(), "slug": actual_slug, "title": song_title, "linked_beat": meta.slug,
        "sample_locked": true, "stems": groups.len(), "peak_before_scale": peak, "scale": scale, "source_hash": source_hash}))
}

fn group_mixers(doc: &BeatDocument, groups: &[(String, Vec<String>)]) -> Vec<(String, BeatMixer)> {
    groups.iter().map(|(name, ids)| {
        let mut mixer = BeatMixer::new(doc.clone());
        let row_ids: Vec<String> = mixer.rows().iter().map(|r| r.id.clone()).collect();
        for row_id in row_ids {
            let _ = mixer.set_row_mix(&row_id, None, None, None, Some(ids.contains(&row_id)), None);
        }
        mixer.play();
        (name.clone(), mixer)
    }).collect()
}

fn measure_export_peak(doc: &BeatDocument, groups: &[(String, Vec<String>)], frames: usize) -> f32 {
    let mut mixers = group_mixers(doc, groups);
    let mut group_audio = vec![0.0f32; BLOCK_FRAMES * 2];
    let mut total = vec![0.0f32; BLOCK_FRAMES * 2];
    let mut peak = 0.0f32;
    for start in (0..frames).step_by(BLOCK_FRAMES) {
        let block_samples = (frames - start).min(BLOCK_FRAMES) * 2;
        total[..block_samples].fill(0.0);
        for (_, mixer) in &mut mixers {
            mixer.render_interleaved(&mut group_audio[..block_samples], 2);
            for i in 0..block_samples { total[i] += group_audio[i]; }
        }
        for value in &total[..block_samples] { peak = peak.max(value.abs()); }
    }
    peak
}

fn render_hash(doc: &BeatDocument) -> Result<String> {
    let mut value = serde_json::to_value(doc).map_err(|e| CoreError::Encode { file: "beat.json".into(), message: e.to_string() })?;
    if let Some(map) = value.as_object_mut() { map.remove("updated"); map.remove("stems_weights_license"); }
    let bytes = serde_json::to_vec(&value).map_err(|e| CoreError::Encode { file: "beat.json".into(), message: e.to_string() })?;
    Ok(hex(&sha256(&bytes))[..12].to_string())
}

fn file_sha(path: &Path) -> Result<String> {
    let mut file = File::open(path).map_err(|e| CoreError::io(path, e))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf).map_err(|e| CoreError::io(path, e))?;
        if n == 0 { break; }
        hasher.update(&buf[..n]);
    }
    Ok(hex(&hasher.finalize()))
}

fn write_rendered_wav(path: &Path, frames: u64, mixer: &mut BeatMixer) -> Result<()> {
    let data_bytes = frames.checked_mul(6).filter(|x| *x <= u64::from(u32::MAX - 36))
        .ok_or_else(|| CoreError::InvalidAudio { message: "a Beat WAV is too large for RIFF".into() })? as u32;
    let temp = temp_path(path);
    if let Some(parent) = path.parent() { fs::create_dir_all(parent).map_err(|e| CoreError::io(parent, e))?; }
    let result = (|| {
        let file = File::create(&temp).map_err(|e| CoreError::io(&temp, e))?;
        let mut out = BufWriter::new(file);
        write_header(&mut out, 48_000, 2, 24, data_bytes).map_err(|e| CoreError::io(&temp, e))?;
        let mut audio = vec![0.0f32; BLOCK_FRAMES * 2];
        let mut bytes = vec![0u8; BLOCK_FRAMES * 6];
        let mut remaining = frames as usize;
        while remaining > 0 {
            let block = remaining.min(BLOCK_FRAMES);
            mixer.render_interleaved(&mut audio[..block * 2], 2);
            encode_pcm24(&audio[..block * 2], &mut bytes[..block * 6]);
            out.write_all(&bytes[..block * 6]).map_err(|e| CoreError::io(&temp, e))?;
            remaining -= block;
        }
        out.flush().map_err(|e| CoreError::io(&temp, e))?;
        drop(out);
        replace(&temp, path).map_err(|e| CoreError::io(path, e))
    })();
    if result.is_err() { let _ = fs::remove_file(&temp); }
    result
}

struct Pcm24Writer {
    path: std::path::PathBuf,
    temp: std::path::PathBuf,
    out: Option<BufWriter<File>>,
    bytes: Vec<u8>,
    committed: bool,
}

impl Pcm24Writer {
    fn create(path: &Path, data_bytes: u32) -> Result<Pcm24Writer> {
        let temp = temp_path(path);
        if let Some(parent) = path.parent() { fs::create_dir_all(parent).map_err(|e| CoreError::io(parent, e))?; }
        let file = File::create(&temp).map_err(|e| CoreError::io(&temp, e))?;
        let mut out = BufWriter::new(file);
        if let Err(error) = write_header(&mut out, 48_000, 2, 24, data_bytes) {
            drop(out);
            let _ = fs::remove_file(&temp);
            return Err(CoreError::io(&temp, error));
        }
        Ok(Pcm24Writer { path: path.to_path_buf(), temp, out: Some(out), bytes: vec![0; BLOCK_FRAMES * 2 * 3], committed: false })
    }

    fn write_samples(&mut self, samples: &[i32]) -> Result<()> {
        if samples.len() % 2 != 0 { return Err(CoreError::InvalidAudio { message: "stereo PCM has an odd sample count".into() }); }
        let out = self.out.as_mut().expect("an unfinished WAV writer has an open file");
        for chunk in samples.chunks(BLOCK_FRAMES * 2) {
            let bytes = &mut self.bytes[..chunk.len() * 3];
            let (encoded, _) = bytes.as_chunks_mut::<3>();
            for (sample, sample_bytes) in chunk.iter().zip(encoded) {
                let value = sample.clamp(&-8_388_608, &8_388_607).to_le_bytes();
                sample_bytes.copy_from_slice(&value[..3]);
            }
            out.write_all(bytes).map_err(|e| CoreError::io(&self.temp, e))?;
        }
        Ok(())
    }

    fn finish(mut self) -> Result<()> {
        let mut out = self.out.take().expect("an unfinished WAV writer has an open file");
        out.flush().map_err(|e| CoreError::io(&self.temp, e))?;
        drop(out);
        replace(&self.temp, &self.path).map_err(|e| CoreError::io(&self.path, e))?;
        self.committed = true;
        Ok(())
    }
}
impl Drop for Pcm24Writer {
    fn drop(&mut self) {
        if !self.committed { let _ = fs::remove_file(&self.temp); }
    }
}

fn write_header(out: &mut impl Write, sample_rate: u32, channels: u16, bits: u16, data_bytes: u32) -> std::io::Result<()> {
    out.write_all(b"RIFF")?; out.write_all(&(36u32 + data_bytes).to_le_bytes())?; out.write_all(b"WAVEfmt ")?;
    out.write_all(&16u32.to_le_bytes())?; out.write_all(&1u16.to_le_bytes())?; out.write_all(&channels.to_le_bytes())?;
    out.write_all(&sample_rate.to_le_bytes())?; let block = channels * (bits / 8);
    out.write_all(&(sample_rate * u32::from(block)).to_le_bytes())?; out.write_all(&block.to_le_bytes())?;
    out.write_all(&bits.to_le_bytes())?; out.write_all(b"data")?; out.write_all(&data_bytes.to_le_bytes())
}

fn encode_pcm24(samples: &[f32], bytes: &mut [u8]) {
    let (chunks, _) = bytes.as_chunks_mut::<3>();
    for (sample, chunk) in samples.iter().zip(chunks) {
        let value = quantize(*sample).to_le_bytes(); chunk.copy_from_slice(&value[..3]);
    }
}

fn quantize(sample: f32) -> i32 {
    (sample.clamp(-1.0, 1.0) * if sample < 0.0 { 8_388_608.0 } else { 8_388_607.0 }).round() as i32
}

fn slugify(text: &str) -> String {
    let mut out = String::new(); let mut dash = false;
    for ch in text.chars() {
        if ch.is_alphanumeric() { if dash && !out.is_empty() { out.push('-'); } out.extend(ch.to_lowercase()); dash = false; }
        else { dash = true; }
    }
    if out.is_empty() { "beat-song".into() } else { out }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::atomic::testdir::TestDir;
    use crate::model::beat::starter_beat;

    #[test]
    fn bounce_and_song_export_write_valid_sample_locked_audio() {
        let temp = TestDir::new("beat-export");
        let root = BeatApp::create("Synthetic Beat", Some("boombap"), None, temp.path()).unwrap();
        let mut app = BeatApp::open(&root).unwrap();
        app.doc.sections[0].bars = 1;
        app.doc.sections[0].pattern.bars = 1;
        app.persist().unwrap();

        let bounce = bounce_wav(&mut app).unwrap();
        let bounce_path = Path::new(bounce["path"].as_str().unwrap());
        let bounce_bytes = fs::read(bounce_path).unwrap();
        assert_eq!(&bounce_bytes[..4], b"RIFF");
        assert_eq!(u32::from_le_bytes(bounce_bytes[40..44].try_into().unwrap()) as usize, bounce_bytes.len() - 44);
        assert_eq!(bounce["frames"].as_u64().unwrap() as usize, (bounce_bytes.len() - 44) / 6);

        app.doc.stems_weights_license = Some("Research / MUSDB18 (#327)".into());
        let target = temp.path().join("exported-song");
        let exported = export_to_song(&mut app, Some("Synthetic Export"), Some(&target)).unwrap();
        assert_eq!(exported["sample_locked"], true);
        let metadata: StemsFile = serde_json::from_slice(&fs::read(target.join("stems.json")).unwrap()).unwrap();
        let source = metadata.source.as_ref().unwrap();
        assert_eq!(source.sample_locked, Some(true));
        assert_eq!(source.license_tier(), LicenseTier::AuthorRestricted);
        assert_eq!(source.commercial_safe, Some(false));
        assert_eq!(metadata.audio_sha256.as_ref().unwrap().len(), 64);
        assert_eq!(metadata.present().len(), 3);
        assert!(metadata.parts.iter().all(|p| !p.name.is_empty() && p.extra["sample_locked"] == true
            && p.fix == Some(true) && p.pitch_ok == Some(true)));
        let mut song = crate::app::SongApp::new();
        song.open(&target, &mut crate::app::test_support::deck()).unwrap();
        assert_eq!(song.stems.as_ref(), Some(&metadata));

        let master = read_pcm24(&target.join("audio.wav"));
        let mut sum = vec![0i32; master.len()];
        for part in &metadata.parts {
            let path = target.join(part.file.as_deref().unwrap());
            for (total, sample) in sum.iter_mut().zip(read_pcm24(&path)) { *total += sample; }
        }
        assert_eq!(master, sum, "the exported master must be the exact aligned integer sum of its stems");
        let project: Value = serde_json::from_slice(&fs::read(target.join("project.json")).unwrap()).unwrap();
        assert_eq!(project["linked_beat"], app.meta.slug);
    }

    fn read_pcm24(path: &Path) -> Vec<i32> {
        let bytes = fs::read(path).unwrap();
        assert_eq!(&bytes[..4], b"RIFF");
        let (samples, _) = bytes[44..].as_chunks::<3>();
        samples.iter().map(|[a, b, c]| i32::from_le_bytes([*a, *b, *c, if *c & 0x80 != 0 { 0xff } else { 0 }])).collect()
    }

    #[test]
    fn empty_pattern_exports_a_valid_silent_beat() {
        let temp = TestDir::new("beat-silent");
        let root = BeatApp::create("Silent Beat", None, None, temp.path()).unwrap();
        let mut app = BeatApp::open(&root).unwrap();
        app.doc = starter_beat("none");
        app.doc.sections[0].bars = 1;
        app.doc.sections[0].pattern.bars = 1;
        app.doc.sections[0].pattern.hits.clear();
        app.doc.keys.muted = Some(true);
        app.doc.bass.muted = Some(true);
        app.persist().unwrap();
        let result = bounce_wav(&mut app).unwrap();
        let path = Path::new(result["path"].as_str().unwrap());
        assert!(read_pcm24(path).iter().all(|sample| *sample == 0));
    }

    #[test]
    fn repeated_export_to_song_uses_unique_folders_and_matching_slug() {
        let temp = TestDir::new("beat-export-repeat");
        let root = BeatApp::create("Repeat Beat", Some("boombap"), None, temp.path()).unwrap();
        let mut app = BeatApp::open(&root).unwrap();
        app.doc.sections[0].bars = 1;
        app.doc.sections[0].pattern.bars = 1;
        app.persist().unwrap();

        let first = export_to_song(&mut app, Some("Repeat Export"), None).unwrap();
        let first_dir = Path::new(first["project"].as_str().unwrap());
        let first_meta: Value = serde_json::from_slice(&fs::read(first_dir.join("project.json")).unwrap()).unwrap();
        assert_eq!(first_dir.file_name().unwrap().to_str().unwrap(), "repeat-export-song");
        assert_eq!(first_meta["slug"], "repeat-export-song");
        assert_eq!(first["slug"], "repeat-export-song");

        let second = export_to_song(&mut app, Some("Repeat Export"), None).unwrap();
        let second_dir = Path::new(second["project"].as_str().unwrap());
        let second_meta: Value = serde_json::from_slice(&fs::read(second_dir.join("project.json")).unwrap()).unwrap();
        assert_eq!(second_dir.file_name().unwrap().to_str().unwrap(), "repeat-export-song-2");
        assert_eq!(second_meta["slug"], "repeat-export-song-2");
        assert_eq!(second["slug"], "repeat-export-song-2");

        let explicit = temp.path().join("custom-folder-name");
        let third = export_to_song(&mut app, Some("Repeat Export"), Some(&explicit)).unwrap();
        let third_meta: Value = serde_json::from_slice(&fs::read(explicit.join("project.json")).unwrap()).unwrap();
        assert_eq!(third_meta["slug"], "custom-folder-name");
        assert_eq!(third["slug"], "custom-folder-name");
    }
}
