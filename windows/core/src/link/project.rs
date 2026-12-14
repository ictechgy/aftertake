//! What the phone is shown of a project (`AppModel+Link.swift`: `linkProjectSummaries`, `linkProjectState`,
//! `buildLinkAssets`, `computeRevision`, and `AfterTakeLinkServer.resolveWhitelistedAsset`).
//!
//! A project open in the app is described from the song screen ([`SongApp`]), which may hold changes newer
//! than its files; any other one from its files. Either way the assets carry a key made of each file's real
//! stamp (path, size, mtime), and the revision is made of those keys: a 완성본, fix or codec preview made
//! again changes the revision even when its name stays, so the phone never keeps old audio.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use serde::{Deserialize, Serialize};

use super::crypto::sha256_hex;
use crate::analysis::Peaks;
use crate::app::SongApp;
use crate::files::{list_projects, ProjectFiles};
use crate::model::link::{LinkAsset, LinkPeaks, LinkProjectState, LinkProjectSummary};
use crate::model::text::{candidate_label, Text};
use crate::model::{
    AppSettingsFile, Candidate, CandidatesFile, CodecFile, Extra, LyricsFile, Mark, MarksFile, MasterFile, ProjectMeta,
    SCHEMA_VERSION,
};

#[derive(Deserialize)]
struct KindCheck {
    #[serde(default)]
    kind: Option<String>,
}

/// A beat project (`project.json` `kind: "beat"`): the phone is not shown those.
pub fn is_beat(f: &ProjectFiles) -> bool {
    f.read::<KindCheck>("project.json").and_then(|k| k.kind).as_deref() == Some("beat")
}

/// A project name the phone may ask for: not empty, not hidden, no separators (`isSafeSlug`).
pub fn is_safe_slug(slug: &str) -> bool {
    !slug.is_empty() && slug != "." && slug != ".." && !slug.starts_with('.') && !slug.contains(['/', '\\', '\0'])
}

/// The project folders the phone can see: the open one first (when it is a project), then the projects
/// folder's, each name once (`knownProjectURLs`). The name of the folder is the project's slug.
pub fn known_projects(open: Option<&Path>, projects_dir: Option<&Path>) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    let mut seen = BTreeSet::new();
    let open = open.filter(|r| r.join("project.json").is_file()).map(Path::to_path_buf);
    let listed = projects_dir.map(list_projects).unwrap_or_default();
    for dir in open.into_iter().chain(listed) {
        let Some(name) = dir.file_name().map(|n| n.to_string_lossy().into_owned()) else { continue };
        if seen.insert(name) {
            out.push(dir);
        }
    }
    out
}

/// The folder's name: the slug the phone knows the project by.
pub fn slug_of(dir: &Path) -> String {
    dir.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

/// The fixed versions the phone gets: those put away (보관) left out, each with its fix number, so the phone's
/// count per marker stays the app's with some missing from the list (`linkCandidates`).
pub fn link_candidates(all: &[Candidate], numbers: &BTreeMap<String, i64>, archived: &BTreeSet<String>) -> Vec<Candidate> {
    all.iter()
        .filter(|c| !archived.contains(&c.id))
        .map(|c| {
            let mut c = c.clone();
            if c.stored_number().is_none() {
                if let Some(n) = numbers.get(&c.id) {
                    c.number = crate::model::lenient::LenientInt(Some(*n));
                }
            }
            c
        })
        .collect()
}

fn mtime_ms(meta: &std::fs::Metadata) -> Option<i64> {
    let d = meta.modified().ok()?.duration_since(UNIX_EPOCH).ok()?;
    Some((d.as_nanos() as f64 / 1e6).round() as i64)
}

/// Size, the cache key (`sha256("<path>|<size>|<mtime ms>|<ext>")`, 24 hex digits) and the extension of a
/// project file; None when it is not there.
pub fn file_stats(f: &ProjectFiles, rel: &str) -> Option<(i64, String, String)> {
    let path = f.path(rel);
    let meta = std::fs::metadata(&path).ok().filter(|m| m.is_file())?;
    let size = meta.len() as i64;
    let ext = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    let key = sha256_hex(&format!("{rel}|{size}|{}|{ext}", mtime_ms(&meta)?));
    Some((size, key[..24].to_string(), ext))
}

/// The audio the phone can fetch: the original, the 완성본, every fix shown, and the codec previews.
pub fn build_assets(f: &ProjectFiles, meta: &ProjectMeta, candidates: &[Candidate], master: Option<&MasterFile>, codec: Option<&CodecFile>) -> Vec<LinkAsset> {
    let mut assets = Vec::new();
    let asset = |id: String, label: String, mark_id: Option<String>, kind: &str, format: String, sr: Option<i64>, ch: Option<i64>, size: i64, key: String| LinkAsset {
        asset_id: id,
        label,
        mark_id,
        kind: kind.to_string(),
        format,
        sample_rate: sr,
        channels: ch,
        size_bytes: Some(size),
        cache_key: key,
        extra: Extra::new(),
    };
    let fmt = |ext: String| if ext.is_empty() { "wav".to_string() } else { ext };
    if let Some((size, key, ext)) = file_stats(f, &meta.audio) {
        assets.push(asset("original".into(), Text::key("원본").korean(), None, "original", fmt(ext), Some(meta.sample_rate), Some(meta.channels), size, key));
    }
    if let Some(m) = master {
        if let Some((size, key, ext)) = file_stats(f, &m.file) {
            assets.push(asset("master".into(), Text::key("완성본").korean(), None, "master", fmt(ext), Some(meta.sample_rate), Some(meta.channels), size, key));
        }
    }
    for c in candidates {
        if let Some((size, key, ext)) = file_stats(f, &c.file) {
            assets.push(asset(format!("cand:{}", c.id), candidate_label(c).korean(), c.mark_id.clone(), "candidate", fmt(ext), Some(meta.sample_rate), Some(meta.channels), size, key));
        }
    }
    if let Some(codec) = codec {
        for v in &codec.versions {
            if let Some((size, key, _)) = file_stats(f, &v.file) {
                assets.push(asset(format!("codec:{}", v.preset), v.service.clone(), None, "codec", "f32".into(), Some(codec.sample_rate as i64), Some(codec.channels), size, key));
            }
        }
    }
    assets
}

/// The state's revision (`computeRevision`): 16 hex digits of SHA-256 over the marks, every asset's key (so
/// a file made again is a new revision), the 완성본's file, the codec previews' time and the lyrics offset.
pub fn revision(marks: &[Mark], assets: &[LinkAsset], master: Option<&MasterFile>, codec: Option<&CodecFile>, lyrics_offset: f64) -> String {
    #[derive(Serialize)]
    struct Rev<'a> {
        #[serde(rename = "assetKeys")]
        asset_keys: Vec<String>,
        #[serde(rename = "codecCreated")]
        codec_created: Option<&'a str>,
        #[serde(rename = "lyricsOffset")]
        lyrics_offset: f64,
        marks: &'a [Mark],
        #[serde(rename = "masterFile")]
        master_file: Option<&'a str>,
    }
    let rev = Rev {
        asset_keys: assets.iter().map(|a| format!("{}:{}", a.asset_id, a.cache_key)).collect(),
        codec_created: codec.map(|c| c.created.as_str()),
        lyrics_offset,
        marks,
        master_file: master.map(|m| m.file.as_str()),
    };
    let text = serde_json::to_string(&rev).unwrap_or_default();
    sha256_hex(&text)[..16].to_string()
}

fn exists(f: &ProjectFiles, rel: &str) -> bool {
    f.path(rel).exists()
}

/// A project that is not open, from its files. None for a beat project or one whose project.json does not read.
pub fn summary_of_folder(dir: &Path) -> Option<LinkProjectSummary> {
    let f = ProjectFiles::new(dir);
    if is_beat(&f) {
        return None;
    }
    let meta: ProjectMeta = f.read("project.json")?;
    let marks = f.read::<MarksFile>("marks.json").map(|m| m.marks).unwrap_or_default();
    let master = f.read::<MasterFile>("master.json").filter(|m| exists(&f, &m.file));
    let updated = marks.iter().map(|m| m.updated.clone()).max().or_else(|| master.as_ref().map(|m| m.created.clone()));
    Some(LinkProjectSummary {
        slug: slug_of(dir),
        title: meta.title,
        kind: "song".into(),
        duration: meta.duration,
        marks_count: marks.len() as i64,
        resolved_count: marks.iter().filter(|m| m.status == "resolved").count() as i64,
        has_master: master.is_some(),
        updated,
        open_on_mac: false,
        extra: Extra::new(),
    })
}

/// The project open in the app, from its song screen.
pub fn summary_of_open(dir: &Path, app: &SongApp) -> Option<LinkProjectSummary> {
    let meta = app.meta()?;
    let marks = app.marks();
    let master = app.master();
    Some(LinkProjectSummary {
        slug: slug_of(dir),
        title: meta.title.clone(),
        kind: "song".into(),
        duration: meta.duration,
        marks_count: marks.len() as i64,
        resolved_count: marks.iter().filter(|m| m.status == "resolved").count() as i64,
        has_master: master.is_some(),
        updated: marks.iter().map(|m| m.updated.clone()).max().or_else(|| master.map(|m| m.created.clone())),
        open_on_mac: true,
        extra: Extra::new(),
    })
}

/// A project that is not open, from its files (`linkProjectState` for a closed project).
pub fn state_of_folder(dir: &Path) -> Option<LinkProjectState> {
    let f = ProjectFiles::new(dir);
    if is_beat(&f) {
        return None;
    }
    let meta: ProjectMeta = f.read("project.json")?;
    let lyrics: Option<LyricsFile> = f.read("lyrics.json");
    let settings: Option<AppSettingsFile> = f.read("app.json");
    let lyrics_offset = settings.as_ref().map_or(0.0, |s| s.lyrics_offset);
    let marks = f.read::<MarksFile>("marks.json").map(|m| m.marks).unwrap_or_default();
    let cf: Option<CandidatesFile> = f.read("candidates.json");
    let archived: BTreeSet<String> = settings.as_ref().and_then(|s| s.archived_candidates.clone()).unwrap_or_default().into_iter().collect();
    let numbers = cf.as_ref().map(CandidatesFile::numbers).unwrap_or_default();
    let candidates: Vec<Candidate> = link_candidates(cf.as_ref().map_or(&[][..], |c| &c.candidates), &numbers, &archived).into_iter().filter(|c| exists(&f, &c.file)).collect();
    let master = f.read::<MasterFile>("master.json").filter(|m| exists(&f, &m.file));
    let codec = match (&master, f.read::<CodecFile>("codec.json")) {
        (Some(m), Some(c)) if c.master_file == m.file && c.is_current() && c.versions.iter().all(|v| exists(&f, &v.file)) => Some(c),
        _ => None,
    };
    Some(assemble(&f, meta, lyrics, lyrics_offset, marks, candidates, master, codec, None))
}

/// The project open in the app (`linkProjectState` for the open project): what its screen holds, and the
/// waveform when the app has computed it.
pub fn state_of_open(dir: &Path, app: &SongApp, peaks: Option<&Peaks>) -> Option<LinkProjectState> {
    let meta = app.meta()?.clone();
    let f = ProjectFiles::new(dir);
    let lyrics = (!app.lines.is_empty()).then(|| LyricsFile { source: None, lines: app.lines.clone(), extra: Extra::new() });
    let candidates = link_candidates(&app.candidates, &app.numbers, &app.archived);
    let peaks = peaks.map(|p| LinkPeaks::downsample(p, meta.sample_rate as f64, LinkPeaks::MAX_BINS));
    Some(assemble(&f, meta, lyrics, app.lyrics_offset(), app.marks().to_vec(), candidates, app.master().cloned(), app.codec().cloned(), peaks))
}

#[allow(clippy::too_many_arguments)]
fn assemble(
    f: &ProjectFiles,
    meta: ProjectMeta,
    lyrics: Option<LyricsFile>,
    lyrics_offset: f64,
    marks: Vec<Mark>,
    candidates: Vec<Candidate>,
    master: Option<MasterFile>,
    codec: Option<CodecFile>,
    peaks: Option<LinkPeaks>,
) -> LinkProjectState {
    let assets = build_assets(f, &meta, &candidates, master.as_ref(), codec.as_ref());
    let rev = revision(&marks, &assets, master.as_ref(), codec.as_ref(), lyrics_offset);
    LinkProjectState {
        schema_version: SCHEMA_VERSION,
        revision: rev,
        project: meta,
        lyrics,
        lyrics_offset,
        marks,
        candidates,
        master,
        codec,
        assets,
        peaks,
        extra: Extra::new(),
    }
}

/// The file an asset id names, inside the project and nowhere else (`resolveWhitelistedAsset`): `original`,
/// `master`, `cand:<id>` and `codec:<preset>`, looked up in the project's own files; the path, with links
/// followed, must stay inside the project folder and be a file. Returns the path and the name it had there.
pub fn resolve_asset(asset_id: &str, dir: &Path) -> Option<(PathBuf, String)> {
    let f = ProjectFiles::new(dir);
    let rel = if asset_id == "original" {
        f.read::<ProjectMeta>("project.json").map(|m| m.audio)
    } else if asset_id == "master" {
        f.read::<MasterFile>("master.json").map(|m| m.file)
    } else if let Some(cid) = asset_id.strip_prefix("cand:") {
        f.read::<CandidatesFile>("candidates.json").and_then(|c| c.candidates.into_iter().find(|c| c.id == cid)).map(|c| c.file)
    } else if let Some(preset) = asset_id.strip_prefix("codec:") {
        f.read::<CodecFile>("codec.json").and_then(|c| c.versions.into_iter().find(|v| v.preset == preset)).map(|v| v.file)
    } else {
        None
    }?;
    if rel.is_empty() {
        return None;
    }
    let base = std::fs::canonicalize(dir).ok()?;
    let found = std::fs::canonicalize(f.path(&rel)).ok()?;
    if found == base || !found.starts_with(&base) || !found.is_file() {
        return None;
    }
    Some((found, rel))
}

/// The folder of the project the phone names: one of [`known_projects`], by its folder name.
pub fn find_project(slug: &str, open: Option<&Path>, projects_dir: Option<&Path>) -> Option<PathBuf> {
    if !is_safe_slug(slug) {
        return None;
    }
    known_projects(open, projects_dir).into_iter().find(|d| slug_of(d) == slug)
}

/// A host of projects that are all closed: a projects folder, read and written as files (the app's host
/// puts its open project in front of this).
#[derive(Debug, Clone)]
pub struct FolderHost {
    pub projects_dir: PathBuf,
}

impl super::LinkHost for FolderHost {
    fn projects(&self) -> Vec<LinkProjectSummary> {
        known_projects(None, Some(&self.projects_dir)).iter().filter_map(|d| summary_of_folder(d)).collect()
    }

    fn state(&self, slug: &str) -> Option<LinkProjectState> {
        state_of_folder(&self.project_dir(slug)?)
    }

    fn project_dir(&self, slug: &str) -> Option<PathBuf> {
        find_project(slug, None, Some(&self.projects_dir)).filter(|d| !is_beat(&ProjectFiles::new(d)))
    }

    fn apply_ops(&self, slug: &str, request: &crate::model::link::LinkOpBatchRequest) -> crate::error::Result<Option<crate::model::link::LinkOpBatchResponse>> {
        match self.project_dir(slug) {
            Some(dir) => super::ops::apply_closed(&dir, request),
            None => Ok(None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::atomic::testdir::TestDir;

    #[test]
    fn slugs_and_asset_ids_cannot_leave_the_project() {
        for ok in ["가상의-노래", "song_1", "a.b"] {
            assert!(is_safe_slug(ok), "{ok}");
        }
        for bad in ["", ".", "..", ".hidden", "a/b", "a\\b", "a\0b"] {
            assert!(!is_safe_slug(bad), "{bad:?}");
        }
        let root = TestDir::new("link-assets");
        let dir = root.path().join("곡");
        std::fs::create_dir_all(dir.join("candidates")).unwrap();
        std::fs::write(root.path().join("secret.wav"), b"outside").unwrap();
        std::fs::write(dir.join("audio.wav"), b"RIFF").unwrap();
        std::fs::write(dir.join("candidates").join("c1.wav"), b"c1").unwrap();
        std::fs::write(dir.join("project.json"), r#"{"title":"t","slug":"s","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":1}"#).unwrap();
        std::fs::write(dir.join("candidates.json"), r#"{"candidates":[
            {"id":"c1","slot":1,"label":"a","file":"candidates/c1.wav"},
            {"id":"up","slot":2,"label":"b","file":"../secret.wav"},
            {"id":"dir","slot":3,"label":"c","file":"candidates"},
            {"id":"none","slot":4,"label":"d","file":"nope.wav"}]}"#).unwrap();
        assert_eq!(resolve_asset("original", &dir).map(|r| r.1), Some("audio.wav".into()));
        assert_eq!(resolve_asset("cand:c1", &dir).map(|r| r.1), Some("candidates/c1.wav".into()));
        for bad in ["cand:up", "cand:dir", "cand:none", "cand:", "master", "codec:apple", "../project.json", "audio.wav"] {
            assert!(resolve_asset(bad, &dir).is_none(), "{bad}");
        }
    }
}
