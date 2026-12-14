//! A beat project's files, as far as Part 1 goes.
//!
//! `project.json` of a beat is typed here. `beat.json` (the Mac app's `BeatDocument`, 1,100 lines of music:
//! tracks, sections, patterns, mixer, automation, audio clips) is **not** ported yet: the beat screens are a
//! later stage. Until then the document is carried whole ([`BeatDocumentRaw`]): read, checked for a newer
//! contract, and written back without touching a field, so nothing the Mac wrote is lost on Windows.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::lenient::{int, opt_int};
use super::{schema_version_of, Extra};

/// A beat's project.json: `{schema_version, kind: "beat", title, slug, sample_rate: 48000, channels: 2, created}`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BeatProjectMeta {
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub schema_version: Option<i64>,
    pub kind: String,
    pub title: String,
    pub slug: String,
    #[serde(deserialize_with = "int")]
    pub sample_rate: i64,
    #[serde(deserialize_with = "int")]
    pub channels: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// beat.json, carried as it is. `schema_version`, `tempo` and `updated` can be looked at; the rest is opaque.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct BeatDocumentRaw(pub Value);

impl BeatDocumentRaw {
    pub fn schema_version(&self) -> Option<i64> {
        schema_version_of(&self.0)
    }

    pub fn tempo(&self) -> Option<f64> {
        self.0.get("tempo").and_then(Value::as_f64)
    }

    pub fn updated(&self) -> Option<&str> {
        self.0.get("updated").and_then(Value::as_str)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_beat_document_goes_through_untouched() {
        let doc = json!({"schema_version": 1.0, "tempo": 96, "swing": 0.57, "tracks": [{"id": "kick", "gain_db": 0.0}],
                         "sections": [{"pattern": {"hits": {"hat": [{"step": 0, "vel": 0.7}]}}}], "updated": "2026-12-01T20:15:00.000+09:00"});
        let raw: BeatDocumentRaw = serde_json::from_value(doc.clone()).unwrap();
        assert_eq!((raw.schema_version(), raw.tempo(), raw.updated()), (Some(1), Some(96.0), Some("2026-12-01T20:15:00.000+09:00")));
        assert_eq!(serde_json::to_value(&raw).unwrap(), doc);
    }
}
