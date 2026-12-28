//! What the timeline's lanes read of `GetAppState`: tempo.json taken in and let go, the light `tempo` and
//! `melody` lines (never the beats, the notes or the sung contour, which the shell reads by itself), and the open
//! marker's lanes with the slot each plays in.

use serde_json::{json, Value};

use super::test_support::*;

const TEMPO: &str = r#"{"schema_version":1,"algorithm":"numpy-onset-v1","bpm":120.0,"time_signature":"4/4",
    "key":{"root":9,"mode":"minor","name":"A minor","confidence":0.7},
    "beats":[0.0,0.5],"downbeats":[0.0],"bars":[{"bar":1,"start":0.0,"end":0.5,"bpm":120.0},{"bar":2,"start":0.5,"end":1.0}]}"#;

const MELODY: &str = r#"{"schema_version":1,"hop":0.01,"tracks":[
    {"part":"vocals","name":"보컬","source":"pitch","algorithm":"yin","notes":[{"s":0.1,"e":0.3,"pitch":60},{"s":0.4,"e":0.6,"pitch":62}],"contour":[null,60.1,61.9]},
    {"part":"bass","name":"베이스","source":"suno","notes":[{"s":0.0,"e":0.5,"pitch":36}]}]}"#;

fn state(m: &Model) -> Value {
    m.app.state_json(&m.deck)
}

#[test]
fn the_tempo_is_read_with_the_song_and_let_go_with_it() {
    let d = make_project("tempo");
    d.write("tempo.json", TEMPO);
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(model.app.tempo().and_then(|t| t.bpm), Some(120.0));
    assert_eq!(model.app.tempo().and_then(|t| t.bars.as_ref()).map(Vec::len), Some(2));
    let tempo = state(&model)["tempo"].clone();
    assert_eq!(tempo, json!({"bpm": 120.0, "time_signature": "4/4", "bar_count": 2, "key": {"root": 9, "mode": "minor", "name": "A minor", "confidence": 0.7}}));
    model.app.close_project(&mut model.deck, false).unwrap();
    assert!(model.app.tempo().is_none(), "the next song does not start with this one's bars");
    let other = make_project("notempo");
    model.open(&other);
    assert!(model.app.tempo().is_none());
    assert_eq!(state(&model)["tempo"], Value::Null);
}

#[test]
fn a_song_opened_over_another_does_not_keep_its_tempo() {
    let (first, second) = (make_project("tempofirst"), make_project("temposecond"));
    first.write("tempo.json", TEMPO);
    let mut model = Model::new();
    model.open(&first);
    assert!(model.app.tempo().is_some());
    model.open(&second);
    assert!(model.app.tempo().is_none());
}

#[test]
fn a_tempo_the_engine_writes_later_is_taken_in() {
    let d = make_project("tempolater");
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(state(&model)["tempo"], Value::Null);
    d.write("tempo.json", TEMPO);
    assert_eq!(model.poll(), ["tempo.json"]);
    assert_eq!(state(&model)["tempo"]["bpm"], 120.0);
    d.write("tempo.json", r#"{"schema_version":1,"bpm":92.5}"#); // no bars, no key: what an estimate alone gives
    assert_eq!(model.poll(), ["tempo.json"]);
    assert_eq!(state(&model)["tempo"], json!({"bpm": 92.5, "time_signature": null, "key": null, "bar_count": 0}));
    d.write("tempo.json", "not json"); // one that does not read shows no bars, and stops nothing
    model.poll();
    assert_eq!(state(&model)["tempo"], Value::Null);
    std::fs::remove_file(d.join("tempo.json")).unwrap();
    model.app.reload("tempo.json", &mut model.deck);
    assert!(model.app.tempo().is_none());
}

#[test]
fn the_state_says_which_parts_have_notes_and_not_the_notes() {
    let d = make_project("notesline");
    d.write("melody.json", MELODY);
    let mut model = Model::new();
    model.open(&d);
    let melody = state(&model)["melody"].clone();
    assert_eq!(
        melody,
        json!({"tracks": [
            {"part": "vocals", "name": "보컬", "label": {"key": "보컬", "args": [], "ko": "보컬"}, "shown": true, "source": "pitch", "note_count": 2, "range": [59, 72]},
            {"part": "bass", "name": "베이스", "label": {"key": "베이스", "args": [], "ko": "베이스"}, "shown": false, "source": "suno", "note_count": 1, "range": [35, 48]},
        ]})
    );
    model.app.set_note_part(Some("bass"));
    let tracks = state(&model)["melody"]["tracks"].clone();
    assert_eq!((&tracks[0]["shown"], &tracks[1]["shown"]), (&json!(false), &json!(true)));
    model.app.set_notes_shown(false);
    assert!(state(&model)["melody"]["tracks"].as_array().unwrap().iter().all(|t| t["shown"] == false), "folded: no part is shown");
    std::fs::remove_file(d.join("melody.json")).unwrap();
    model.app.reload("melody.json", &mut model.deck);
    assert_eq!(state(&model)["melody"], Value::Null);
}

#[test]
fn the_state_has_the_lyrics_offset() {
    let d = make_project("offset");
    d.write("app.json", r#"{"schema_version":1,"lyrics_offset":0.25}"#);
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(state(&model)["lyrics_offset"], 0.25);
    model.app.nudge_lyrics(-0.05);
    assert_eq!(state(&model)["lyrics_offset"], 0.2);
}

#[test]
fn a_lane_says_where_its_fix_plays_and_what_it_changed() {
    let d = make_project("lanes");
    write_marks(&d, &[mark_row("m1", 0.2, 0.4)]);
    std::fs::create_dir_all(d.join("candidates")).unwrap();
    for id in ["a", "b"] {
        std::fs::copy(d.join("audio.wav"), d.join(&format!("candidates/{id}.wav"))).unwrap();
    }
    d.write(
        "candidates.json",
        r#"{"schema_version":1,"candidates":[
            {"id":"a","number":1,"label":"a","file":"candidates/a.wav","mark_id":"m1","region":[0.15,0.45],"changed":[[0.2,0.4]],
             "melody":{"kept":false,"differs":[[0.25,0.3]],"removed":[[0.31,0.35]]}},
            {"id":"b","number":2,"label":"b","file":"candidates/b.wav","mark_id":"m1"}]}"#,
    );
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(state(&model)["open_mark"], Value::Null);
    model.app.select_mark(Some("m1"), &mut model.deck);
    let lanes = state(&model)["open_mark"]["lanes"].clone();
    assert_eq!((&lanes[0]["slot"], &lanes[0]["loaded"], &lanes[0]["reading"]), (&json!(1), &json!(false), &json!(true)), "asked for, not in yet");
    assert_eq!(lanes[0]["audio_file"], Value::Null);
    model.pump();
    let lanes = state(&model)["open_mark"]["lanes"].clone();
    assert_eq!(lanes.as_array().unwrap().len(), 2);
    let a = &lanes[0];
    assert_eq!((&a["id"], &a["number"], &a["key"], &a["slot"]), (&json!("a"), &json!(1), &json!(1), &json!(1)));
    assert_eq!((&a["loaded"], &a["reading"], &a["chosen"]), (&json!(true), &json!(false), &json!(false)));
    assert_eq!((&a["region"], &a["changed"]), (&json!([0.15, 0.45]), &json!([[0.2, 0.4]])));
    assert_eq!((&a["differs"], &a["sound_removed"]), (&json!([[0.25, 0.3]]), &json!([[0.31, 0.35]])));
    assert!(a["name"].is_object() && a["file"] == "candidates/a.wav" && a["audio_file"] == "candidates/a.wav");
    let b = &lanes[1];
    assert_eq!((&b["slot"], &b["region"], &b["differs"], &b["sound_removed"]), (&json!(2), &Value::Null, &Value::Null, &json!([])));
    model.app.choose(Some("b"), Some("m1"));
    let lanes = state(&model)["open_mark"]["lanes"].clone();
    assert_eq!((&lanes[0]["chosen"], &lanes[1]["chosen"]), (&json!(false), &json!(true)));
    model.app.set_takes_folded(true);
    let lanes = state(&model)["open_mark"]["lanes"].clone();
    assert_eq!(lanes.as_array().unwrap().len(), 1, "folded: only the lane the original is compared with");
}

#[test]
fn analyze_beats_tracks_state_dedups_and_reloads_tempo() {
    let d = make_project("analyze-beats");
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(state(&model)["analyzing_beats"], json!(false));

    assert!(model.app.analyze_beats(false));
    assert!(model.app.analyzing_beats());
    assert_eq!(state(&model)["analyzing_beats"], json!(true));
    assert!(!model.app.analyze_beats(true)); // dedup while running
    let reqs = model.app.take_engine_requests();
    assert_eq!(reqs.len(), 1);
    match &reqs[0] {
        super::EngineRequest::Beats { args } => {
            assert_eq!(args[0], "beats");
            assert_eq!(args[1], d.path().to_string_lossy());
            assert_eq!(args.len(), 2);
        }
        other => panic!("unexpected request: {other:?}"),
    }

    // Helper to read status key from Text::Key
    let status_key = |m: &Model| match m.app.status() {
        Some(crate::model::text::Text::Key { key, .. }) => Some(*key),
        _ => None,
    };

    // Success without bpm reports "박자를 찾지 못했어요" and clears flag.
    model.app.beats_finished(true, false, "", &mut model.deck);
    assert!(!model.app.analyzing_beats());
    assert_eq!(status_key(&model), Some("박자를 찾지 못했어요"));

    // Force run + success with tempo.json reloads BPM and bar count.
    assert!(model.app.analyze_beats(true));
    let reqs = model.app.take_engine_requests();
    assert_eq!(reqs.len(), 1);
    match &reqs[0] {
        super::EngineRequest::Beats { args } => {
            assert_eq!(args.len(), 3);
            assert_eq!(args[2], "--force");
        }
        other => panic!("unexpected request: {other:?}"),
    }
    d.write("tempo.json", TEMPO);
    model.app.beats_finished(true, false, "", &mut model.deck);
    assert!(!model.app.analyzing_beats());
    assert_eq!(state(&model)["tempo"]["bpm"], json!(120.0));
    assert_eq!(state(&model)["tempo"]["bar_count"], json!(2));
    assert_eq!(status_key(&model), Some("박자 분석: %.0f BPM, 마디 %d개"));

    // Cancelled and failed outcomes both clear flag.
    model.app.analyze_beats(false);
    let _ = model.app.take_engine_requests();
    model.app.beats_finished(false, true, "", &mut model.deck);
    assert!(!model.app.analyzing_beats());
    assert_eq!(status_key(&model), Some("박자 분석을 취소했어요"));

    model.app.analyze_beats(false);
    let _ = model.app.take_engine_requests();
    model.app.beats_finished(false, false, "", &mut model.deck);
    assert!(!model.app.analyzing_beats());
    assert_eq!(status_key(&model), Some("박자를 분석하지 못했어요"));

    // Closing resets analyzing_beats.
    model.app.analyze_beats(false);
    let _ = model.app.take_engine_requests();
    assert!(model.app.analyzing_beats());
    model.app.close_project(&mut model.deck, false).unwrap();
    assert!(!model.app.analyzing_beats());
}
