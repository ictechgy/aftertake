//! 완성본: its settings (app.json `master`), master.json and codec.json (both the engine's).

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

use super::lenient::{int, int_vec, opt_int};
use super::Extra;

/// How the 완성본 is made after the chosen fixes are in (app.json `master`; the engine fills the same
/// defaults). A missing key keeps its default; `loudness_mode` and `lra` are read leniently.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct MasterSettings {
    /// afftdn nr=18 nf=-40 on the whole song
    pub denoise: bool,
    /// a high shelf, 7.5 kHz -4.5 dB
    pub soften: bool,
    /// dynamic vocal glare, HF Side fizz and slew polish
    pub polish: bool,
    /// plain gain to `target` LUFS, stopped by `ceiling` dBTP (no limiter)
    pub loudness: bool,
    pub target: f64,
    pub ceiling: f64,
    /// "gain" | "true_peak_limit" | "loudnorm_dynamic". A string, not an enum: one value this build does not
    /// know must not fail app.json (which would wipe its other settings on the next save).
    pub loudness_mode: String,
    /// loudnorm_dynamic's loudness range target, LU (1...20)
    pub lra: f64,
    #[serde(flatten)]
    pub extra: Extra,
}

impl Default for MasterSettings {
    fn default() -> Self {
        MasterSettings {
            denoise: false,
            soften: false,
            polish: false,
            loudness: true,
            target: -14.0,
            ceiling: -1.0,
            loudness_mode: "gain".to_string(),
            lra: 11.0,
            extra: Extra::new(),
        }
    }
}

impl MasterSettings {
    pub const LOUDNESS_MODES: [&'static str; 3] = ["gain", "true_peak_limit", "loudnorm_dynamic"];

    /// The settings as the engine uses them (master.py `_settings`): an unknown mode is "gain"; target,
    /// ceiling and LRA kept in range (LRA to 0.1 LU). Two settings that make the same 완성본 compare equal
    /// this way.
    pub fn normalized(&self) -> MasterSettings {
        let mut s = self.clone();
        if !Self::LOUDNESS_MODES.contains(&s.loudness_mode.as_str()) {
            s.loudness_mode = "gain".to_string();
        }
        s.target = if s.target.is_finite() { s.target.clamp(-30.0, -6.0) } else { -14.0 };
        s.ceiling = if s.ceiling.is_finite() { s.ceiling.clamp(-6.0, 0.0) } else { -1.0 };
        s.lra = if s.lra.is_finite() { (s.lra.clamp(1.0, 20.0) * 10.0).round() / 10.0 } else { 11.0 };
        s
    }
}

impl<'de> Deserialize<'de> for MasterSettings {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(default)]
            denoise: Option<bool>,
            #[serde(default)]
            soften: Option<bool>,
            #[serde(default)]
            polish: Option<bool>,
            #[serde(default)]
            loudness: Option<bool>,
            #[serde(default)]
            target: Option<f64>,
            #[serde(default)]
            ceiling: Option<f64>,
            #[serde(default)]
            loudness_mode: Option<Value>,
            #[serde(default)]
            lra: Option<Value>,
            #[serde(flatten)]
            extra: Extra,
        }
        let r = Raw::deserialize(d)?;
        let base = MasterSettings::default();
        let lra = match &r.lra {
            Some(Value::Number(n)) => n.as_f64(),
            Some(Value::String(s)) => s.trim().parse::<f64>().ok(),
            _ => None,
        };
        Ok(MasterSettings {
            denoise: r.denoise.unwrap_or(base.denoise),
            soften: r.soften.unwrap_or(base.soften),
            polish: r.polish.unwrap_or(base.polish),
            loudness: r.loudness.unwrap_or(base.loudness),
            target: r.target.unwrap_or(base.target),
            ceiling: r.ceiling.unwrap_or(base.ceiling),
            loudness_mode: match r.loudness_mode {
                Some(Value::String(s)) => s,
                _ => base.loudness_mode,
            },
            lra: lra.filter(|v| v.is_finite()).map(|v| v.clamp(1.0, 20.0)).unwrap_or(base.lra),
            extra: r.extra,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MasterFix {
    pub mark_id: String,
    pub candidate_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MasterBase {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MasterInputs {
    pub fixes: Vec<MasterFix>,
    /// every candidate the chosen ones were built on (their audio is what each change is measured from)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bases: Option<Vec<MasterBase>>,
    pub settings: MasterSettings,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_sha256: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct MasterLevel {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub i: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tp: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PeakMoment {
    pub at: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tp: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MasterLoudness {
    pub on: bool,
    pub target: f64,
    pub ceiling: f64,
    pub before: MasterLevel,
    pub gain_db: f64,
    pub after: MasterLevel,
    pub stopped_by_peak: bool,
    /// the mode asked for, the one used (a dynamic pass that could not run falls back), and whether the
    /// target was reached; loudness range before and after, LU
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effective_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_met: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lra_before: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lra_after: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_gr_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_gr_time_s: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gr_peaks: Option<Vec<PeakMoment>>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct MasterDiagnostics {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub true_peak_4x_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peak_time_s: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub crest_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plr_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub low_corr: Option<f64>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub clip_runs: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dc_offset_db: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// `marks` are marker numbers (1-based, as the list shows them), not ids.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MasterWarning {
    pub key: String,
    #[serde(deserialize_with = "int_vec")]
    pub marks: Vec<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<Vec<f64>>,
    #[serde(flatten)]
    pub extra: Extra,
}

use crate::model::stems::{classify_license, LicenseTier};

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct StemProvenance {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weights_license: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub license_tier: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commercial_safe: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub used_stems: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub used_in_master: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl StemProvenance {
    pub fn license_tier(&self) -> LicenseTier {
        classify_license(
            self.license_tier.as_deref(),
            self.weights_license.as_deref(),
            self.model.as_deref(),
            self.provider.as_deref(),
            self.commercial_safe,
        )
    }
}

/// master.json, written by the engine: the 완성본 and what went into it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MasterFile {
    pub file: String,
    pub created: String,
    pub duration: f64,
    pub inputs: MasterInputs,
    pub changed: Vec<Vec<f64>>,
    pub loudness: MasterLoudness,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stem_provenance: Option<StemProvenance>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diagnostics: Option<MasterDiagnostics>,
    pub warnings: Vec<MasterWarning>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// Samples past full scale in a decode (a 16-bit decode clips them), the places they make, and the first 20
/// of those, [start, end) seconds.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CodecOvers {
    #[serde(deserialize_with = "int")]
    pub samples: i64,
    #[serde(deserialize_with = "int")]
    pub count: i64,
    pub places: Vec<Vec<f64>>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CodecTried {
    pub encoder: String,
    pub why: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CodecSkipped {
    pub preset: String,
    pub why: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CodecVersion {
    pub preset: String,
    pub service: String,
    pub codec: String,
    #[serde(deserialize_with = "int")]
    pub kbps: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub encoder: Option<String>,
    pub file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peak_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tp: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub i: Option<f64>,
    pub overs: CodecOvers,
    /// encoders that failed before the one that made it
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tried: Option<Vec<CodecTried>>,
    /// dB between the 완성본's ceiling and this decode's true peak (negative: the decode goes past it)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peak_margin: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peak_time_s: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tp_peaks: Option<Vec<PeakMoment>>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct CodecPreviousSummary {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub master_file: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ceiling: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub master_i: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub master_tp: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worst_tp: Option<f64>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub over_ceiling_count: Option<i64>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub overs_samples: Option<i64>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// 코덱 미리듣기 (codec.json, written by the engine): the 완성본 through the codecs streaming services use,
/// decoded back on the song's clock (`codec-<preset>-<id>.f32`, headerless interleaved float), with the peaks
/// each decode reaches.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CodecFile {
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub recipe: Option<i64>,
    pub created: String,
    /// the 완성본 file it was made from: another one there now means it is out of date
    pub master_file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub master_tp: Option<f64>,
    /// each version's file: raw interleaved float32 at this rate and channel count
    pub sample_rate: f64,
    #[serde(deserialize_with = "int")]
    pub channels: i64,
    pub versions: Vec<CodecVersion>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skipped: Option<Vec<CodecSkipped>>,
    /// a lower ceiling that keeps every decode under full scale (none: the ceiling there is fine)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggested_ceiling: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_summary: Option<CodecPreviousSummary>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl CodecFile {
    /// The engine's recipe (codec.py `RECIPE`, kept in step in Swift as `currentRecipe`): another one is an
    /// older way of making it.
    pub const CURRENT_RECIPE: i64 = 3;

    pub fn is_current(&self) -> bool {
        self.recipe == Some(Self::CURRENT_RECIPE)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn settings(v: Value) -> MasterSettings {
        serde_json::from_value(v).unwrap()
    }

    #[test]
    fn missing_settings_keep_the_engines_defaults() {
        let s = settings(json!({}));
        assert_eq!(s, MasterSettings::default());
        assert_eq!(serde_json::to_value(&s).unwrap(), json!({"denoise": false, "soften": false, "polish": false,
            "loudness": true, "target": -14.0, "ceiling": -1.0, "loudness_mode": "gain", "lra": 11.0}));
    }

    #[test]
    fn the_mode_and_the_range_are_read_leniently() {
        let s = settings(json!({"loudness_mode": 7, "lra": " 9.5 ", "soften": true, "future": {"x": 1}}));
        assert_eq!((s.loudness_mode.as_str(), s.lra, s.soften), ("gain", 9.5, true));
        assert_eq!(s.extra["future"], json!({"x": 1}));
        assert_eq!(settings(json!({"lra": 99})).lra, 20.0);
        assert_eq!(settings(json!({"lra": 0.2})).lra, 1.0);
        assert_eq!(settings(json!({"lra": "wide"})).lra, 11.0);
        assert_eq!(settings(json!({"lra": [9]})).lra, 11.0);
        // a mode this build has not heard of is kept as it is written (and treated as "gain" when used)
        let odd = settings(json!({"loudness_mode": "tape"}));
        assert_eq!(odd.loudness_mode, "tape");
        assert_eq!(odd.normalized().loudness_mode, "gain");
        // the switches and the two levels are not lenient: the Mac refuses the file there
        for bad in [json!({"denoise": "yes"}), json!({"target": "-14"}), json!({"ceiling": true})] {
            assert!(serde_json::from_value::<MasterSettings>(bad.clone()).is_err(), "{bad}");
        }
    }

    #[test]
    fn settings_are_normalized_as_the_engine_uses_them() {
        let mut s = MasterSettings::default();
        (s.target, s.ceiling, s.lra) = (-40.0, 3.0, 9.55);
        let n = s.normalized();
        assert_eq!((n.target, n.ceiling, n.lra), (-30.0, 0.0, 9.6));
        (s.target, s.ceiling, s.lra) = (f64::NAN, f64::INFINITY, f64::NAN);
        let n = s.normalized();
        assert_eq!((n.target, n.ceiling, n.lra), (-14.0, -1.0, 11.0));
        s.lra = 9.25;                                    // 92.5 rounds away from zero, as in Swift and the engine
        assert_eq!(s.normalized().lra, 9.3);
    }

    #[test]
    fn the_codec_recipe_is_the_engines() {
        // engine/src/aftertake_engine/codec.py RECIPE, read from the source so the two cannot drift apart
        let src = std::fs::read_to_string(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../engine/src/aftertake_engine/codec.py")).unwrap();
        let line = src.lines().find(|l| l.starts_with("RECIPE = ")).expect("RECIPE in codec.py");
        let recipe: i64 = line["RECIPE = ".len()..].split_whitespace().next().unwrap().parse().unwrap();
        assert_eq!(recipe, CodecFile::CURRENT_RECIPE);
    }
}
