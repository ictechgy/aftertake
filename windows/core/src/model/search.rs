//! suggestions.json (비슷한 곳) and donors.json (다른 반복), both the engine's.

use serde::{Deserialize, Serialize};

use super::lenient::opt_int;
use super::Extra;

/// A place the engine found that sounds like a mark. Not a mark until the user accepts it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Suggestion {
    pub id: String,
    pub start: f64,
    pub end: f64,
    pub score: f64,
    #[serde(flatten)]
    pub extra: Extra,
}

/// One search, from one mark. `template` is the stretch of sound the engine actually used. A tone search
/// ("tone-v1") found where the same `tone_hz` stands out.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SimilarSearch {
    pub mark_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark: Option<Vec<f64>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub algorithm: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub template: Option<Vec<f64>>,
    pub suggestions: Vec<Suggestion>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tone_hz: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub band: Option<Vec<f64>>,
    /// A CLAP semantic search's text (what was described), as the engine normalized it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl SimilarSearch {
    pub fn is_tone(&self) -> bool {
        self.algorithm.as_deref() == Some("tone-v1") && self.tone_hz.is_some()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SuggestionsFile {
    pub searches: Vec<SimilarSearch>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// Where the marked lyric line is sung again, lined up with the mark.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Donor {
    pub id: String,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub section: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    pub start: f64,
    pub end: f64,
    /// seconds from the mark to this repetition (what 기준으로 writes into the card)
    pub offset: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub score: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clean_db: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_db: Option<f64>,
    /// "key" another key, "level" another arrangement, "timing" timed differently, "same" may hold the same sound
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub flags: Option<Vec<String>>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl Donor {
    /// The engine picks a repetition by itself only unflagged and at least this well lined up (donors.MIN_SCORE).
    pub const MIN_AUTO_SCORE: f64 = 0.5;

    pub fn is_flagged(&self) -> bool {
        self.flags.as_ref().is_some_and(|f| !f.is_empty())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DonorSearch {
    pub mark_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark: Option<Vec<f64>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub band: Option<Vec<f64>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lyrics_offset: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub algorithm: Option<String>,
    pub donors: Vec<Donor>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DonorsFile {
    pub searches: Vec<DonorSearch>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_auto_pick_floor_is_the_engines() {
        let src = std::fs::read_to_string(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../engine/src/aftertake_engine/donors.py")).unwrap();
        let line = src.lines().find(|l| l.starts_with("MIN_SCORE = ")).expect("MIN_SCORE in donors.py");
        let v: f64 = line["MIN_SCORE = ".len()..].split_whitespace().next().unwrap().parse().unwrap();
        assert_eq!(v, Donor::MIN_AUTO_SCORE);
    }
}
