//! The file contract shared with the Python engine, the Mac app and the iPhone app (DESIGN.md).
//!
//! A port of `app/Sources/AfterTakeCore/Model/Models.swift` and `Sync/LinkProtocol.swift`, type by type and
//! field by field, with three rules that hold for every type here:
//!
//! 1. **It reads what the Mac app reads and refuses what it refuses.** A required field in Swift is required
//!    here, a field Swift reads leniently is lenient here. Two apps that disagree on whether a file is
//!    readable would each overwrite the other's work.
//! 2. **Integers are whole numbers however they are written** (`3`, `3.0`, `2e0`): see [`lenient`].
//! 3. **Nothing it does not know is lost.** Every object keeps the fields this build has no name for in
//!    `extra` and writes them back. The engine writes more than the apps read (`master.json` `song_pass`,
//!    `stems.json` `takes`, …), and a newer Mac app may write a field this build has not heard of.
//!
//! What is *not* here: words. Swift's `label`, `shownTitle` and friends call `String(localized:)`; the core
//! gives the catalogue key and its arguments ([`text`]) and the UI looks them up (WinUI: `.resw`).

pub mod beat;
pub mod candidates;
pub mod checkup;
pub mod iso;
pub mod lenient;
pub mod link;
pub mod master;
pub mod search;
pub mod session;
pub mod song;
pub mod stems;
pub mod text;

use std::collections::BTreeMap;

use serde_json::Value;

use crate::error::CoreError;

pub use beat::{
    drum_preset_pattern, starter_beat, BassPart, BeatAppState, BeatDocument, BeatDocumentRaw, BeatKey,
    BeatProposal, BeatProposalsFile, BeatProjectMeta, BeatSection, BeatTrack, Chord, DrumFill, DrumPattern,
    InstrumentTrack, KeysPart, MidiClip, MidiNote, StepHit,
};
pub use candidates::{
    Candidate, CandidatesFile, DonorUse, IntendedPitch, MelodyCheck, PitchFix, Seam, StemFit, ToneLeft, ToneReport,
};
pub use checkup::{CheckupCheck, CheckupFile, Finding, FindingArg, FindingMsg};
pub use lenient::LenientInt;
pub use link::{
    LinkAsset, LinkEvent, LinkOp, LinkOpBatchRequest, LinkOpBatchResponse, LinkOpReceipt, LinkOpType,
    LinkPairRequest, LinkPairResponse, LinkPairedDevice, LinkPairingPayload, LinkPeaks, LinkProjectState,
    LinkProjectSummary, LinkServerInfo, MobileReceiptsFile, SseFrameParser,
};
pub use master::{
    CodecFile, CodecOvers, CodecSkipped, CodecTried, CodecVersion, MasterBase, MasterDiagnostics, MasterFile,
    MasterFix, MasterInputs, MasterLevel, MasterLoudness, MasterSettings, MasterWarning, StemProvenance,
};
pub use search::{Donor, DonorSearch, DonorsFile, SimilarSearch, Suggestion, SuggestionsFile};
pub use session::{AppSettingsFile, SessionFile, SessionRange};
pub use song::{
    AIMark, AIMarksFile, Anchor, CardKind, ChainCard, LyricLine, LyricsFile, Mark, MarkAmount, MarkKind, MarksFile,
    ProjectKind, ProjectMeta, ProjectSource, Word,
};
pub use stems::{
    MelodyFile, MelodyNote, MelodyTrack, StemPart, StemPiece, StemsFile, StemsSource, TempoBar, TempoFile, TempoKey,
};

/// The contract version this build reads and writes (`schemaVersion` in Swift, `SCHEMA_VERSION` in the engine).
pub const SCHEMA_VERSION: i64 = 1;

/// The fields of an object this build has no name for, kept so a rewrite does not drop them.
pub type Extra = BTreeMap<String, Value>;

/// `schema_version` of a parsed file, read as the engine reads an integer. None when it is missing or not one.
pub fn schema_version_of(doc: &Value) -> Option<i64> {
    match doc.get("schema_version")? {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().and_then(lenient::whole)),
        _ => None,
    }
}

/// Refuses to write over a file made by a newer contract: this build would write back only what it
/// understands, and what the newer app added in a way this one cannot see (a changed meaning, not just a new
/// field) would be lost. A file without a version, or with this one or an older one, may be written.
pub fn guard_schema_version(file: &str, on_disk: &Value) -> Result<(), CoreError> {
    match schema_version_of(on_disk) {
        Some(found) if found > SCHEMA_VERSION => Err(CoreError::UnsupportedSchemaVersion {
            file: file.to_string(),
            found,
            supported: SCHEMA_VERSION,
        }),
        _ => Ok(()),
    }
}

/// Whether two JSON documents say the same thing: numbers by value (`3` is `3.0`), and a null field is a
/// missing field (Swift leaves a nil out, the engine writes `null`). What the contract tests compare with.
pub fn same_json(a: &Value, b: &Value) -> bool {
    first_difference(a, b, "$").is_none()
}

/// The first place two documents differ, as a path and what is on each side; None when they say the same.
pub fn first_difference(a: &Value, b: &Value, path: &str) -> Option<String> {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => {
            let same = match (x.as_i64(), y.as_i64()) {
                (Some(p), Some(q)) => p == q,
                _ => match (x.as_f64(), y.as_f64()) {
                    (Some(p), Some(q)) => p == q || (p - q).abs() <= 1e-9 * p.abs().max(q.abs()),
                    _ => false,
                },
            };
            (!same).then(|| format!("{path}: {x} vs {y}"))
        }
        (Value::Array(x), Value::Array(y)) => {
            if x.len() != y.len() {
                return Some(format!("{path}: {} items vs {}", x.len(), y.len()));
            }
            x.iter().zip(y).enumerate().find_map(|(i, (p, q))| first_difference(p, q, &format!("{path}[{i}]")))
        }
        (Value::Object(x), Value::Object(y)) => {
            let keys: std::collections::BTreeSet<&String> = x.keys().chain(y.keys()).collect();
            keys.into_iter().find_map(|k| {
                let (p, q) = (x.get(k).unwrap_or(&Value::Null), y.get(k).unwrap_or(&Value::Null));
                first_difference(p, q, &format!("{path}.{k}"))
            })
        }
        _ => (a != b).then(|| format!("{path}: {a} vs {b}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_newer_file_is_not_written_over() {
        assert!(guard_schema_version("marks.json", &json!({"schema_version": 1})).is_ok());
        assert!(guard_schema_version("marks.json", &json!({"marks": []})).is_ok());
        assert!(guard_schema_version("marks.json", &json!({"schema_version": "9"})).is_ok());
        assert!(guard_schema_version("marks.json", &json!([1, 2])).is_ok());
        for newer in [json!({"schema_version": 2}), json!({"schema_version": 2.0}), json!({"schema_version": 7})] {
            match guard_schema_version("marks.json", &newer) {
                Err(CoreError::UnsupportedSchemaVersion { file, found, supported }) => {
                    assert_eq!((file.as_str(), supported), ("marks.json", 1));
                    assert!(found >= 2);
                }
                other => panic!("{other:?}"),
            }
        }
    }

    #[test]
    fn documents_compare_by_meaning() {
        assert!(same_json(&json!({"a": 3, "b": null}), &json!({"a": 3.0})));
        assert!(same_json(&json!([1, 2.5, "x"]), &json!([1.0, 2.5, "x"])));
        assert!(!same_json(&json!({"a": 3}), &json!({"a": 4})));
        assert!(!same_json(&json!({"a": [1]}), &json!({"a": [1, 2]})));
        assert!(!same_json(&json!({"a": "3"}), &json!({"a": 3})));
        assert_eq!(first_difference(&json!({"a": {"b": [1, 2]}}), &json!({"a": {"b": [1, 3]}}), "$").unwrap(), "$.a.b[1]: 2 vs 3");
    }
}
