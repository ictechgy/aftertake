//! stems.json, melody.json and tempo.json, all the engine's (the app writes stems.json only when it makes a
//! song out of a beat).

use serde::{Deserialize, Serialize};

use super::lenient::{int, opt_int};
use super::Extra;

/// Where the stems came from. Every field is optional: older files write `"source": {}`; a Suno import
/// writes `clip_id` and `mode`; a local split writes `provider` (`"local-mlx"` on a Mac with MLX,
/// `"local-onnx"` elsewhere, Windows among them), `model` (`"kim-melband-roformer"`), the `model_sha` of the
/// file that ran, its `weights_license`, `sample_locked`, the residuals and how it ran (`quality` "fast" or
/// "precise", `num_overlap` for RoFormer or `shifts` for Demucs, `resampler`, and on ONNX Runtime
/// `execution_provider` and `cpu_fallback`); a song made from a beat writes `"aftertake-beat"`.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct StemsSource {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    /// the ONNX Runtime provider that ran the split (`"DmlExecutionProvider"` on Windows with DirectML), or
    /// `"CPUExecutionProvider"` as soon as one of its graphs ended there; null when no ONNX graph ran (MLX)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_provider: Option<String>,
    /// the CPU did work an accelerator was asked for
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cpu_fallback: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_sha: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weights_license: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub license_tier: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commercial_safe: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runner_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terms_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confirmed_at: Option<String>,
    /// the stems add up to the original sample for sample (a local split or verified lossless external WAVs)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sample_locked: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remainder_folded: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub raw_residual_rms_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub residual_rms_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clip_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quality: Option<String>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub num_overlap: Option<i64>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub shifts: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resampler: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// Canonical 4-state stem provenance tier aligned with Python `models.py` and Swift `StemsFile.LicenseTier`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum LicenseTier {
    Cleared,
    Unverified,
    DatasetNotice,
    AuthorRestricted,
}

impl LicenseTier {
    pub fn as_str(self) -> &'static str {
        match self {
            LicenseTier::Cleared => "cleared",
            LicenseTier::Unverified => "unverified",
            LicenseTier::DatasetNotice => "dataset_notice",
            LicenseTier::AuthorRestricted => "author_restricted",
        }
    }

    pub fn from_str_opt(s: &str) -> Option<LicenseTier> {
        match s.trim().to_ascii_lowercase().as_str() {
            "cleared" => Some(LicenseTier::Cleared),
            "unverified" => Some(LicenseTier::Unverified),
            "dataset_notice" => Some(LicenseTier::DatasetNotice),
            "author_restricted" => Some(LicenseTier::AuthorRestricted),
            _ => None,
        }
    }

    pub fn requires_review(self) -> bool {
        matches!(self, LicenseTier::DatasetNotice | LicenseTier::AuthorRestricted)
    }
}

/// The engine's `LOCAL_PROVIDERS`.
pub const LOCAL_PROVIDERS: [&str; 2] = ["local-mlx", "local-onnx"];
/// Author-restricted markers (`author_restricted`).
pub const RESTRICTED_MARKERS: [&str; 10] = [
    "author_restricted",
    "#327", "research", "non-commercial", "noncommercial", "non commercial", "cc-by-nc", "cc by-nc", "연구용", "비상업",
];
/// Non-commercial training dataset markers (`dataset_notice`).
pub const DATASET_NOTICE_MARKERS: [&str; 3] = ["musdb18", "moisesdb", "dataset_notice"];
pub const RESTRICTED_MODEL_IDS: [&str; 15] = [
    "htdemucs", "htdemucs_6s",
    "deformer", "deformer_s", "deformer_m", "deformer_paper", "deformer_paper_adv",
    "deformer-s", "deformer-m", "deformer-paper", "deformer-paper-adv",
    "demucs-cli", "managed-demucs-cli", "managed-deformer-m", "managed-deformer-s",
];
/// Registry IDs of managed or system DeFormer / Demucs CLI installs (`managed-deformer-m-2`, `system-demucs-cli` …):
/// author_restricted whatever the runner is named or marked (the engine's `_RESTRICTED_RUNNER_PREFIXES`).
pub const RESTRICTED_RUNNER_PREFIXES: [&str; 6] = [
    "managed-deformer",
    "managed-demucs",
    "system-deformer",
    "system-demucs",
    "deformer-",
    "demucs-cli",
];

pub fn is_restricted_runner_id(runner_id: Option<&str>) -> bool {
    let rid = runner_id.unwrap_or("").trim().to_lowercase();
    !rid.is_empty()
        && (RESTRICTED_MODEL_IDS.contains(&rid.as_str()) || RESTRICTED_RUNNER_PREFIXES.iter().any(|p| rid.starts_with(p)))
}
pub const DATASET_NOTICE_MODEL_IDS: [&str; 9] = [
    "kim-melband-roformer",
    "kim-melband-roformer-onnx",
    "mel-roformer-kim-vocal-2",
    "scnet",
    "scnet-onnx",
    "scnet-large",
    "scnet-large-onnx",
    "kim-melband-roformer+scnet-large",
    "subroformer",
];
/// Combined markers for legacy standalone `is_research_weights(Option<&str>)` callers.
pub const RESEARCH_MARKERS: [&str; 13] = [
    "author_restricted",
    "#327", "research", "non-commercial", "noncommercial", "non commercial", "cc-by-nc", "cc by-nc",
    "연구용", "비상업", "musdb18", "moisesdb", "dataset_notice",
];

fn mentions_deformer(lower: &str) -> bool {
    if lower.contains("facebook/deformer") || lower.contains("facebookresearch/deformer") {
        return true;
    }
    lower
        .split(|c: char| !c.is_ascii_alphanumeric())
        .any(|tok| tok == "deformer")
}

/// Classify stem source/provenance into the canonical 4-state tier (including tool/runner/terms context).
#[allow(clippy::too_many_arguments)]
pub fn classify_license_with_context(
    license_tier: Option<&str>,
    weights_license: Option<&str>,
    model: Option<&str>,
    provider: Option<&str>,
    commercial_safe: Option<bool>,
    tool: Option<&str>,
    runner_id: Option<&str>,
    terms_url: Option<&str>,
) -> LicenseTier {
    if let Some(parsed) = license_tier.and_then(LicenseTier::from_str_opt) {
        return parsed;
    }
    let text = [weights_license, tool, runner_id, terms_url]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase();
    let model_name = model.unwrap_or("").trim().to_lowercase();
    let mut tokens = model_name.split(['+', ',']).map(str::trim);
    if RESTRICTED_MARKERS.iter().any(|m| text.contains(m))
        || tokens.any(|t| RESTRICTED_MODEL_IDS.contains(&t))
        || model_name.contains("htdemucs")
        || mentions_deformer(&model_name)
        || mentions_deformer(&text)
        || is_restricted_runner_id(runner_id)
    {
        return LicenseTier::AuthorRestricted;
    }
    let mut tokens = model_name.split(['+', ',']).map(str::trim);
    if DATASET_NOTICE_MARKERS.iter().any(|m| text.contains(m))
        || tokens.any(|t| DATASET_NOTICE_MODEL_IDS.contains(&t))
    {
        return LicenseTier::DatasetNotice;
    }
    if provider.is_some_and(|p| p.eq_ignore_ascii_case("aftertake-beat")) || commercial_safe == Some(true) {
        return LicenseTier::Cleared;
    }
    LicenseTier::Unverified
}

/// Classify stem source/provenance into the canonical 4-state tier.
pub fn classify_license(
    license_tier: Option<&str>,
    weights_license: Option<&str>,
    model: Option<&str>,
    provider: Option<&str>,
    commercial_safe: Option<bool>,
) -> LicenseTier {
    classify_license_with_context(
        license_tier,
        weights_license,
        model,
        provider,
        commercial_safe,
        None,
        None,
        None,
    )
}

/// Whether a weights licence text carries research or dataset-notice markers (case ignored).
pub fn is_research_weights(license: Option<&str>) -> bool {
    match license {
        Some(text) if !text.is_empty() => {
            let lower = text.to_lowercase();
            RESEARCH_MARKERS.iter().any(|m| lower.contains(m))
        }
        _ => false,
    }
}

impl StemsSource {
    /// A split made on this computer, whichever runtime ran it.
    pub fn is_local_split(&self) -> bool {
        self.provider.as_deref().is_some_and(|p| LOCAL_PROVIDERS.contains(&p))
    }

    /// Stems brought in from outside (a DAW, third-party tool, or folder import rather than Suno or local ML).
    pub fn is_external_split(&self) -> bool {
        matches!(self.provider.as_deref(), Some("external") | Some("import"))
    }

    pub fn license_tier(&self) -> LicenseTier {
        classify_license_with_context(
            self.license_tier.as_deref(),
            self.weights_license.as_deref(),
            self.model.as_deref(),
            self.provider.as_deref(),
            self.commercial_safe,
            self.tool.as_deref(),
            self.runner_id.as_deref(),
            self.terms_url.as_deref(),
        )
    }

    /// Its weights require review before commercial release (`dataset_notice` or `author_restricted`).
    pub fn is_research_weights(&self) -> bool {
        self.license_tier().requires_review()
    }
}

/// The stems a local split replaced, kept in stems/.backup (`stems-restore` puts them back).
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct StemsBackup {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub part_count: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weights_license: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub license_tier: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl StemsBackup {
    pub fn license_tier(&self) -> LicenseTier {
        classify_license(
            self.license_tier.as_deref(),
            self.weights_license.as_deref(),
            None,
            self.provider.as_deref(),
            None,
        )
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StemPiece {
    pub start: f64,
    pub end: f64,
    #[serde(deserialize_with = "int")]
    pub lag: i64,
    #[serde(flatten)]
    pub extra: Extra,
}

/// One instrument's copy of the song, lined up and level-matched with the original.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct StemPart {
    pub part: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stale: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub present: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub silent: Option<bool>,
    /// Its loudness follows the song well enough to fix on (song-wide `mag_r`); else listen only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fix: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mag_r: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gain: Option<f64>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub lag: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pieces: Option<Vec<StemPiece>>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub take: Option<i64>,
    /// A note on it can be moved (음정/박자): a local stem that adds up to the original.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pitch_ok: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl StemPart {
    /// It has audio the app can play.
    pub fn is_present(&self) -> bool {
        self.file.is_some() && self.stale != Some(true) && self.present != Some(false)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StemsFile {
    /// When the engine wrote it: a new import may reuse the same file names with new sound.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub generation: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_sha256: Option<String>,
    pub parts: Vec<StemPart>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub leftover_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<StemsSource>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub schema_version: Option<i64>,
    /// The set kept in stems/.backup when a local split replaced Suno stems or a larger split.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backup: Option<StemsBackup>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl StemsFile {
    /// The parts that have audio, in the engine's order.
    pub fn present(&self) -> Vec<&StemPart> {
        self.parts.iter().filter(|p| p.is_present()).collect()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MelodyNote {
    pub s: f64,
    pub e: f64,
    #[serde(deserialize_with = "int")]
    pub pitch: i64,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub vel: Option<i64>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub cents: Option<i64>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MelodyTrack {
    pub part: String,
    pub name: String,
    /// "suno": Suno's MIDI transcription of the stem; "pitch": measured from the stem's sound
    pub source: String,
    /// How the notes were found: "yin", "swift-f0", "basic-pitch", … (none in older files)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub algorithm: Option<String>,
    pub notes: Vec<MelodyNote>,
    /// The sung pitch every `hop` seconds (MIDI, fractional), none where there is no clear pitch. Vocals only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contour: Option<Vec<Option<f64>>>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl MelodyTrack {
    pub const NAMES: [&'static str; 12] = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"];

    /// The pitch range worth showing: almost every note, plus a little room.
    pub fn range(&self) -> (i64, i64) {
        let mut ps: Vec<i64> = self.notes.iter().map(|n| n.pitch).collect();
        if ps.is_empty() {
            return (57, 72);
        }
        ps.sort_unstable();
        let at = |q: f64| ps[((ps.len() - 1) as f64 * q) as usize];
        let (lo, hi) = (at(0.02), at(0.98));
        (lo - 1, (lo + 12).max(hi + 1))
    }

    /// "C4" for 60. Swift's `/` truncates toward zero, so a note below 0 is named as Swift names it.
    pub fn note_name(pitch: i64) -> String {
        format!("{}{}", Self::NAMES[pitch.rem_euclid(12) as usize], pitch / 12 - 1)
    }
}

/// 음표 (melody.json): per stem part, its notes in song time, for the piano roll. View only.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MelodyFile {
    pub hop: f64,
    pub tracks: Vec<MelodyTrack>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl MelodyFile {
    pub fn track(&self, part: &str) -> Option<&MelodyTrack> {
        self.tracks.iter().find(|t| t.part == part)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TempoKey {
    /// pitch class, 0 = C
    #[serde(deserialize_with = "int")]
    pub root: i64,
    /// "major" | "minor"
    pub mode: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confidence: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TempoBar {
    /// 1-based
    #[serde(deserialize_with = "int")]
    pub bar: i64,
    pub start: f64,
    pub end: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bpm: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// 박자·마디 (tempo.json): beats, downbeats, bars and key on the original song's clock. View only.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct TempoFile {
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub schema_version: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub algorithm: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bpm: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub time_signature: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<TempoKey>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub beats: Option<Vec<f64>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub downbeats: Option<Vec<f64>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bars: Option<Vec<TempoBar>>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn track(pitches: &[i64]) -> MelodyTrack {
        let notes: Vec<_> = pitches.iter().map(|p| json!({"s": 0.0, "e": 1.0, "pitch": p})).collect();
        serde_json::from_value(json!({"part": "vocals", "name": "보컬", "source": "pitch", "notes": notes})).unwrap()
    }

    #[test]
    fn the_shown_range_leaves_out_stray_notes() {
        assert_eq!(track(&[]).range(), (57, 72));
        assert_eq!(track(&[60]).range(), (59, 72));
        assert_eq!(track(&[60, 62, 80]).range(), (59, 72));          // the top 2 % is cut: 62 stands for the top
        let mut many: Vec<i64> = (0..100).map(|i| 50 + i % 20).collect();
        many.push(120);
        assert_eq!(track(&many).range(), (49, 70));
    }

    #[test]
    fn notes_are_named_as_the_mac_names_them() {
        assert_eq!(MelodyTrack::note_name(60), "C4");
        assert_eq!(MelodyTrack::note_name(69), "A4");
        assert_eq!(MelodyTrack::note_name(61), "C#4");
        assert_eq!(MelodyTrack::note_name(0), "C-1");
        assert_eq!(MelodyTrack::note_name(127), "G9");
    }

    #[test]
    fn a_stem_is_present_when_it_can_be_played() {
        let f: StemsFile = serde_json::from_value(json!({"parts": [
            {"part": "vocals", "name": "보컬", "file": "stems/v.wav", "lag": 3.0},
            {"part": "bass", "name": "베이스", "file": "stems/b.wav", "stale": true},
            {"part": "drums", "name": "드럼"},
            {"part": "fx", "name": "효과음", "file": "stems/f.wav", "present": false}]})).unwrap();
        assert_eq!(f.present().iter().map(|p| p.part.as_str()).collect::<Vec<_>>(), ["vocals"]);
        assert_eq!(f.parts[0].lag, Some(3));
        assert!(serde_json::from_value::<StemsFile>(json!({"source": {}})).is_err());
        assert!(serde_json::from_value::<MelodyFile>(json!({"tracks": []})).is_err());   // `hop` is required on the Mac
    }

    #[test]
    fn a_local_split_says_how_it_ran_and_what_it_kept() {
        let raw = json!({"parts": [], "source": {"provider": "local-onnx", "weights_license": "MIT",
            "execution_provider": "CPUExecutionProvider", "cpu_fallback": true,
            "quality": "precise", "num_overlap": 4.0, "resampler": "ffmpeg-swr", "future": 1},
            "backup": {"provider": "suno", "mode": "twelve", "part_count": 12, "at": "2026-12-14T10:00:00.000+09:00"}});
        let f: StemsFile = serde_json::from_value(raw.clone()).unwrap();
        let source = f.source.as_ref().unwrap();
        assert_eq!(source.quality.as_deref(), Some("precise"));
        assert_eq!((source.num_overlap, source.shifts), (Some(4), None));
        assert_eq!(source.resampler.as_deref(), Some("ffmpeg-swr"));
        assert_eq!((source.execution_provider.as_deref(), source.cpu_fallback), (Some("CPUExecutionProvider"), Some(true)));
        assert!(!source.extra.contains_key("execution_provider") && !source.extra.contains_key("cpu_fallback"));
        assert!(source.is_local_split() && !source.is_research_weights());
        let backup = f.backup.as_ref().unwrap();
        assert_eq!((backup.provider.as_deref(), backup.part_count), (Some("suno"), Some(12)));
        let mut back = serde_json::to_value(&f).unwrap();
        back["source"]["num_overlap"] = json!(4.0);
        assert_eq!(back, raw);                                             // nothing lost, unknown fields kept
        let none: StemsFile = serde_json::from_value(json!({"parts": []})).unwrap();
        assert!(none.backup.is_none());
        // MLX: no ONNX graph ran; and a split made before the fields were written
        let mlx: StemsSource = serde_json::from_value(json!({"provider": "local-mlx", "execution_provider": null, "cpu_fallback": false})).unwrap();
        assert_eq!((mlx.execution_provider, mlx.cpu_fallback), (None, Some(false)));
        let old: StemsSource = serde_json::from_value(json!({"provider": "local-onnx"})).unwrap();
        assert_eq!((old.execution_provider, old.cpu_fallback), (None, None));
        assert_eq!(serde_json::to_value(&none).unwrap(), json!({"parts": []}));
    }

    #[test]
    fn local_and_research_are_read_as_the_mac_reads_them() {
        let source = |provider: &str, license: &str| StemsSource {
            provider: Some(provider.into()),
            weights_license: if license.is_empty() { None } else { Some(license.into()) },
            ..Default::default()
        };
        assert!(source("local-mlx", "").is_local_split() && source("local-onnx", "").is_local_split());
        assert!(!source("suno", "").is_local_split() && !source("aftertake-beat", "").is_local_split());
        assert!(!StemsSource::default().is_local_split());
        for license in ["Research / MUSDB18 (#327)", "musdb18", "MoisesDB", "RESEARCH only", "CC-BY-NC-SA-4.0", "Non-Commercial"] {
            assert!(source("local-mlx", license).is_research_weights(), "{license}");
        }
        for license in ["", "MIT", "MIT (KimberleyJSN)", "Apache-2.0"] {
            assert!(!source("local-mlx", license).is_research_weights(), "{license}");
        }
        assert_eq!(classify_license(None, Some("MIT"), Some("kim-melband-roformer"), Some("local-mlx"), Some(true)), LicenseTier::DatasetNotice);
        assert_eq!(classify_license(None, None, Some("htdemucs"), Some("local-mlx"), None), LicenseTier::AuthorRestricted);
        assert_eq!(classify_license(None, None, None, Some("aftertake-beat"), None), LicenseTier::Cleared);
        assert_eq!(classify_license(None, Some("author_restricted / MUSDB18"), None, Some("aftertake-beat"), None), LicenseTier::AuthorRestricted);
        assert_eq!(classify_license(None, Some("MUSDB18-HQ"), None, Some("aftertake-beat"), None), LicenseTier::DatasetNotice);
        assert_eq!(classify_license(None, None, None, Some("external"), Some(true)), LicenseTier::Cleared);
        assert_eq!(classify_license(None, None, None, Some("external"), None), LicenseTier::Unverified);
        assert_eq!(
            classify_license_with_context(None, None, Some("deformer_m"), Some("external"), Some(true), None, None, None),
            LicenseTier::AuthorRestricted
        );
        assert_eq!(
            classify_license_with_context(None, None, None, Some("external"), Some(true), Some("DeFormer CLI (비상업·연구용)"), None, None),
            LicenseTier::AuthorRestricted
        );
        assert_eq!(
            classify_license_with_context(None, None, None, Some("external"), Some(true), None, Some("deformer-cli"), None),
            LicenseTier::AuthorRestricted
        );
        assert_eq!(
            classify_license_with_context(None, None, None, Some("external"), Some(true), None, None, Some("https://huggingface.co/facebook/DeFormer")),
            LicenseTier::AuthorRestricted
        );
        assert_eq!(
            classify_license_with_context(None, Some("CC BY-NC 4.0"), None, Some("external"), Some(true), None, None, None),
            LicenseTier::AuthorRestricted
        );
        let deformer_src = StemsSource {
            provider: Some("external".to_string()),
            commercial_safe: Some(true),
            tool: Some("DeFormer CLI".to_string()),
            terms_url: Some("https://huggingface.co/facebook/DeFormer".to_string()),
            ..Default::default()
        };
        assert_eq!(deformer_src.license_tier(), LicenseTier::AuthorRestricted);
        assert!(deformer_src.is_research_weights());
    }

    #[test]
    fn managed_runner_ids_stay_author_restricted_when_renamed() {
        for rid in [
            "demucs-cli", "managed-demucs-cli", "managed-demucs-cli-2",
            "system-demucs-cli", "system-deformer-m",
            "managed-deformer-m", "managed-deformer-s",
        ] {
            assert_eq!(
                classify_license_with_context(None, None, None, Some("external"), Some(true), Some("My Splitter"), Some(rid), None),
                LicenseTier::AuthorRestricted,
                "{rid}"
            );
        }
        assert_eq!(
            classify_license_with_context(None, None, None, Some("external"), Some(true), Some("My Splitter"), Some("my-splitter"), None),
            LicenseTier::Cleared
        );
    }
}
