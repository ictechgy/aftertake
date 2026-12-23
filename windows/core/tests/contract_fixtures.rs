//! The file contract, checked against the same fixtures the Mac app (Swift) and the engine (Python) check:
//! `contract/fixtures/*.json`, one made-up example of every file a project holds and of every Link message.
//!
//! Each is read with this crate's types, written back, and compared with the fixture. Here nothing may be
//! lost, whoever owns the file: a field this build has no name for is carried along, so a project that goes
//! Mac → Windows → Mac comes back as it left.

use std::collections::BTreeSet;
use std::path::PathBuf;

use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::{json, Value};

use aftertake_core::files::atomic::to_json_text;
use aftertake_core::files::{Host, Platform};
use aftertake_core::model::link::{anchor_for, is_tailscale_host};
use aftertake_core::model::*;

fn contract() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../contract")
}

fn fixture(name: &str) -> Value {
    let path = contract().join("fixtures").join(format!("{name}.json"));
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    assert!(!text.contains('\r'), "{name}.json has CR line ends");
    serde_json::from_str(&text).unwrap_or_else(|e| panic!("{name}.json: {e}"))
}

/// Reads a document as `T`, writes it back, and compares: by value, a null counting as a missing field.
/// Then once more through the text the core writes to disk, which must read back as the same value.
fn round_trip_value<T: DeserializeOwned + Serialize + PartialEq + std::fmt::Debug>(name: &str, doc: &Value) -> T {
    let value: T = serde_json::from_value(doc.clone()).unwrap_or_else(|e| panic!("{name}: {e}"));
    let back = serde_json::to_value(&value).unwrap();
    if let Some(diff) = first_difference(&back, doc, "$") {
        panic!("{name}: written back differently at {diff}");
    }
    let text = to_json_text(name, &value).unwrap();
    assert!(text.ends_with("}\n") || text.ends_with("]\n"), "{name}");
    assert!(!text.contains('\r') && !text.contains("\\u"), "{name}: LF only, Korean as it is");
    let again: T = serde_json::from_str(&text).unwrap();
    assert_eq!(again, value, "{name}: second pass");
    assert_eq!(to_json_text(name, &again).unwrap(), text, "{name}: written twice, the same bytes");
    value
}

fn round_trip<T: DeserializeOwned + Serialize + PartialEq + std::fmt::Debug>(name: &str) -> T {
    round_trip_value(name, &fixture(name))
}

/// Every key of every object in a document, as paths (`candidates[].stem.overlap`).
fn key_paths(doc: &Value, at: &str, out: &mut BTreeSet<String>) {
    match doc {
        Value::Object(map) => {
            for (k, v) in map {
                let path = if at.is_empty() { k.clone() } else { format!("{at}.{k}") };
                out.insert(path.clone());
                key_paths(v, &path, out);
            }
        }
        Value::Array(items) => items.iter().for_each(|v| key_paths(v, &format!("{at}[]"), out)),
        _ => {}
    }
}

#[test]
fn song_project() {
    let p: ProjectMeta = round_trip("project-song");
    assert_eq!((p.slug.as_str(), p.channels), ("가상의-노래", 2));
    let made: ProjectMeta = round_trip("project-song-from-beat");
    assert!(made.source.is_some());
    let kind: ProjectKind = serde_json::from_value(fixture("project-song")).unwrap();
    assert!(!kind.is_beat());
}

#[test]
fn beat_project_is_told_apart_by_kind() {
    let doc = fixture("project-beat");
    let kind: ProjectKind = serde_json::from_value(doc.clone()).unwrap();
    assert!(kind.is_beat());
    assert!(serde_json::from_value::<ProjectMeta>(doc).is_err(), "a beat's project.json is not a song's");
    let beat: BeatProjectMeta = round_trip("project-beat");
    assert_eq!((beat.kind.as_str(), beat.sample_rate, beat.channels), ("beat", 48000, 2));
}

#[test]
fn marks() {
    let f: MarksFile = round_trip("marks");
    assert_eq!(f.schema_version, SCHEMA_VERSION);
    let kinds: BTreeSet<&str> = f.marks.iter().map(|m| m.kind.raw()).collect();
    assert_eq!(kinds.len(), MarkKind::ALL.len(), "every kind of mark is in the fixture");
    assert!(f.marks.iter().any(|m| m.band().is_some()));
    assert!(f.marks.iter().any(|m| m.anchor.is_some()));
}

#[test]
fn app_settings_and_session() {
    let app: AppSettingsFile = round_trip("app");
    assert!(app.master.is_some() && app.linked_beat.is_some());
    let session: SessionFile = round_trip("session");
    assert!(session.selection.is_some() && session.open_mark_chain.is_some());
    assert!(session.caps.as_deref().is_some_and(|caps| caps == SessionFile::CAPS));
}

#[test]
fn lyrics() {
    let f: LyricsFile = round_trip("lyrics");
    assert!(f.lines.iter().any(|l| l.words.iter().any(|w| w.est)));
    // a line's own fields the app has no name for (the engine's `stanza`) ride along
    assert!(f.lines.iter().any(|l| l.extra.contains_key("stanza")));
    let anchor = anchor_for(f.lines[0].words[0].s + 0.01, Some(&f), 0.0).unwrap();
    assert_eq!((anchor.line, anchor.word), (1, 0));
}

#[test]
fn candidates() {
    let doc = fixture("candidates");
    let f: CandidatesFile = round_trip("candidates");
    // whole numbers written as 3.0 and 2e0 are whole numbers (Swift's LenientInt, the engine's json_int)
    assert_eq!(doc["numbering"]["m3f9a2c"], json!(3.0));
    assert_eq!(f.numbering.as_ref().unwrap()["m3f9a2c"].get(), Some(3));
    assert!(f.candidates.iter().any(|c| c.stored_number() == Some(2)));
    assert!(f.candidates.iter().any(|c| c.slot.get() == Some(3)), "the legacy slot is read");
    assert!(f.candidates.iter().any(|c| c.chain.is_some()));
    assert!(f.candidates.iter().any(|c| c.melody.as_ref().is_some_and(|m| m.pitch_fix.is_some())));
    assert!(!f.numbers().is_empty());
    // the engine's own fields (no name for them here) are kept
    assert!(f.candidates.iter().any(|c| c.extra.contains_key("aligned_by_samples")));
}

#[test]
fn ai_marks() {
    let doc = fixture("ai_marks");
    let f: AIMarksFile = serde_json::from_value(doc.clone()).unwrap();
    let ids: Vec<&str> = doc["marks"].as_array().unwrap().iter().filter_map(|m| m["id"].as_str()).collect();
    assert_eq!(f.marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ids);
    assert!(!f.marks.is_empty());
    // one broken entry is skipped, the rest are read (the Mac app reads it entry by entry)
    let mut broken = doc.clone();
    broken["marks"].as_array_mut().unwrap().insert(0, json!({"id": 7}));
    let g: AIMarksFile = serde_json::from_value(broken).unwrap();
    assert_eq!(g.marks.len(), f.marks.len());
}

#[test]
fn stems_melody_and_tempo() {
    let stems: StemsFile = round_trip("stems");
    assert!(!stems.present().is_empty() && stems.present().len() < stems.parts.len(), "the fixture has parts that cannot be played");
    let source = stems.source.as_ref().unwrap();
    assert_eq!((source.execution_provider.as_deref(), source.cpu_fallback), (Some("DmlExecutionProvider"), Some(false)));
    let melody: MelodyFile = round_trip("melody");
    assert!(melody.tracks.iter().any(|t| t.contour.as_ref().is_some_and(|c| c.iter().any(Option::is_none))));
    assert!(melody.track("vocals").is_some());
    let tempo: TempoFile = round_trip("tempo");
    assert!(tempo.key.is_some() && tempo.bars.as_ref().is_some_and(|b| !b.is_empty()));
}

#[test]
fn master_and_codec() {
    let master: MasterFile = round_trip("master");
    assert!(!master.file.is_empty());
    assert!(master.extra.contains_key("sample_rate"), "engine-only fields are kept");
    let codec: CodecFile = round_trip("codec");
    assert!(!codec.versions.is_empty());
    assert!(codec.is_current());
}

#[test]
fn checkup_suggestions_and_donors() {
    let checkup: CheckupFile = round_trip("checkup");
    assert!(checkup.findings.iter().any(|f| !f.is_place()));
    assert!(checkup.findings.iter().any(|f| f.msg.as_ref().is_some_and(|m| m.args.values().any(|a| *a == FindingArg::None))));
    // every finding's words can be said from its key (none falls back to the engine's Korean)
    for f in &checkup.findings {
        if let Some(msg) = &f.msg {
            assert!(text::finding_text(msg).is_some(), "{}", msg.key);
        }
    }
    let suggestions: SuggestionsFile = round_trip("suggestions");
    assert!(suggestions.searches.iter().any(SimilarSearch::is_tone));
    let donors: DonorsFile = round_trip("donors");
    assert!(donors.searches.iter().any(|s| s.donors.iter().any(Donor::is_flagged)));
}

#[test]
fn link_messages() {
    let all = fixture("link-messages");
    let node = |k: &str| all.get(k).unwrap_or_else(|| panic!("no {k} in link-messages.json")).clone();

    round_trip_value::<LinkServerInfo>("server_info", &node("server_info"));
    round_trip_value::<LinkPairRequest>("pair_request", &node("pair_request"));
    round_trip_value::<LinkPairResponse>("pair_response", &node("pair_response"));
    round_trip_value::<LinkPairedDevice>("paired_device", &node("paired_device"));
    round_trip_value::<LinkProjectSummary>("project_summary", &node("project_summary"));
    round_trip_value::<Vec<LinkProjectSummary>>("project_summaries", &node("project_summaries"));
    round_trip_value::<LinkAsset>("asset", &node("asset"));
    round_trip_value::<LinkPeaks>("peaks", &node("peaks"));
    let state: LinkProjectState = round_trip_value("project_state", &node("project_state"));
    assert!(state.lyrics.is_some() && state.master.is_some() && state.codec.is_some() && state.peaks.is_some());
    let minimal: LinkProjectState = round_trip_value("project_state_minimal", &node("project_state_minimal"));
    assert!(minimal.lyrics.is_none() && minimal.peaks.is_none());

    let batch: LinkOpBatchRequest = round_trip_value("op_batch_request", &node("op_batch_request"));
    let kinds: BTreeSet<String> = batch.ops.iter().map(|op| serde_json::to_value(op.op_type).unwrap().as_str().unwrap().to_string()).collect();
    let want = ["add_mark", "update_mark", "delete_mark", "choose_candidate", "reopen_mark", "archive_candidate", "request_ai",
                "trigger_render", "trigger_master"];
    assert_eq!(kinds, want.iter().map(|s| s.to_string()).collect(), "every kind of op is in the fixture");
    assert!(batch.ops.iter().filter_map(|op| op.mark_id.as_deref()).all(link::is_valid_mark_id));
    let answer: LinkOpBatchResponse = round_trip_value("op_batch_response", &node("op_batch_response"));
    let statuses: BTreeSet<&str> = answer.receipts.iter().map(|r| r.status.as_str()).collect();
    assert_eq!(statuses, ["applied", "duplicate", "rejected"].into());
    let events: Vec<LinkEvent> = round_trip_value("events", &node("events"));
    assert_eq!(events.iter().map(|e| e.event.as_str()).collect::<Vec<_>>(), ["hello", "changed", "ping"]);
    round_trip_value::<MobileReceiptsFile>("mobile_receipts", &node("mobile_receipts"));

    let url = node("pairing_url");
    let payload = LinkPairingPayload::parse(url.as_str().unwrap()).unwrap();
    assert_eq!(payload.url_string(), url.as_str().unwrap());
    assert!(is_tailscale_host(&payload.host));

    // the events as the server sends them: one SSE frame each
    let mut parser = SseFrameParser::new();
    let wire: String = node("events").as_array().unwrap().iter().map(|e| format!("data: {e}\n\n")).collect();
    let frames = parser.feed(wire.as_bytes());
    let back: Vec<LinkEvent> = frames.iter().map(|f| serde_json::from_str(f).unwrap()).collect();
    assert_eq!(back, events);
}

#[test]
fn beat_documents_are_carried_whole() {
    // any object goes through the untyped reader, a field nobody has named yet included
    let doc = json!({"schema_version": 1, "tempo": 92.5, "tracks": [{"id": "kick", "steps": [1, 0, 0, 0]}], "updated": "2026-12-01T20:15:00.000+09:00"});
    let raw: BeatDocumentRaw = round_trip_value("beat.json", &doc);
    assert_eq!(raw.tempo(), Some(92.5));
    let whole: BeatDocumentRaw = round_trip("beat");
    assert_eq!(whole.schema_version(), Some(SCHEMA_VERSION));
    assert_eq!(whole.updated(), Some("2026-12-01T20:20:00.000+09:00"));
}

/// beat.json with every optional part filled in, read with the types the beat screen edits. Tidying a beat whose
/// values are all in range changes nothing, so opening a Mac beat here and saving it loses nothing.
#[test]
fn beat_document() {
    let doc = fixture("beat");
    let beat: BeatDocument = round_trip("beat");
    assert_eq!((beat.tracks.len(), beat.sections.len(), beat.total_bars()), (4, 2, 12));
    assert!(beat.sections.iter().any(|s| s.chords.contains(&None)), "a bar that holds the chord before it");
    assert!(beat.sections.iter().any(|s| s.fills.as_ref().is_some_and(|f| !f.is_empty())));
    assert!(beat.needs_mac_audio(), "it has recordings and an Audio Unit, which only the Mac app plays");
    let tidied = serde_json::to_value(beat.sanitized()).unwrap();
    assert_eq!(first_difference(&tidied, &doc, "$"), None);
    // nothing rode along as a field without a name, except what this app keeps opaque on purpose
    let typed: BeatDocument = serde_json::from_value(doc).unwrap();
    assert!(typed.extra.is_empty(), "{:?}", typed.extra);
}

#[test]
fn beat_proposals() {
    let f: BeatProposalsFile = round_trip("beat_proposals");
    let beat: BeatDocument = round_trip("beat");
    assert!(f.proposals.len() >= 2);
    assert!(f.proposals.iter().any(|p| p.audio_base.is_some()));
    for p in &f.proposals {
        assert_eq!(p.base_updated.as_deref(), Some(beat.updated.as_str()), "{}", p.id);
        // the proposed beat is read only when it is applied: it must read then
        let proposed: BeatDocument = serde_json::from_value(p.beat.clone().unwrap()).unwrap();
        assert_eq!(first_difference(&serde_json::to_value(proposed.sanitized()).unwrap(), p.beat.as_ref().unwrap(), "$"), None);
    }
}

/// Every fixture is covered by a test above: a new file in the folder fails here until it is.
#[test]
fn every_fixture_is_covered() {
    let covered: BTreeSet<&str> = ["marks", "app", "session", "project-song", "project-song-from-beat", "project-beat", "lyrics",
        "candidates", "ai_marks", "stems", "melody", "tempo", "master", "codec", "checkup", "suggestions", "donors", "link-messages",
        "beat", "beat_proposals"].into();
    let found: BTreeSet<String> = std::fs::read_dir(contract().join("fixtures")).unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .filter_map(|n| n.strip_suffix(".json").map(str::to_string))
        .collect();
    assert_eq!(found, covered.iter().map(|s| s.to_string()).collect());
}

/// What "nothing is lost" means, shown on one file: every key of the fixture is in what this crate writes.
#[test]
fn no_key_of_any_fixture_is_dropped() {
    fn keys_after<T: DeserializeOwned + Serialize>(doc: &Value) -> BTreeSet<String> {
        let value: T = serde_json::from_value(doc.clone()).unwrap();
        let mut out = BTreeSet::new();
        key_paths(&serde_json::to_value(&value).unwrap(), "", &mut out);
        out
    }
    fn non_null_keys(doc: &Value) -> BTreeSet<String> {
        fn strip(v: &Value) -> Value {
            match v {
                Value::Object(m) => Value::Object(m.iter().filter(|(_, v)| !v.is_null()).map(|(k, v)| (k.clone(), strip(v))).collect()),
                Value::Array(a) => Value::Array(a.iter().map(strip).collect()),
                other => other.clone(),
            }
        }
        let mut out = BTreeSet::new();
        key_paths(&strip(doc), "", &mut out);
        out
    }
    macro_rules! check {
        ($name:literal, $ty:ty) => {{
            let doc = fixture($name);
            let (before, after) = (non_null_keys(&doc), keys_after::<$ty>(&doc));
            let lost: Vec<&String> = before.difference(&after).collect();
            assert!(lost.is_empty(), "{}: lost {lost:?}", $name);
        }};
    }
    check!("project-song", ProjectMeta);
    check!("marks", MarksFile);
    check!("app", AppSettingsFile);
    check!("session", SessionFile);
    check!("lyrics", LyricsFile);
    check!("candidates", CandidatesFile);
    check!("stems", StemsFile);
    check!("melody", MelodyFile);
    check!("tempo", TempoFile);
    check!("master", MasterFile);
    check!("codec", CodecFile);
    check!("checkup", CheckupFile);
    check!("suggestions", SuggestionsFile);
    check!("donors", DonorsFile);
    check!("beat", BeatDocument);
    check!("beat_proposals", BeatProposalsFile);
}

/// The folders, as the engine computes them (`contract/cases/paths.json`; the Python test reads the same
/// file and asks `_os.py`).
#[test]
fn folders_are_where_the_engine_puts_them() {
    let text = std::fs::read_to_string(contract().join("cases/paths.json")).unwrap();
    let cases: Value = serde_json::from_str(&text).unwrap();
    let cases = cases["cases"].as_array().unwrap();
    assert!(cases.len() >= 6);
    for case in cases {
        let platform = match case["platform"].as_str().unwrap() {
            "darwin" => Platform::Mac,
            "win32" => Platform::Windows,
            _ => Platform::Other,
        };
        assert_eq!(platform.sys_platform(), case["platform"].as_str().unwrap());
        let env: Vec<(&str, &str)> = case["env"].as_object().unwrap().iter().map(|(k, v)| (k.as_str(), v.as_str().unwrap())).collect();
        let host = Host::new(platform, case["home"].as_str().unwrap(), &env);
        let name = case["name"].as_str().unwrap();
        assert_eq!(host.user_cache_dir().to_string_lossy(), case["user_cache_dir"].as_str().unwrap(), "{name}");
        assert_eq!(host.default_projects_dir().to_string_lossy(), case["default_projects_dir"].as_str().unwrap(), "{name}");
        assert_eq!(host.mcp_seen_path().to_string_lossy(), case["mcp_seen"].as_str().unwrap(), "{name}");
        assert_eq!(host.model_cache_dir().to_string_lossy(), case["model_cache"].as_str().unwrap(), "{name}");
    }
}
