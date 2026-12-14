//! app.json and session.json, both the app's.

use serde::{Deserialize, Serialize};

use super::lenient::{int, int32};
use super::master::MasterSettings;
use super::song::ChainCard;
use super::{Extra, SCHEMA_VERSION};

/// app.json: what the app remembers about a song that is not a mark.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppSettingsFile {
    #[serde(deserialize_with = "int")]
    pub schema_version: i64,
    /// Return link for a Beat created from this Song. The engine owns the original project metadata.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub linked_beat: Option<String>,
    /// seconds the whole lyric is pulled or pushed
    pub lyrics_offset: f64,
    /// Suggestions (비슷한 곳) the user said are not the same sound.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dismissed_suggestions: Option<Vec<String>>,
    /// 곡 점검 findings the user said are not a problem.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dismissed_findings: Option<Vec<String>>,
    /// Fixed versions the user put away (보관): they keep their numbers and still play.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived_candidates: Option<Vec<String>>,
    /// 완성본 settings.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub master: Option<MasterSettings>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl Default for AppSettingsFile {
    fn default() -> Self {
        AppSettingsFile {
            schema_version: SCHEMA_VERSION,
            linked_beat: None,
            lyrics_offset: 0.0,
            dismissed_suggestions: None,
            dismissed_findings: None,
            archived_candidates: None,
            master: None,
            extra: Extra::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SessionRange {
    pub start: f64,
    pub end: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmin: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmax: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// session.json: what the app is doing right now, for an AI to read (get_selection).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SessionFile {
    #[serde(deserialize_with = "int")]
    pub schema_version: i64,
    #[serde(deserialize_with = "int32")]
    pub pid: i32,
    pub playhead: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selection: Option<SessionRange>,
    /// "original", a candidate id, "master", or "codec:<preset>"
    pub active_source: String,
    /// the fix's name (no number: fix numbers count per marker), 원본, 완성본, …
    pub active_label: String,
    /// true: hearing a difference (original − candidate, or 완성본 − codec version)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub residual: Option<bool>,
    #[serde(rename = "loop")]
    pub looping: bool,
    /// The marker open in the app (none: none); a bare "3번 수정본" means its fix 3.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub open_mark: Option<String>,
    /// True while this project is open in this app; false once the app switched to another or quit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub open: Option<bool>,
    /// What this app build takes from the engine: "ai_marks", "numbers".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caps: Option<Vec<String>>,
    /// The stems heard alone (솔로) and left out (뮤트) now, sorted; none when none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub solo_stems: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub muted_stems: Option<Vec<String>>,
    /// The open marker's cards as they stand (its defaults when untouched); none with no marker open.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub open_mark_chain: Option<Vec<ChainCard>>,
    pub updated: String,
    #[serde(flatten)]
    pub extra: Extra,
}

impl SessionFile {
    /// What this build takes from the engine (the Mac app writes the same two).
    pub const CAPS: [&'static str; 2] = ["ai_marks", "numbers"];
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn app_json_needs_what_the_mac_needs() {
        let ok: AppSettingsFile = serde_json::from_value(json!({"schema_version": 1.0, "lyrics_offset": 0,
                                                                "handled_proposals": {"p1": "applied"}})).unwrap();
        assert_eq!(ok.schema_version, 1);
        assert_eq!(ok.extra["handled_proposals"], json!({"p1": "applied"}));   // a beat's receipts ride along
        assert!(serde_json::from_value::<AppSettingsFile>(json!({"schema_version": 1})).is_err());
        assert!(serde_json::from_value::<AppSettingsFile>(json!({"lyrics_offset": 0})).is_err());
    }

    #[test]
    fn the_session_says_loop_on_disk() {
        let s: SessionFile = serde_json::from_value(json!({"schema_version": 1, "pid": 77, "playhead": 1.5,
            "active_source": "original", "active_label": "원본", "loop": true, "updated": "u", "host": "windows"})).unwrap();
        assert!(s.looping);
        let back = serde_json::to_value(&s).unwrap();
        assert_eq!((back["loop"].clone(), back["host"].clone()), (json!(true), json!("windows")));
        assert!(back.get("looping").is_none());
    }
}
