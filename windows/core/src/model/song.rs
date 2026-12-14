//! project.json, lyrics.json, marks.json, ai_marks.json and the processing cards.

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

use super::lenient::{int, lenient, lenient_f64, opt_int};
use super::{Extra, SCHEMA_VERSION};

fn schema_version() -> i64 {
    SCHEMA_VERSION
}

/// What kind of project a folder holds, read before anything else: a beat's project.json is not a
/// [`ProjectMeta`] (it has no `audio` and no `duration`).
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct ProjectKind {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
}

impl ProjectKind {
    /// A project without a `kind` is a song.
    pub fn is_beat(&self) -> bool {
        self.kind.as_deref() == Some("beat")
    }
}

/// Where a song came from: a folder, file or ZIP (`song_dir`), or a beat of this app (`beat`).
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct ProjectSource {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub song_dir: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub beat: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub imported_at: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// A song's project.json.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProjectMeta {
    pub title: String,
    pub slug: String,
    pub audio: String,
    #[serde(deserialize_with = "int")]
    pub sample_rate: i64,
    #[serde(deserialize_with = "int")]
    pub channels: i64,
    pub duration: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub linked_beat: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<ProjectSource>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub schema_version: Option<i64>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Word {
    pub w: String,
    pub s: f64,
    pub e: f64,
    pub est: bool,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LyricLine {
    pub text: String,
    pub start: f64,
    pub end: f64,
    pub words: Vec<Word>,
    /// "1절", "후렴", … from the song's [Verse 1] / [Chorus] tags
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub section: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LyricsFile {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    pub lines: Vec<LyricLine>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MarkKind {
    Noise,
    Beat,
    Melody,
    Ending,
    Other,
}

impl MarkKind {
    pub const ALL: [MarkKind; 5] = [MarkKind::Noise, MarkKind::Beat, MarkKind::Melody, MarkKind::Ending, MarkKind::Other];

    pub fn raw(self) -> &'static str {
        match self {
            MarkKind::Noise => "noise",
            MarkKind::Beat => "beat",
            MarkKind::Melody => "melody",
            MarkKind::Ending => "ending",
            MarkKind::Other => "other",
        }
    }

    pub fn from_raw(s: &str) -> Option<MarkKind> {
        Self::ALL.into_iter().find(|k| k.raw() == s)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MarkAmount {
    Soft,
    Normal,
    Hard,
}

impl MarkAmount {
    pub const ALL: [MarkAmount; 3] = [MarkAmount::Soft, MarkAmount::Normal, MarkAmount::Hard];

    pub fn raw(self) -> &'static str {
        match self {
            MarkAmount::Soft => "soft",
            MarkAmount::Normal => "normal",
            MarkAmount::Hard => "hard",
        }
    }

    pub fn from_raw(s: &str) -> Option<MarkAmount> {
        Self::ALL.into_iter().find(|k| k.raw() == s)
    }
}

/// The lyric word a mark sits on, so the mark can follow the word when the lyric timing changes.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Anchor {
    /// 1-based
    #[serde(deserialize_with = "int")]
    pub line: i64,
    /// 0-based within the line
    #[serde(deserialize_with = "int")]
    pub word: i64,
    pub text: String,
    pub word_start: f64,
    /// mark start - word start
    pub offset: f64,
    pub est: bool,
    #[serde(flatten)]
    pub extra: Extra,
}

/// A spot the user (or an AI, or the phone) marked. Times are seconds in audio.wav.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Mark {
    pub id: String,
    pub start: f64,
    pub end: f64,
    pub kind: MarkKind,
    pub note: String,
    pub amount: MarkAmount,
    pub keep: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub anchor: Option<Anchor>,
    /// "open" | "resolved"
    pub status: String,
    /// a candidate id, or "original" to keep the original
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chosen_candidate_id: Option<String>,
    pub created: String,
    pub updated: String,
    /// when the user pressed 고쳐 달라고 하기 (an AI reads these through get_requests)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub requested: Option<String>,
    /// the frequency band (Hz) the problem lives in
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmin: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmax: Option<f64>,
    /// the user's processing cards for this spot (none: not touched yet, the defaults apply)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chain: Option<Vec<ChainCard>>,
    /// fix only this instrument (a part in stems.json); none fixes the whole song
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stem: Option<String>,
    /// made by picking a note: that note (MIDI number) of that part
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub pitch: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pitch_part: Option<String>,
    /// 배음 제한: "partials" | "gaps". A string, not an enum: one unknown value must not fail the whole file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harmonics: Option<String>,
    /// who made it: "ai", "ios", or none for the desktop user's own
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl Mark {
    /// `start == end` is a point (a short sound like 「칙」).
    pub fn is_point(&self) -> bool {
        self.end - self.start < 0.0005
    }

    /// The band as (low, high) when both ends are there and in order.
    pub fn band(&self) -> Option<(f64, f64)> {
        match (self.fmin, self.fmax) {
            (Some(a), Some(b)) if b > a => Some((a, b)),
            _ => None,
        }
    }
}

/// marks.json (the app's): the marks and the receipts for AI marks.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MarksFile {
    #[serde(deserialize_with = "int")]
    pub schema_version: i64,
    pub marks: Vec<Mark>,
    /// AI mark id -> the mark it became (the same id), the mark it duplicates, or "" when it was not taken.
    /// Written with the marks in one file and never removed, so a deleted AI mark does not come back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub taken_ai_marks: Option<BTreeMap<String, String>>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl MarksFile {
    pub fn new(marks: Vec<Mark>) -> Self {
        MarksFile { schema_version: schema_version(), marks, taken_ai_marks: None, extra: Extra::new() }
    }
}

/// One AI mark as the engine wrote it. The app checks it again before it becomes a mark; `kind` stays a
/// string here so an unknown one is refused with a receipt instead of being skipped.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AIMark {
    pub id: String,
    pub start: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmin: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmax: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stem: Option<String>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub pitch: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pitch_part: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// ai_marks.json (the engine's): marks an AI asked for with add_marks, until the app takes them.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct AIMarksFile {
    pub marks: Vec<AIMark>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl<'de> Deserialize<'de> for AIMarksFile {
    /// Entry by entry: one broken entry is skipped and does not hide the others. `marks` itself has to be a
    /// list, as on the Mac.
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            marks: Vec<Value>,
            #[serde(flatten)]
            extra: Extra,
        }
        let raw = Raw::deserialize(d)?;
        let marks = raw.marks.into_iter().filter_map(|v| serde_json::from_value(v).ok()).collect();
        Ok(AIMarksFile { marks, extra: raw.extra })
    }
}

/// One processing card: which fix, whether it is on, and its 세기 (0...1). 기준만큼 줄이기 also keeps its 기준
/// (`ref` "near" | "repeat") and, for 다른 반복, `offset`: seconds from the mark to the repetition it uses.
/// 음정/박자 (`pitch`) also keeps `cents` (±200) and `shift_ms` (±120); both are read leniently: an odd value
/// there is dropped, not a broken marks.json or candidates.json.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ChainCard {
    pub kind: String,
    pub on: bool,
    pub amount: f64,
    #[serde(default, rename = "ref", skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offset: Option<f64>,
    #[serde(default, deserialize_with = "lenient_f64", skip_serializing_if = "Option::is_none")]
    pub cents: Option<f64>,
    #[serde(default, deserialize_with = "lenient_f64", skip_serializing_if = "Option::is_none")]
    pub shift_ms: Option<f64>,
    #[serde(default, deserialize_with = "lenient", skip_serializing_if = "Option::is_none")]
    pub formant: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl ChainCard {
    pub fn new(kind: &str, on: bool, amount: f64) -> Self {
        ChainCard {
            kind: kind.to_string(),
            on,
            amount,
            reference: None,
            offset: None,
            cents: None,
            shift_ms: None,
            formant: None,
            extra: Extra::new(),
        }
    }

    /// Does something when rendered (the engine's `_active`): on with a strength above 0; 음정/박자 also needs
    /// a move (cents or shift_ms not 0).
    pub fn is_active(&self) -> bool {
        if !self.on || !(self.amount > 0.0) {
            return false;
        }
        if self.kind != CardKind::Pitch.raw() {
            return true;
        }
        self.cents.unwrap_or(0.0).abs() > 1e-6 || self.shift_ms.unwrap_or(0.0).abs() > 1e-6
    }

    /// "-38¢", "+12¢"
    pub fn cents_text(cents: f64) -> String {
        signed(swift_round(cents), "¢")
    }

    /// "+20ms", "-8ms"
    pub fn shift_text(ms: f64) -> String {
        signed(swift_round(ms), "ms")
    }
}

fn signed(r: i64, unit: &str) -> String {
    if r > 0 {
        format!("+{r}{unit}")
    } else {
        format!("{r}{unit}")
    }
}

/// Swift's `rounded()`: to the nearest whole number, halves away from zero (`f64::round` does the same).
pub fn swift_round(v: f64) -> i64 {
    v.round() as i64
}

/// The cards, always in this order (the engine runs them so).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CardKind {
    Declick,
    Tonal,
    Attenuate,
    Denoise,
    Deess,
    Deshimmer,
    Eq,
    Dyneq,
    Warmth,
    Pitch,
}

impl CardKind {
    pub const ALL: [CardKind; 10] = [
        CardKind::Declick,
        CardKind::Tonal,
        CardKind::Attenuate,
        CardKind::Denoise,
        CardKind::Deess,
        CardKind::Deshimmer,
        CardKind::Eq,
        CardKind::Dyneq,
        CardKind::Warmth,
        CardKind::Pitch,
    ];

    pub fn raw(self) -> &'static str {
        match self {
            CardKind::Declick => "declick",
            CardKind::Tonal => "tonal",
            CardKind::Attenuate => "attenuate",
            CardKind::Denoise => "denoise",
            CardKind::Deess => "deess",
            CardKind::Deshimmer => "deshimmer",
            CardKind::Eq => "eq",
            CardKind::Dyneq => "dyneq",
            CardKind::Warmth => "warmth",
            CardKind::Pitch => "pitch",
        }
    }

    pub fn from_raw(s: &str) -> Option<CardKind> {
        Self::ALL.into_iter().find(|k| k.raw() == s)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn mark(extra: Value) -> Value {
        let mut m = json!({"id": "m1", "start": 1.0, "end": 2.0, "kind": "noise", "note": "", "amount": "normal",
                           "keep": ["melody"], "status": "open", "created": "c", "updated": "u"});
        m.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        m
    }

    #[test]
    fn a_mark_keeps_what_this_build_does_not_know() {
        let doc = mark(json!({"host": "windows", "anchor": {"line": 1.0, "word": 0, "text": "가", "word_start": 1.0,
                                                            "offset": 0, "est": false, "confidence": 0.9}}));
        let m: Mark = serde_json::from_value(doc.clone()).unwrap();
        assert_eq!(m.extra["host"], json!("windows"));
        assert_eq!(m.anchor.as_ref().unwrap().line, 1);
        assert_eq!(m.anchor.as_ref().unwrap().extra["confidence"], json!(0.9));
        assert!(super::super::same_json(&serde_json::to_value(&m).unwrap(), &doc));
    }

    #[test]
    fn a_mark_is_refused_where_the_mac_refuses_it() {
        for bad in [json!({"kind": "guitar"}), json!({"amount": "max"}), json!({"keep": null}), json!({"pitch": 62.5}),
                    json!({"pitch": "62"}), json!({"start": "1"}), json!({"status": null})] {
            assert!(serde_json::from_value::<Mark>(mark(bad.clone())).is_err(), "{bad}");
        }
        // a string field that is not an enum takes a value this build has not seen
        let m: Mark = serde_json::from_value(mark(json!({"harmonics": "odd", "source": "watch", "pitch": 62.0}))).unwrap();
        assert_eq!((m.harmonics.as_deref(), m.source.as_deref(), m.pitch), (Some("odd"), Some("watch"), Some(62)));
    }

    #[test]
    fn a_point_and_a_band() {
        let mut m: Mark = serde_json::from_value(mark(json!({"start": 3.0, "end": 3.0, "fmin": 200, "fmax": 100}))).unwrap();
        assert!(m.is_point() && m.band().is_none());
        m.end = 3.001;
        m.fmax = Some(900.0);
        assert!(!m.is_point());
        assert_eq!(m.band(), Some((200.0, 900.0)));
    }

    #[test]
    fn a_card_reads_its_move_leniently_and_nothing_else() {
        let c: ChainCard = serde_json::from_value(json!({"kind": "pitch", "on": true, "amount": 1, "cents": "low",
                                                         "shift_ms": [1], "formant": "yes", "ref": "near"})).unwrap();
        assert_eq!((c.cents, c.shift_ms, c.formant, c.reference.as_deref()), (None, None, None, Some("near")));
        assert_eq!(serde_json::to_value(&c).unwrap(), json!({"kind": "pitch", "on": true, "amount": 1.0, "ref": "near"}));
        assert!(serde_json::from_value::<ChainCard>(json!({"kind": "eq", "on": 1, "amount": 0.5})).is_err());
        assert!(serde_json::from_value::<ChainCard>(json!({"kind": "eq", "on": true})).is_err());
        assert!(serde_json::from_value::<ChainCard>(json!({"kind": "eq", "on": true, "amount": 1, "offset": "x"})).is_err());
    }

    #[test]
    fn a_card_is_active_as_the_engine_counts_it() {
        let mut c = ChainCard::new("deess", true, 0.5);
        assert!(c.is_active());
        c.amount = 0.0;
        assert!(!c.is_active());
        let mut p = ChainCard::new("pitch", true, 1.0);
        assert!(!p.is_active());                       // on, but it moves nothing
        p.cents = Some(-38.0);
        assert!(p.is_active());
        p.cents = Some(0.0);
        p.shift_ms = Some(20.0);
        assert!(p.is_active());
        p.on = false;
        assert!(!p.is_active());
        assert_eq!((ChainCard::cents_text(-38.4), ChainCard::cents_text(12.5), ChainCard::cents_text(0.2)),
                   ("-38¢".to_string(), "+13¢".to_string(), "0¢".to_string()));
        assert_eq!((ChainCard::shift_text(20.0), ChainCard::shift_text(-8.5)), ("+20ms".to_string(), "-9ms".to_string()));
    }

    #[test]
    fn one_broken_ai_mark_does_not_hide_the_others() {
        let f: AIMarksFile = serde_json::from_value(json!({"schema_version": 1, "marks": [
            {"id": "a", "start": 1.0, "amount": "normal"}, {"id": "b"}, "junk", {"id": "c", "start": 2, "pitch": 2.5},
            {"id": "d", "start": 3, "kind": "guitar"}]})).unwrap();
        assert_eq!(f.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["a", "d"]);
        assert_eq!(f.marks[0].extra["amount"], json!("normal"));
        assert_eq!(f.marks[1].kind.as_deref(), Some("guitar"));       // refused later, with a receipt
        assert_eq!(f.extra["schema_version"], json!(1));
        assert!(serde_json::from_value::<AIMarksFile>(json!({"marks": {}})).is_err());
        assert!(serde_json::from_value::<AIMarksFile>(json!({})).is_err());
    }

    #[test]
    fn a_beat_project_is_told_apart_before_it_is_read_as_a_song() {
        let beat = json!({"schema_version": 1, "kind": "beat", "title": "비트", "slug": "b", "sample_rate": 48000, "channels": 2});
        assert!(serde_json::from_value::<ProjectKind>(beat.clone()).unwrap().is_beat());
        assert!(serde_json::from_value::<ProjectMeta>(beat).is_err());
        let song = json!({"title": "t", "slug": "s", "audio": "audio.wav", "sample_rate": 48000.0, "channels": 2, "duration": 1});
        assert!(!serde_json::from_value::<ProjectKind>(song.clone()).unwrap().is_beat());
        assert_eq!(serde_json::from_value::<ProjectMeta>(song).unwrap().sample_rate, 48000);
    }
}
