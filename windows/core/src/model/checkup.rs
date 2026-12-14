//! checkup.json (the engine's): 곡 전체 점검. A finding is a suggestion; accepting it makes a mark.

use std::collections::BTreeMap;
use std::fmt;

use serde::de::{self, Deserializer, Visitor};
use serde::{Deserialize, Serialize, Serializer};

use super::lenient::{int, opt_int};
use super::song::{swift_round, ChainCard, MarkKind};
use super::Extra;

/// One argument of a finding's words: a text, a number, or nothing (the engine wrote null).
#[derive(Debug, Clone, PartialEq)]
pub enum FindingArg {
    Text(String),
    Number(f64),
    None,
}

impl Serialize for FindingArg {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            FindingArg::Text(t) => s.serialize_str(t),
            // a whole number goes back as an integer, as the engine wrote it
            FindingArg::Number(n) => match super::lenient::whole(*n) {
                Some(i) => s.serialize_i64(i),
                None => s.serialize_f64(*n),
            },
            FindingArg::None => s.serialize_none(),
        }
    }
}

impl<'de> Deserialize<'de> for FindingArg {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = FindingArg;
            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("a text, a number or null")
            }
            fn visit_unit<E: de::Error>(self) -> Result<FindingArg, E> {
                Ok(FindingArg::None)
            }
            fn visit_none<E: de::Error>(self) -> Result<FindingArg, E> {
                Ok(FindingArg::None)
            }
            fn visit_i64<E: de::Error>(self, v: i64) -> Result<FindingArg, E> {
                Ok(FindingArg::Number(v as f64))
            }
            fn visit_u64<E: de::Error>(self, v: u64) -> Result<FindingArg, E> {
                Ok(FindingArg::Number(v as f64))
            }
            fn visit_f64<E: de::Error>(self, v: f64) -> Result<FindingArg, E> {
                Ok(FindingArg::Number(v))
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<FindingArg, E> {
                Ok(FindingArg::Text(v.to_string()))
            }
        }
        d.deserialize_any(V)
    }
}

/// A finding's title and detail as a key and arguments, so the app can say them in its language.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FindingMsg {
    pub key: String,
    pub args: BTreeMap<String, FindingArg>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl FindingMsg {
    pub fn new(key: &str) -> Self {
        FindingMsg { key: key.to_string(), args: BTreeMap::new(), extra: Extra::new() }
    }

    pub fn text(&self, k: &str) -> Option<&str> {
        match self.args.get(k) {
            Some(FindingArg::Text(s)) => Some(s),
            _ => None,
        }
    }

    /// The number, 0 when it is not one.
    pub fn number(&self, k: &str) -> f64 {
        match self.args.get(k) {
            Some(FindingArg::Number(d)) => *d,
            _ => 0.0,
        }
    }

    pub fn int(&self, k: &str) -> i64 {
        swift_round(self.number(k))
    }

    /// A number with `digits` decimals, as text (so every language shows it the same way).
    pub fn fixed(&self, k: &str, digits: usize) -> String {
        format!("{:.*}", digits, self.number(k))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Finding {
    pub id: String,
    pub check: String,
    /// "place" (has start/end) or "song" (a note about the whole song)
    pub scope: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmin: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmax: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub score: Option<f64>,
    pub kind: MarkKind,
    pub title: String,
    pub detail: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chain: Option<Vec<ChainCard>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub msg: Option<FindingMsg>,
    /// 음정: the note sung off its pitch (MIDI number) and its part.
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub pitch: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pitch_part: Option<String>,
    /// What an accepted mark keeps (a pitch finding on a local stem keeps only ["timing"]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep: Option<Vec<String>>,
    /// 음정 measured from the mix (no vocal stem to measure): a guess, with no card to fix it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_mix: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl Finding {
    pub fn is_place(&self) -> bool {
        self.scope != "song" && self.start.is_some() && self.end.is_some()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CheckupCheck {
    pub check: String,
    pub name: String,
    #[serde(deserialize_with = "int")]
    pub found: i64,
    pub ran: bool,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CheckupFile {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub algorithm: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    pub checks: Vec<CheckupCheck>,
    pub findings: Vec<Finding>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn an_argument_is_a_text_a_number_or_nothing() {
        let m: FindingMsg = serde_json::from_value(json!({"key": "pitch.low", "args": {"word": null, "note": "G3",
                                                                                      "cents": 64, "khz": 2.45}})).unwrap();
        assert_eq!((m.text("note"), m.text("word"), m.text("cents")), (Some("G3"), None, None));
        assert_eq!((m.int("cents"), m.number("note"), m.fixed("khz", 1), m.fixed("gone", 1)), (64, 0.0, "2.5".into(), "0.0".into()));
        assert_eq!(serde_json::to_value(&m).unwrap(), json!({"key": "pitch.low", "args": {"word": null, "note": "G3",
                                                                                         "cents": 64, "khz": 2.45}}));
        // the Mac refuses a finding whose argument is anything else, and one without `args`
        assert!(serde_json::from_value::<FindingMsg>(json!({"key": "k", "args": {"a": true}})).is_err());
        assert!(serde_json::from_value::<FindingMsg>(json!({"key": "k", "args": {"a": [1]}})).is_err());
        assert!(serde_json::from_value::<FindingMsg>(json!({"key": "k"})).is_err());
    }

    #[test]
    fn a_finding_about_the_whole_song_is_no_place() {
        let base = json!({"id": "a", "check": "top", "scope": "song", "kind": "other", "title": "t", "detail": "d",
                          "start": 1.0, "end": 2.0});
        let mut f: Finding = serde_json::from_value(base).unwrap();
        assert!(!f.is_place());
        f.scope = "place".into();
        assert!(f.is_place());
        f.end = None;
        assert!(!f.is_place());
    }
}
