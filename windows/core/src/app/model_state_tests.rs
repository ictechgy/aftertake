//! `ModelStateTests.swift`: its tests of the song screen's own state (markers, slots, the top switch, the
//! 완성본 and codec slots, choosing, findings, cards, undo), test for test where this crate has the feature.
//!
//! The Mac tests wait on the run loop; here [`Model::pump`] reads the slots asked for and [`Model::poll`] takes
//! in the files another process wrote. Left out, with their reason:
//! - drops, the project list, beats, MIDI, the Link server, slugs and the engine's own contracts (other
//!   screens, or the engine, not the song screen);
//! - similar-place suggestions and donor search (ported in `search_tests.rs`);
//! - the Mac's key handling and timeline view (the arrow-key and Esc steps go to `open_adjacent_mark` and
//!   `close_mark`, which the keys call);
//! - loudness matching gains and stem audio (the transport's, tested with it).
//!
//! Undo: the Mac's `UndoManager` also holds other targets' steps (text typing); here the shell keeps those
//! itself, so [`SongApp`]'s stack holds only the song's steps (see `a_deleted_marker_comes_back_with_everything_it_had`).

use std::collections::BTreeSet;

use super::marks::{listen_items, row_choice, MarkCounts, MarkState};
use super::test_support::*;
use super::undo::Step;
use super::SongApp;
use crate::audio::{removed, MASTER_SLOT, SPARE_SLOT};
use crate::files::ProjectFiles;
use crate::model::{iso, AppSettingsFile, Candidate, CardKind, Mark, MarkAmount, MarkKind, MasterSettings};

/// Marks written straight into marks.json: (id, start, end, status, chosen).
fn write_marks5(d: &Project, items: &[(&str, f64, f64, &str, Option<&str>)]) {
    let rows: Vec<String> = items
        .iter()
        .map(|(id, s, e, status, chosen)| {
            let chosen = chosen.map_or_else(|| "null".to_string(), |c| format!("\"{c}\""));
            format!(r#"{{"id":"{id}","start":{s},"end":{e},"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"{status}","chosen_candidate_id":{chosen},"created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:00.000+09:00"}}"#)
        })
        .collect();
    d.write("marks.json", &format!(r#"{{"schema_version":1,"marks":[{}]}}"#, rows.join(",")));
}

/// Fixed versions copied from the project's audio: (id, old project-wide key or none, mark id or none), with a
/// stored fix number for the ids in `numbers`.
fn write_candidates(d: &Project, items: &[(&str, Option<i64>, Option<&str>)], numbers: &[(&str, i64)]) {
    std::fs::create_dir_all(d.join("candidates")).unwrap();
    let rows: Vec<String> = items
        .iter()
        .map(|(id, slot, mark)| {
            let file = d.join(&format!("candidates/{id}.wav"));
            if !file.exists() {
                std::fs::copy(d.join("audio.wav"), &file).unwrap();
            }
            let slot = slot.map_or_else(|| "null".to_string(), |s| s.to_string());
            let mark = mark.map_or_else(|| "null".to_string(), |m| format!("\"{m}\""));
            let number = numbers.iter().find(|(n, _)| n == id).map(|(_, n)| format!(r#","number":{n}"#)).unwrap_or_default();
            format!(r#"{{"id":"{id}","slot":{slot}{number},"label":"{id}","file":"candidates/{id}.wav","mark_id":{mark},"created":"2026-11-16T10:00:00.000+09:00"}}"#)
        })
        .collect();
    d.write("candidates.json", &format!(r#"{{"schema_version":1,"candidates":[{}]}}"#, rows.join(",")));
}

fn saved(d: &Project) -> Vec<Mark> {
    saved_marks(d).marks
}

fn settings(d: &Project) -> AppSettingsFile {
    ProjectFiles::new(d.path()).read("app.json").unwrap()
}

/// One second of a constant level, as a WAV.
fn write_level(d: &Project, name: &str, v: f32) {
    crate::audio::pcm::wav::write_f32(&d.join(name), 2, 48000, &vec![v; 96000]).unwrap();
}

fn master_json(file: &str, fixes: &str, settings: &str, after: &str) -> String {
    format!(
        r#"{{"schema_version":1,"created":"2026-11-16T10:00:00.000+09:00","file":"{file}","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{{"fixes":[{fixes}],"bases":[],"settings":{settings}}},"changed":[[0.2,0.4]],"loudness":{{"on":true,"target":-14.0,"ceiling":-1.0,"before":{{"i":-20.0,"tp":-6.0}},"gain_db":5.0,"after":{after},"stopped_by_peak":false}},"warnings":[]}}"#
    )
}

const PLAIN_SETTINGS: &str = r#"{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}"#;
const AFTER: &str = r#"{"i":-15.0,"tp":-1.0}"#;

fn ids(cs: Vec<&Candidate>) -> Vec<String> {
    cs.into_iter().map(|c| c.id.clone()).collect()
}

fn mark_ids(app: &SongApp) -> Vec<String> {
    app.marks().iter().map(|m| m.id.clone()).collect()
}

fn heard(m: &Model) -> Option<String> {
    m.app.candidate_in(m.app.active_slot()).map(|c| c.id.clone())
}

// MARK: fixes put away, the 완성본, codec previews

#[test]
fn going_to_a_fixed_version_turns_solo_and_mute_off() {
    let d = make_project("solofix");
    write_marks5(&d, &[("m1", 0.2, 0.4, "open", None)]);
    write_candidates(&d, &[("fix1", Some(1), Some("m1"))], &[]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m1")); // its fixes take the number keys
    assert!(model.app.loaded_slots().contains(&1));
    model.deck.set_stems(&[0], &[]); // a solo
    model.app.set_active(1, &mut model.deck); // under a solo only stems play: a fixed version means hearing all
    assert_eq!(model.app.active_slot(), 1);
    assert!(!model.deck.stems_shaped());
    assert_eq!(model.app.status().map(|t| t.korean()).as_deref(), Some("수정본을 들으려고 솔로·뮤트를 풀었어요"));
}

#[test]
fn putting_fixes_away_folds_them_and_remembers_it() {
    let d = make_project("shelf");
    d.write("marks.json", r#"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.4,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}]}"#);
    write_candidates(&d, &[("a", Some(1), Some("m1")), ("b", Some(2), Some("m1")), ("loose", Some(3), None)], &[]);
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(model.app.state_of(&model.app.marks()[0]), MarkState::Fixes(2));
    model.app.archive(&["a".into()]);
    assert_eq!(ids(model.app.shown_candidates(Some("m1"))), ["b"]);
    assert_eq!(ids(model.app.archived_candidates(Some("m1"))), ["a"]);
    assert_eq!(model.app.state_of(&model.app.marks()[0]), MarkState::Fixes(1));
    model.app.choose(Some("b"), Some("m1"));
    model.app.archive(&["b".into()]); // the chosen one stays in the list
    assert_eq!(ids(model.app.shown_candidates(Some("m1"))), ["b"]);
    assert_eq!(settings(&d).archived_candidates.unwrap_or_default(), ["a"]); // the engine reads this to hand keys on
    let mut again = Model::new();
    again.open(&d);
    assert_eq!(ids(again.app.archived_candidates(Some("m1"))), ["a"]);
    again.app.unarchive(&["a".into()]);
    assert!(again.app.archived_candidates(Some("m1")).is_empty());
    assert_eq!(settings(&d).archived_candidates, None);
    // Windows: putting away is a step of Ctrl+Z too
    again.app.undo_step(&mut again.deck);
    assert_eq!(ids(again.app.archived_candidates(Some("m1"))), ["a"]);
    again.app.redo_step(&mut again.deck);
    assert!(again.app.archived_candidates(Some("m1")).is_empty());
}

#[test]
fn the_finished_song_plays_in_its_own_slot_and_knows_when_it_is_out_of_date() {
    let d = make_project("master");
    write_candidates(&d, &[("fix1", Some(1), Some("m1"))], &[]);
    write_marks5(&d, &[("m1", 0.2, 0.4, "resolved", Some("fix1"))]);
    std::fs::copy(d.join("audio.wav"), d.join("master-ab12.wav")).unwrap();
    d.write("master.json", &master_json("master-ab12.wav", r#"{"mark_id":"m1","candidate_id":"fix1","file":"candidates/fix1.wav"}"#, PLAIN_SETTINGS, AFTER));
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m1")); // its fix takes number key 1
    assert!(model.app.loaded_slots().contains(&MASTER_SLOT) && model.app.loaded_slots().contains(&1));
    assert!(model.app.master().is_some());
    assert!(!model.app.master_out_of_date());
    model.app.listen_master(&mut model.deck);
    assert_eq!(model.app.active_slot(), MASTER_SLOT);
    assert_eq!(model.app.active_label().korean(), "완성본");
    assert_eq!(model.app.fixed_label().korean(), "완성본");
    model.app.toggle_removed(&mut model.deck); // a level change makes the difference the whole song
    assert!(!model.app.hearing_removed());
    assert_eq!(model.app.active_slot(), MASTER_SLOT);
    model.app.toggle_ab(&mut model.deck);
    assert_eq!(model.app.active_slot(), 0);
    model.app.toggle_ab(&mut model.deck); // ` goes back to the 완성본, the last one heard
    assert_eq!(model.app.active_slot(), MASTER_SLOT);
    model.app.set_active(1, &mut model.deck);
    assert_eq!(model.app.active_slot(), 1);
    let mut s = model.app.master_settings();
    s.soften = true; // a setting changed: out of date, and saved for the engine
    model.app.set_master_settings(s.clone());
    assert!(model.app.master_out_of_date());
    let saved_master = settings(&d).master.unwrap();
    assert!(saved_master.soften);
    assert!(saved_master.loudness);
    s.soften = false;
    model.app.set_master_settings(s);
    assert!(!model.app.master_out_of_date());
    model.app.clear_choice("m1"); // the choice went: out of date again
    assert!(model.app.master_out_of_date());
    std::fs::remove_file(d.join("master.json")).unwrap();
    model.open(&d);
    model.select(Some("m1"));
    assert!(model.app.master().is_none());
    assert!(!model.app.loaded_slots().contains(&MASTER_SLOT));
}

#[test]
fn seeking_stays_within_what_is_heard() {
    let d = make_project("seekend"); // a one-second original
    std::fs::create_dir_all(d.join("candidates")).unwrap();
    crate::audio::pcm::wav::write_f32(&d.join("candidates/long.wav"), 2, 48000, &vec![0.0; 3 * 48000 * 2]).unwrap(); // an ending fix three seconds long
    d.write("candidates.json", r#"{"schema_version":1,"candidates":[{"id":"long","slot":1,"label":"long","file":"candidates/long.wav","mark_id":"m1","created":"2026-11-16T10:00:00.000+09:00"}]}"#);
    write_marks5(&d, &[("m1", 0.8, 0.9, "open", None)]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m1")); // its fix takes number key 1
    assert!(model.app.loaded_slots().contains(&0) && model.app.loaded_slots().contains(&1));
    model.app.seek(1.9, &mut model.deck);
    close(model.deck.cursor(), 1.0, 1e-6); // hearing the original: not past its end
    model.app.set_active(1, &mut model.deck);
    model.app.seek(1.9, &mut model.deck);
    close(model.deck.cursor(), 1.9, 1e-6); // hearing the longer fix: its own end
}

/// `testTheTopBarSpellsOutTheRangeAndSpeedSteps` without its speed steps: on Windows the shell steps the
/// speed with the transport's `SetSpeed` (the formatting is checked here).
#[test]
fn the_top_bar_spells_out_the_range() {
    use crate::model::text::fmt;
    let d = make_project("range");
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(model.app.shown_range(), None);
    model.app.set_selection(Some((0.25, 0.75)), &mut model.deck); // while dragging, too
    assert_eq!(model.app.shown_range(), Some((None, (0.25, 0.75))));
    assert_eq!(fmt::cs(0.25), "0:00.25");
    assert_eq!(fmt::cs(75.5), "1:15.50");
    model.app.add_mark(&mut model.deck); // the open marker, by its number
    assert_eq!(model.app.shown_range(), Some((Some(1), (0.25, 0.75))));
    model.app.set_selection(Some((0.1, 0.2)), &mut model.deck); // a new selection wins
    assert_eq!(model.app.shown_range().map(|r| r.0), Some(None));
    model.app.set_selection(None, &mut model.deck);
    let id = model.app.marks()[0].id.clone();
    model.app.update_mark(&id, |m| m.end = m.start); // a point marker
    model.app.set_looping(true, &mut model.deck); // shows what repeats: ±0.2 s
    let (n, (lo, hi)) = model.app.readout_range(&model.deck).unwrap();
    assert_eq!(n, Some(1));
    close(lo, 0.05, 1e-9);
    close(hi, 0.45, 1e-9);
    model.app.set_looping(false, &mut model.deck);
    assert_eq!(fmt::speed(0.5), "0.5×");
    assert_eq!(fmt::speed(1.0), "1×");
}

#[test]
fn master_out_of_date_detects_source_audio_sha_change() {
    let d = make_project("shachange");
    std::fs::copy(d.join("audio.wav"), d.join("master-s1.wav")).unwrap();
    let project = |sha: &str| format!(r#"{{"schema_version":1,"title":"t","slug":"shachange","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":1.0,"audio_sha256":"{sha}"}}"#);
    // a master without audio_sha256 stays current even when project.json has one
    d.write("project.json", &project("sha-v1"));
    d.write("master.json", &master_json("master-s1.wav", "", PLAIN_SETTINGS, AFTER));
    let mut model = Model::new();
    model.open(&d);
    assert!(model.app.loaded_slots().contains(&MASTER_SLOT));
    assert!(!model.app.master_out_of_date());
    // the same audio_sha256 stays current; another one is out of date
    let with_sha = master_json("master-s1.wav", "", PLAIN_SETTINGS, AFTER).replace(r#""settings":"#, r#""audio_sha256":"sha-v1","settings":"#);
    d.write("master.json", &with_sha);
    model.open(&d);
    assert!(model.app.loaded_slots().contains(&MASTER_SLOT));
    assert!(!model.app.master_out_of_date());
    d.write("project.json", &project("sha-v2"));
    model.open(&d);
    assert!(model.app.loaded_slots().contains(&MASTER_SLOT));
    assert!(model.app.master_out_of_date());
}

#[test]
fn partial_master_settings_keep_their_defaults() {
    let s: MasterSettings = serde_json::from_str(r#"{"soften":true}"#).unwrap();
    assert!(s.soften);
    assert!(s.loudness);
    assert_eq!(s.target, -14.0);
}

#[test]
fn without_fixes_the_top_switch_goes_to_the_finished_song() {
    let d = make_project("masteronly");
    std::fs::copy(d.join("audio.wav"), d.join("master-cd34.wav")).unwrap();
    let settings = r#"{"denoise":true,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}"#;
    d.write("master.json", &master_json("master-cd34.wav", "", settings, r#"{"i":null,"tp":null}"#));
    let mut model = Model::new();
    model.open(&d);
    assert!(model.app.loaded_slots().contains(&MASTER_SLOT));
    assert!(model.app.master_out_of_date(), "the settings say no song pass, the 완성본 had one");
    assert_eq!(model.app.fixed_label().korean(), "완성본");
    model.app.toggle_ab(&mut model.deck);
    assert_eq!(model.app.active_slot(), MASTER_SLOT);
}

fn codec_row(p: &str, service: &str, codec: &str, kbps: i64, file: &str) -> String {
    format!(
        r#"{{"preset":"{p}","service":"{service}","codec":"{codec}","kbps":{kbps},"encoder":"afconvert","rate":48000,"file":"{file}","delay_measured":0,"delay_applied":0,"tail_trimmed":0,"peak_db":3.5,"tp":3.6,"i":-15.0,"overs":{{"samples":1,"count":1,"places":[[0.0,0.001]]}},"size_bytes":10}}"#
    )
}

fn write_codec(d: &Project, rows: &[String], master: &str, recipe: i64) {
    d.write(
        "codec.json",
        &format!(
            r#"{{"schema_version":1,"recipe":{recipe},"created":"2026-11-22T10:00:00.000+09:00","master_file":"{master}","master_tp":-1.0,"sample_rate":48000,"channels":2,"frames":48000,"format":"f32le","versions":[{}],"skipped":[]}}"#,
            rows.join(",")
        ),
    );
}

/// Raw interleaved float32, as the engine writes a codec preview.
fn write_raw(d: &Project, name: &str, v: f32, over: bool) {
    let mut samples = vec![v; 96000];
    if over {
        samples[10] = 1.5;
    }
    let bytes: Vec<u8> = samples.iter().flat_map(|x| x.to_le_bytes()).collect();
    std::fs::write(d.join(name), bytes).unwrap();
}

#[test]
fn codec_versions_pair_with_the_finished_song() {
    let d = make_project("codec");
    write_level(&d, "audio.wav", 0.5);
    write_level(&d, "master-cd34.wav", 0.1);
    d.write("master.json", &master_json("master-cd34.wav", "", PLAIN_SETTINGS, AFTER));
    let presets = [("apple", "Apple Music", "AAC", 256, 0.25f32), ("youtube", "YouTube", "Opus", 128, 0.35), ("spotify", "Spotify", "Vorbis", 96, 0.45)];
    for (p, _, _, _, level) in presets {
        write_raw(&d, &format!("codec-{p}-x1.f32"), level, p == "apple");
    }
    let all: Vec<String> = presets.iter().map(|(p, s, c, k, _)| codec_row(p, s, c, *k, &format!("codec-{p}-x1.f32"))).collect();
    write_codec(&d, &all, "master-cd34.wav", crate::model::CodecFile::CURRENT_RECIPE);
    let mut model = Model::new();
    model.open(&d);
    assert!([11, 12, 13, 14].iter().all(|s| model.app.loaded_slots().contains(s)));
    let presets_read: Vec<String> = model.app.codec().unwrap().versions.iter().map(|v| v.preset.clone()).collect();
    assert_eq!(presets_read, ["apple", "youtube", "spotify"]);
    // each name on its own audio
    for (slot, (p, _, _, _, level)) in (12..=14).zip(presets) {
        assert_eq!(model.app.codec_version(slot).map(|v| v.preset.as_str()), Some(p));
        assert_eq!(model.deck.player().source(slot).unwrap().sample(100, 0), level);
    }
    assert_eq!(model.deck.player().source(12).unwrap().sample(5, 0), 1.5, "mapped as written: the over is kept");
    model.app.listen_codec("youtube", None, &mut model.deck);
    assert_eq!(model.app.active_slot(), 13);
    assert_eq!(model.app.active_label().korean(), "YouTube · Opus 128");
    assert_eq!(model.app.codec_pair(), Some(13));
    model.app.toggle_ab(&mut model.deck); // ` : the 완성본, still paired with the codec version
    assert_eq!(model.app.active_slot(), MASTER_SLOT);
    assert_eq!(model.app.codec_pair(), Some(13));
    model.app.toggle_ab(&mut model.deck);
    assert_eq!(model.app.active_slot(), 13);
    model.app.toggle_removed(&mut model.deck); // R: what the codec changed in the 완성본
    assert!(model.app.hearing_removed());
    assert_eq!(model.deck.player().active(), removed(13));
    assert_eq!(model.app.active_label().korean(), "차이: YouTube · Opus 128");
    model.app.listen_codec("youtube", None, &mut model.deck); // its row (or a place) is the version itself
    assert!(!model.app.hearing_removed());
    assert_eq!(model.deck.player().active(), 13);
    model.app.toggle_removed(&mut model.deck);
    model.app.toggle_ab(&mut model.deck);
    assert_eq!(model.app.active_slot(), MASTER_SLOT);
    assert!(!model.app.hearing_removed());
    model.app.toggle_removed(&mut model.deck); // from the paired 완성본, R opens that codec's difference
    assert_eq!(model.app.active_slot(), 13);
    assert!(model.app.hearing_removed());
    model.app.flush(&model.deck);
    let session = session(&d);
    assert_eq!(session.active_source, "codec:youtube");
    assert_eq!(session.residual, Some(true), "hearing the 완성본 − codec difference");
    model.app.listen_master(&mut model.deck); // the 완성본's own row: ` goes to the original again
    assert_eq!(model.app.codec_pair(), None);
    model.app.toggle_ab(&mut model.deck);
    assert_eq!(model.app.active_slot(), 0);
    model.app.listen_codec("youtube", None, &mut model.deck);
    model.app.toggle_ab(&mut model.deck); // on the paired 완성본, its row (pause/play) leaves the pair
    model.app.master_row_tapped(&mut model.deck);
    assert_eq!(model.app.codec_pair(), None);
    model.app.listen_codec("youtube", None, &mut model.deck);
    model.app.set_active(0, &mut model.deck); // 0 leaves the pair
    assert_eq!(model.app.codec_partner, None);
    // made again without AAC: YouTube keeps its slot and its name stays on its own audio
    model.app.listen_codec("youtube", None, &mut model.deck);
    write_codec(&d, &all[1..], "master-cd34.wav", crate::model::CodecFile::CURRENT_RECIPE);
    model.poll();
    assert!(!model.app.loaded_slots().contains(&12));
    assert!(model.app.codec_version(12).is_none());
    assert_eq!(model.app.active_slot(), 13);
    assert_eq!(model.app.active_label().korean(), "YouTube · Opus 128");
    assert_eq!(model.deck.player().source(13).unwrap().sample(100, 0), 0.35);
    // new audio for the version playing: off it to the 완성본 at once, back on it once it is in
    write_raw(&d, "codec-youtube-x2.f32", 0.55, false);
    write_codec(&d, &[codec_row("youtube", "YouTube", "Opus", 128, "codec-youtube-x2.f32"), all[2].clone()], "master-cd34.wav", crate::model::CodecFile::CURRENT_RECIPE);
    model.poll();
    assert_eq!(model.deck.player().source(13).unwrap().sample(100, 0), 0.55);
    assert_eq!(model.app.active_slot(), MASTER_SLOT, "never the new name on the old sound");
    assert_eq!(model.app.codec_pair(), None);
    model.app.listen_codec("youtube", None, &mut model.deck);
    assert_eq!(model.app.active_slot(), 13);
    // a preview of another 완성본 file is not this one's sound: gone from the player
    write_codec(&d, &all[1..], "master-old.wav", crate::model::CodecFile::CURRENT_RECIPE);
    model.poll();
    assert!(model.app.codec().is_none());
    assert!(!model.app.loaded_slots().contains(&13));
    assert!(!model.app.loaded_slots().contains(&14));
    assert_eq!(model.app.active_slot(), MASTER_SLOT, "its 완성본 keeps playing");
}

#[test]
fn a_codec_version_waits_for_its_own_finished_song() {
    let d = make_project("codecwait");
    write_level(&d, "master-aa.wav", 0.1);
    d.write("master.json", &master_json("master-aa.wav", "", PLAIN_SETTINGS, AFTER));
    let mut model = Model::new();
    model.open(&d);
    assert!(model.app.loaded_slots().contains(&MASTER_SLOT));
    // a new 완성본 whose audio never comes in (unreadable here), with a preview made from it
    d.write("master-bb.wav", "not audio");
    d.write("master.json", &master_json("master-bb.wav", "", PLAIN_SETTINGS, AFTER));
    write_raw(&d, "codec-apple-x1.f32", 0.2, false);
    let row = r#"{"preset":"apple","service":"Apple Music","codec":"AAC","kbps":256,"encoder":"afconvert","rate":48000,"file":"codec-apple-x1.f32","peak_db":-1.0,"tp":-1.0,"i":-15.0,"overs":{"samples":0,"count":0,"places":[]}}"#;
    write_codec(&d, &[row.to_string()], "master-bb.wav", crate::model::CodecFile::CURRENT_RECIPE);
    model.poll();
    assert!(model.app.loaded_slots().contains(&12));
    assert_eq!(model.app.codec().unwrap().master_file, "master-bb.wav");
    assert!(!model.app.codec_ready(12), "the 완성본 slot still holds the old file");
    model.app.listen_codec("apple", None, &mut model.deck);
    assert_ne!(model.app.active_slot(), 12, "not paired with another 완성본's sound");
    assert_eq!(model.app.status().map(|t| t.korean()).as_deref(), Some("완성본을 읽는 중이에요"));
    model.app.set_active(12, &mut model.deck); // nor by going to its slot directly
    assert_ne!(model.app.active_slot(), 12);
}

#[test]
fn a_preview_by_an_older_recipe_is_not_played() {
    let d = make_project("coderecipe");
    write_level(&d, "master-aa.wav", 0.1);
    d.write("master.json", &master_json("master-aa.wav", "", PLAIN_SETTINGS, AFTER));
    write_raw(&d, "codec-apple-x1.f32", 0.2, false);
    let row = r#"{"preset":"apple","service":"Apple Music","codec":"AAC","kbps":256,"encoder":"afconvert","rate":48000,"file":"codec-apple-x1.f32","peak_db":-1.0,"tp":-1.0,"i":-15.0,"overs":{"samples":0,"count":0,"places":[]}}"#;
    let current = crate::model::CodecFile::CURRENT_RECIPE;
    write_codec(&d, &[row.to_string()], "master-aa.wav", current - 1);
    let mut model = Model::new();
    model.open(&d);
    assert!(model.app.codec().is_none(), "an older recipe is made again, not played");
    assert!(!model.app.loaded_slots().contains(&12));
    write_codec(&d, &[row.to_string()], "master-aa.wav", current);
    model.poll();
    assert!(model.app.loaded_slots().contains(&12));
}

#[test]
fn a_fix_without_a_number_key_plays_from_its_row() {
    let d = make_project("spare");
    // "tenth" was made for an AI mark the app has not taken yet: a fix without a marker for now
    write_candidates(&d, &[("keyed", Some(1), None), ("tenth", None, Some("m1a2b3c4d"))], &[]);
    let mut model = Model::new();
    model.open(&d);
    let tenth = model.app.candidate("tenth").unwrap().clone();
    assert_eq!(model.app.play_slot_of(&tenth), None);
    assert_eq!(model.app.key_of(&tenth), None); // fixes without a marker have no number key
    model.app.listen_to(Some("tenth"), None, None, true, &mut model.deck);
    model.pump();
    assert_eq!(model.app.active_slot(), SPARE_SLOT);
    model.app.stop(&mut model.deck);
    assert_eq!(model.app.active_slot(), SPARE_SLOT);
    assert_eq!(model.app.play_slot_of(&tenth), Some(SPARE_SLOT));
    assert_eq!(model.app.candidate_in(SPARE_SLOT).map(|c| c.id.as_str()), Some("tenth"));
    assert_eq!(model.app.active_label().korean(), "tenth"); // no number to show
    assert_eq!(model.app.spare_loading_id, None);
    // its marker arrives and opens: the fix is that marker's 1 now, and its audio moves from the spare slot to
    // key 1, which goes on playing it
    d.write(
        "ai_marks.json",
        r#"{"schema_version":1,"marks":[{"id":"m1a2b3c4d","start":0.2,"end":0.4,"kind":"noise","note":"칙","amount":"normal","keep":["melody","timing"],"created":"2026-11-23T10:00:00.000+09:00"}]}"#,
    );
    model.poll();
    assert!(model.app.mark("m1a2b3c4d").is_some());
    model.app.select_mark(Some("m1a2b3c4d"), &mut model.deck);
    let tenth = model.app.candidate("tenth").unwrap().clone();
    assert_eq!(model.app.key_of(&tenth), Some(1));
    assert_eq!(model.app.active_slot(), 1);
    assert_eq!(model.app.candidate_in(1).map(|c| c.id.as_str()), Some("tenth"));
    assert!(model.app.candidate_in(SPARE_SLOT).is_none());
}

// MARK: lyrics and markers

#[test]
fn line_spans_follow_words_and_anchors_follow_timing() {
    let d = make_project("lyrics");
    d.write(
        "lyrics.json",
        r#"{"source":"suno","lines":[{"text":"a b","start":0.0,"end":0.9,"section":"1절","words":[{"w":"a","s":0.2,"e":0.4,"est":false},{"w":"b","s":0.5,"e":0.7,"est":false}]}]}"#,
    );
    let mut model = Model::new();
    model.open(&d);
    let line = model.app.line_spans()[0].clone();
    assert_eq!(line.s, 0.2); // where it is sung, not the line's own (earlier) start
    assert_eq!(line.e, 0.7);
    assert_eq!(line.section.as_deref(), Some("1절"));
    assert_eq!(model.app.line_span(0.6).map(|l| l.text.as_str()), Some("a b"));
    model.deck.seek(0.55);
    model.app.add_mark(&mut model.deck);
    let a = model.app.marks()[0].anchor.clone().unwrap();
    assert_eq!(a.text, "b");
    close(a.offset, 0.05, 1e-9);
    model.app.nudge_lyrics(0.1); // the words move; the mark stays and its description follows
    assert_eq!(model.app.marks()[0].start, 0.55);
    close(model.app.marks()[0].anchor.as_ref().unwrap().offset, -0.05, 1e-9);
    model.app.reset_lyrics_offset();
    assert_eq!(model.app.lyrics_offset(), 0.0);
}

#[test]
fn opening_another_project_with_lyrics_does_not_take_the_old_marks() {
    let (a, b) = (make_project("la"), make_project("lb"));
    let lyrics = |w: &str| format!(r#"{{"lines":[{{"text":"{w}","start":0.1,"end":0.9,"words":[{{"w":"{w}","s":0.1,"e":0.9,"est":false}}]}}]}}"#);
    a.write("lyrics.json", &lyrics("x"));
    b.write("lyrics.json", &lyrics("y"));
    a.write("marks.json", r#"{"schema_version":1,"marks":[{"id":"ma","start":0.5,"end":0.5,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}]}"#);
    let mut model = Model::new();
    model.open(&a); // the stored mark has no anchor yet: opening fills it in and saves
    model.open(&b);
    assert!(saved(&b).is_empty());
    assert_eq!(saved(&a)[0].anchor.as_ref().map(|x| x.text.as_str()), Some("x"));
}

const CHECKUP: &str = r#"{"schema_version":1,"algorithm":"checkup-v1","at":"","checks":[{"check":"sibilance","name":"ㅅ·ㅈ·ㅊ 소리","found":2,"ran":true}],
 "findings":[
  {"id":"sibilance-0.2","check":"sibilance","scope":"place","start":0.2,"end":0.38,"fmin":5000,"fmax":10000,"score":12,"kind":"noise",
   "title":"'스' 소리가 날카로운 것 같아요","detail":"12dB","chain":[{"kind":"deess","on":true,"amount":0.5}]},
  {"id":"sibilance-0.7","check":"sibilance","scope":"place","start":0.7,"end":0.88,"fmin":5000,"fmax":10000,"score":11,"kind":"noise",
   "title":"'진' 소리","detail":"11dB","chain":[{"kind":"deess","on":true,"amount":0.5}]},
  {"id":"top","check":"top","scope":"song","score":2,"kind":"other","title":"고음이 없어요","detail":"보고만"},
  {"id":"stereo-0.5","check":"stereo","scope":"place","start":0.5,"end":0.6,"fmin":20,"fmax":120,"score":1,"kind":"other",
   "title":"낮은 소리","detail":""}]}"#;

fn finding_ids(app: &SongApp) -> Vec<String> {
    app.shown_findings().into_iter().map(|f| f.id.clone()).collect()
}

#[test]
fn checkup_findings_are_suggestions_until_accepted() {
    let d = make_project("checkup");
    d.write("checkup.json", CHECKUP);
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(finding_ids(&model.app), ["sibilance-0.2", "sibilance-0.7", "top", "stereo-0.5"]);
    assert!(model.app.marks().is_empty()); // nothing becomes a mark by itself
    let f = model.app.shown_findings()[0].clone();
    let id = model.app.accept_finding(&f.id, None, &mut model.deck).unwrap();
    model.cancel_renders();
    let m = model.app.mark(&id).unwrap().clone();
    assert_eq!(m.band(), Some((5000.0, 10000.0)));
    assert_eq!(m.note, f.title);
    let cards = model.app.cards(&m);
    assert_eq!(cards.iter().filter(|c| c.on).map(|c| c.kind.as_str()).collect::<Vec<_>>(), ["deess"]);
    assert_eq!(cards.iter().map(|c| c.kind.as_str()).collect::<Vec<_>>(), CardKind::ALL.iter().map(|k| k.raw()).collect::<Vec<_>>());
    assert_eq!(finding_ids(&model.app), ["sibilance-0.7", "top", "stereo-0.5"]); // marked now: off the list
    assert!(model.app.accept_finding("top", None, &mut model.deck).is_none()); // a note about the song can't be a mark
    model.app.dismiss_finding("sibilance-0.7");
    assert_eq!(finding_ids(&model.app), ["top", "stereo-0.5"]);
    // no cards proposed: all off, not the usual defaults (which would put EQ on the band)
    let sid = model.app.accept_finding("stereo-0.5", None, &mut model.deck).unwrap();
    model.cancel_renders();
    let low = model.app.mark(&sid).unwrap().clone();
    assert!(model.app.cards(&low).iter().all(|c| !c.on));
    assert_eq!(settings(&d).dismissed_findings.unwrap_or_default(), ["sibilance-0.7"]);
}

#[test]
fn switching_projects_keeps_marks_in_their_own_project() {
    let (a, b) = (make_project("a"), make_project("b"));
    let mut model = Model::new();
    model.open(&a);
    model.deck.seek(0.5);
    model.app.add_mark(&mut model.deck);
    model.open(&b); // must finish A's write, not move it to B
    assert_eq!(saved(&a).len(), 1);
    assert_eq!(saved(&b).len(), 0);
}

#[test]
fn failed_session_write_is_retried_after_the_file_becomes_writable() {
    let d = make_project("retry-session");
    let mut model = Model::new();
    model.open(&d);
    d.write("session.json", r#"{"schema_version":9999}"#);
    model.app.session_dirty = true;
    model.app.write_session_if_needed(&model.deck);
    assert!(model.app.session_dirty);
    std::fs::remove_file(d.join("session.json")).unwrap();
    model.app.write_session_if_needed(&model.deck);
    assert!(!model.app.session_dirty);
    assert!(d.join("session.json").is_file());
}

#[test]
fn adding_a_mark_clears_the_session_selection() {
    let a = make_project("c");
    let mut model = Model::new();
    model.open(&a);
    model.app.set_selection(Some((0.2, 0.4)), &mut model.deck);
    model.app.write_session_if_needed(&model.deck);
    assert!(session(&a).selection.is_some());
    model.app.add_mark(&mut model.deck);
    model.app.write_session_if_needed(&model.deck);
    assert!(session(&a).selection.is_none());
    close(saved(&a)[0].start, 0.2, 1e-6);
}

#[test]
fn asking_choosing_and_undoing() {
    let a = make_project("d");
    let mut model = Model::new();
    model.open(&a);
    model.deck.seek(0.5);
    model.app.add_mark(&mut model.deck);
    let id = model.app.selected_mark_id().unwrap().to_string();
    assert_eq!(model.app.state_of(&model.app.marks()[0]), MarkState::Fresh);

    model.app.request(&id);
    assert_eq!(model.app.state_of(&model.app.marks()[0]), MarkState::Requested);
    assert!(model.app.request_text(&id).unwrap().korean().contains(&id));

    model.app.click_to(0.9, &mut model.deck); // moving the playhead keeps the spot open, but keys no longer act on it
    assert_eq!(model.app.selected_mark_id(), Some(id.as_str()));
    assert!(!model.app.mark_focused());
    model.select(Some(&id));
    assert!(model.app.mark_focused());

    model.app.choose(None, Some(&id)); // keep the original
    assert_eq!(model.app.state_of(&model.app.marks()[0]), MarkState::KeptOriginal);
    model.app.clear_choice(&id);
    assert_eq!(model.app.state_of(&model.app.marks()[0]), MarkState::Requested);

    model.app.flush(&model.deck);
    let s = saved(&a)[0].clone();
    assert!(s.requested.is_some());
    assert_eq!(s.status, "open");
}

#[test]
fn arrow_keys_step_through_markers_in_list_order() {
    let d = make_project("arrows");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.5, "open", None), ("m3", 0.8, 0.9, "open", None)]);
    let mut model = Model::new();
    model.open(&d);
    let open = |m: &Model| m.app.selected_mark_id().map(str::to_string);
    model.app.seek(0.45, &mut model.deck);
    model.app.open_adjacent_mark(1, &mut model.deck); // none open: the first at or after the playhead
    assert_eq!(open(&model).as_deref(), Some("m2"));
    assert!(model.app.mark_focused()); // Delete and ← → act on the marker opened
    model.app.open_adjacent_mark(1, &mut model.deck);
    assert_eq!(open(&model).as_deref(), Some("m3"));
    model.app.open_adjacent_mark(1, &mut model.deck); // the last one stays
    assert_eq!(open(&model).as_deref(), Some("m3"));
    for _ in 0..3 {
        model.app.open_adjacent_mark(-1, &mut model.deck);
    }
    assert_eq!(open(&model).as_deref(), Some("m1"));
    model.select(None);
    model.app.seek(0.95, &mut model.deck);
    model.app.open_adjacent_mark(1, &mut model.deck); // nothing after the playhead: nothing opens
    assert_eq!(open(&model), None);
    model.app.open_adjacent_mark(-1, &mut model.deck); // none open: the last one before the playhead
    assert_eq!(open(&model).as_deref(), Some("m3"));
    model.app.close_mark(&mut model.deck);
    model.app.seek(0.6, &mut model.deck);
    model.app.open_adjacent_mark(-1, &mut model.deck);
    assert_eq!(open(&model).as_deref(), Some("m2"));
    model.select(Some("m3"));
    model.app.close_mark(&mut model.deck); // the playhead is at m3's start
    model.app.open_adjacent_mark(1, &mut model.deck);
    assert_eq!(open(&model).as_deref(), Some("m3"));
    // Esc: back to the list with the loop and the selection off
    model.app.set_looping(true, &mut model.deck);
    model.app.close_mark(&mut model.deck);
    assert_eq!(open(&model), None);
    assert!(!model.looping());
    assert!(!model.app.mark_focused());
}

#[test]
fn a_deleted_marker_comes_back_with_everything_it_had() {
    let d = make_project("undo");
    let mut model = Model::new();
    model.open(&d);
    model.deck.seek(0.05);
    model.app.add_mark(&mut model.deck);
    let earlier = model.app.selected_mark_id().unwrap().to_string();
    model.app.set_selection(Some((0.2, 0.4)), &mut model.deck);
    model.app.set_selection_band(Some((2000.0, 6000.0)), &mut model.deck);
    model.app.add_mark(&mut model.deck);
    let id = model.app.selected_mark_id().unwrap().to_string();
    model.app.update_mark(&id, |m| {
        m.note = "칙 소리\n둘째 줄".into();
        m.requested = Some(iso::now());
        m.amount = MarkAmount::Hard;
        m.chosen_candidate_id = Some("original".into());
        m.status = "resolved".into();
    });
    model.deck.seek(0.8);
    model.app.add_mark(&mut model.deck);
    let before = model.app.mark(&id).unwrap().clone();
    assert_eq!(model.app.mark_name(&before).korean(), "칙 소리"); // the memo's first line names it

    model.select(Some(&id));
    model.app.delete_mark(&id, &mut model.deck);
    assert!(model.app.mark(&id).is_none());
    assert_eq!(model.app.selected_mark_id(), None);
    assert_eq!(model.app.deleted_mark().map(|d| d.number), Some(2));
    assert_eq!(model.app.deleted_mark().map(|d| d.title.korean()).as_deref(), Some("칙 소리"));
    assert_eq!(model.app.undo_name(), Some("마커 삭제"));

    model.app.undo_step(&mut model.deck); // Ctrl+Z
    assert_eq!(model.app.mark(&id), Some(&before)); // memo, band, request, strength: all of it
    assert_eq!(mark_ids(&model.app)[0..2], [earlier.clone(), id.clone()]); // back in its place, between the others
    assert_eq!(model.app.selected_mark_id(), Some(id.as_str())); // it was open, so it opens again
    assert!(model.app.deleted_mark().is_none());
    model.app.redo_step(&mut model.deck);
    assert!(model.app.mark(&id).is_none());

    model.app.undo_delete(&mut model.deck); // 되돌리기 on the panel
    assert_eq!(model.app.mark(&id), Some(&before));
    assert!(model.app.can_redo()); // it went through Ctrl+Z: redo deletes it again
    // another step of this list after the delete (none of the marker's fields): the panel puts it back directly,
    // and Ctrl+Z then has nothing left that would delete it again. (On the Mac that step is the shell's typing,
    // another target of its UndoManager; here the shell keeps its own text undo, so a step of the list stands in.)
    model.app.delete_mark(&id, &mut model.deck);
    model.app.undo.register("Typing", Step::FindingsDelta { ids: BTreeSet::new(), dismissed: false });
    model.app.undo_delete(&mut model.deck);
    assert_eq!(model.app.mark(&id), Some(&before));
    assert_ne!(model.app.undo_name(), Some("마커 삭제"));
    assert!(!model.app.can_undo()); // no stale marker step left in Ctrl+Z
    model.app.flush(&model.deck);
    assert_eq!(saved(&d).iter().find(|m| m.id == id).map(|m| m.note.as_str()), Some("칙 소리\n둘째 줄"));

    // the open marker's loop ends with it
    model.select(Some(&id));
    model.app.set_looping(true, &mut model.deck);
    model.app.delete_mark(&id, &mut model.deck);
    assert!(!model.looping());
    model.app.undo_step(&mut model.deck);

    // two markers on the same start: the first one comes back first (its number and ↑/↓ place)
    model.app.set_selection(Some((0.2, 0.4)), &mut model.deck);
    model.app.set_selection_band(Some((500.0, 900.0)), &mut model.deck);
    model.app.add_mark(&mut model.deck);
    let twin = model.app.selected_mark_id().unwrap().to_string();
    let order = mark_ids(&model.app);
    assert_eq!(order.iter().position(|x| *x == id).unwrap() + 1, order.iter().position(|x| *x == twin).unwrap());
    model.app.delete_mark(&id, &mut model.deck);
    model.app.undo_step(&mut model.deck);
    assert_eq!(mark_ids(&model.app), order);
    assert_eq!(model.app.selected_mark_id(), Some(twin.as_str())); // it was not open: the open one stays

    // reopening the same song keeps Ctrl+Z; another song does not get this song's marker back
    model.app.delete_mark(&id, &mut model.deck);
    model.open(&d);
    assert!(model.app.deleted_mark().is_some());
    assert!(model.app.can_undo());
    let other = make_project("other");
    model.open(&other);
    assert!(model.app.deleted_mark().is_none());
    assert!(!model.app.can_undo());
}

#[test]
fn batch_delete_marks_undo_and_redo_in_one_step() {
    let d = make_project("batch-del");
    write_marks5(
        &d,
        &[("m1", 0.1, 0.2, "open", None), ("m2", 0.3, 0.4, "open", None), ("m3", 0.5, 0.6, "open", None), ("m4", 0.7, 0.8, "open", None)],
    );
    let mut model = Model::new();
    model.open(&d);
    let original = mark_ids(&model.app);
    model.select(Some("m2"));
    model.app.delete_marks(&["m3".into(), "m2".into(), "m2".into(), "missing".into()], &mut model.deck);
    assert_eq!(mark_ids(&model.app), ["m1", "m4"]);
    assert_eq!(model.app.selected_mark_id(), None);
    assert_eq!(model.app.deleted_mark().map(|x| x.count()), Some(2));
    assert_eq!(model.app.undo_name(), Some("마커 삭제"));

    assert!(model.app.undo_step(&mut model.deck));
    assert_eq!(mark_ids(&model.app), original);
    assert!(model.app.deleted_mark().is_none());

    assert!(model.app.redo_step(&mut model.deck));
    assert_eq!(mark_ids(&model.app), ["m1", "m4"]);

    model.app.undo_delete(&mut model.deck);
    assert_eq!(mark_ids(&model.app), original);
}

#[test]
fn batch_redo_skips_externally_readded_mark() {
    let d = make_project("batch-redo-skip");
    write_marks5(
        &d,
        &[("m1", 0.1, 0.2, "open", None), ("m2", 0.3, 0.4, "open", None), ("m3", 0.5, 0.6, "open", None)],
    );
    let mut model = Model::new();
    model.open(&d);
    model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck);
    assert_eq!(mark_ids(&model.app), ["m3"]);

    // Externally re-add m2 with updated note before Undo runs.
    let mut readded = super::marks::blank_mark("m2", 0.35, 0.45, MarkKind::Beat);
    readded.note = "external update".into();
    model.app.marks.insert(0, readded);
    model.app.save_marks();

    assert!(model.app.undo_step(&mut model.deck));
    assert_eq!(model.app.mark("m2").map(|m| m.note.as_str()), Some("external update"));
    assert!(model.app.mark("m1").is_some());

    // Redo must delete only m1 (actually restored by Undo), never the externally updated m2.
    assert!(model.app.redo_step(&mut model.deck));
    assert!(model.app.mark("m1").is_none());
    assert_eq!(model.app.mark("m2").map(|m| m.note.as_str()), Some("external update"));
    assert!(model.app.mark("m3").is_some());
}

#[test]
fn batch_redo_preserves_unpolled_disk_readd_and_post_undo_edit() {
    // Timing A: disk re-adds m2 with external note before Undo runs (no poll beforehand).
    let d1 = make_project("batch-redo-disk-a");
    write_marks5(
        &d1,
        &[("m1", 0.1, 0.2, "open", None), ("m2", 0.3, 0.4, "open", None), ("m3", 0.5, 0.6, "open", None)],
    );
    let mut m = Model::new();
    m.open(&d1);
    m.app.delete_marks(&["m1".into(), "m2".into()], &mut m.deck);
    let mut ext = saved_marks(&d1);
    let mut readded = super::marks::blank_mark("m2", 0.3, 0.4, MarkKind::Noise);
    readded.note = "external-B".into();
    ext.marks.insert(0, readded);
    d1.write("marks.json", &serde_json::to_string(&ext).unwrap());

    assert!(m.app.undo_step(&mut m.deck));
    assert_eq!(m.app.mark("m2").map(|x| x.note.as_str()), Some("external-B"));
    assert!(m.app.mark("m1").is_some());
    assert!(m.app.redo_step(&mut m.deck));
    assert!(m.app.mark("m1").is_none());
    assert_eq!(m.app.mark("m2").map(|x| x.note.as_str()), Some("external-B"));
    assert!(m.app.mark("m3").is_some());

    // Timing B: Undo runs first, then disk edits m2 before Redo (both unpolled and polled).
    for polled in [false, true] {
        let d2 = make_project(if polled { "batch-redo-disk-b-polled" } else { "batch-redo-disk-b-unpolled" });
        write_marks5(
            &d2,
            &[("m1", 0.1, 0.2, "open", None), ("m2", 0.3, 0.4, "open", None), ("m3", 0.5, 0.6, "open", None)],
        );
        let mut model = Model::new();
        model.open(&d2);
        model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck);
        assert!(model.app.undo_step(&mut model.deck));
        let mut disk = saved_marks(&d2);
        disk.marks.iter_mut().find(|x| x.id == "m2").unwrap().note = "post-undo-edit".into();
        d2.write("marks.json", &serde_json::to_string(&disk).unwrap());
        if polled {
            model.poll();
        }
        assert!(model.app.redo_step(&mut model.deck));
        assert!(model.app.mark("m1").is_none());
        assert_eq!(model.app.mark("m2").map(|x| x.note.as_str()), Some("post-undo-edit"));
        assert!(model.app.mark("m3").is_some());
    }
}

#[test]
fn batch_delete_undo_bar_reopens_actual_open_mark_and_reports_true_delta() {
    let d = make_project("batch-delta-open");
    write_marks5(
        &d,
        &[("m1", 0.1, 0.2, "open", None), ("m2", 0.3, 0.4, "open", None), ("m3", 0.5, 0.6, "open", None)],
    );
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m2"));
    let first = model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck).unwrap();
    assert_eq!(first.count(), 2);
    assert_eq!(first.open_id.as_deref(), Some("m2"));

    // No-op deletes return None without reusing the previous delete result.
    assert!(model.app.delete_marks(&[], &mut model.deck).is_none());
    assert!(model.app.delete_marks(&["missing".into()], &mut model.deck).is_none());

    // An intervening field edit drops Ctrl+Z priority; UndoDelete banner still reopens m2 (not m1).
    model.app.set_mark_timing("m3", 0.55, 0.65, &mut model.deck);
    model.app.undo_delete(&mut model.deck);
    assert_eq!(model.app.selected_mark_id(), Some("m2"));

    // Unpolled external edit of m2 before DeleteMarks([m1, m2]) leaves m2 surviving and reports count=1.
    let mut disk = saved_marks(&d);
    disk.marks.iter_mut().find(|x| x.id == "m2").unwrap().note = "kept-external".into();
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());
    let second = model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck).unwrap();
    assert_eq!(second.count(), 1);
    assert!(model.app.mark("m1").is_none());
    assert_eq!(model.app.mark("m2").map(|x| x.note.as_str()), Some("kept-external"));
}

#[test]
fn delete_marks_clears_band_solo_and_active_fix_playback() {
    let d = make_project("delete-playback");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.4, 0.6, "open", None)]);
    write_candidates(&d, &[("b1", Some(1), Some("m2"))], &[]);
    let mut model = Model::new();
    model.open(&d);

    // Band solo on deleted marker clears app band state (and pushes None to deck via apply_band).
    model.app.update_mark("m2", |m| {
        m.fmin = Some(900.0);
        m.fmax = Some(4000.0);
    });
    model.select(Some("m2"));
    model.app.toggle_band_solo(&mut model.deck);
    assert!(model.app.band_solo);
    assert!(model.app.solo_band().is_some());
    model.app.press_digit(1, &mut model.deck);
    assert_eq!(model.app.active_slot(), 1);
    model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck);
    assert!(!model.app.band_solo);
    assert!(model.app.solo_band().is_none());
    assert_eq!(model.app.active_slot(), 0);
}

#[test]
fn answers_to_counts_only_fixes_created_at_or_after_request() {
    let d = make_project("answers-to");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None)]);
    write_candidates(&d, &[("old", Some(1), Some("m1"))], &[]);
    let mut model = Model::new();
    model.open(&d);
    model.app.update_mark("m1", |m| m.requested = Some("2026-12-01T00:00:00.000+09:00".into()));
    assert_eq!(model.app.answers_to(&model.app.marks()[0]), 0);

    let mut fresh = model.app.candidates[0].clone();
    fresh.id = "new".into();
    fresh.created = Some("2026-12-01T00:00:00.000+09:00".into());
    model.app.candidates.push(fresh);
    assert_eq!(model.app.answers_to(&model.app.marks()[0]), 1);
}

#[test]
fn set_master_settings_rolls_back_when_app_json_write_fails() {
    let d = make_project("master-settings-fail");
    let mut model = Model::new();
    model.open(&d);
    let mut initial = model.app.master_settings();
    initial.target = -14.0;
    assert!(model.app.set_master_settings(initial));
    // Replace app.json with a directory so atomic write rename fails across platforms without root privileges.
    let app_json = d.join("app.json");
    std::fs::remove_file(&app_json).unwrap();
    std::fs::create_dir(&app_json).unwrap();

    let mut next = model.app.master_settings();
    next.target = -11.0;
    assert!(!model.app.set_master_settings(next));
    assert_eq!(model.app.master_settings().target, -14.0);
    std::fs::remove_dir(&app_json).unwrap();
}

#[test]
fn multilevel_local_undo_redo_succeeds_across_updated_timestamps() {
    let d = make_project("multilevel-redo-local");
    write_marks5(
        &d,
        &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None), ("m3", 1.0, 1.1, "open", None)],
    );
    let mut model = Model::new();
    model.open(&d);
    model.app.set_mark_timing("m2", 0.61, 0.81, &mut model.deck);
    model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck);
    std::thread::sleep(std::time::Duration::from_millis(5));
    assert!(model.app.undo_step(&mut model.deck));
    std::thread::sleep(std::time::Duration::from_millis(5));
    assert!(model.app.undo_step(&mut model.deck));
    std::thread::sleep(std::time::Duration::from_millis(5));
    assert!(model.app.redo_step(&mut model.deck));
    std::thread::sleep(std::time::Duration::from_millis(5));
    assert!(model.app.redo_step(&mut model.deck));
    assert_eq!(mark_ids(&model.app), ["m3"]);
    assert!(!model.app.can_redo());

    // Single delete variant too.
    let d2 = make_project("multilevel-redo-single");
    write_marks5(
        &d2,
        &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None), ("m3", 1.0, 1.1, "open", None)],
    );
    let mut m = Model::new();
    m.open(&d2);
    m.app.set_mark_timing("m2", 0.61, 0.81, &mut m.deck);
    m.app.delete_mark("m2", &mut m.deck);
    std::thread::sleep(std::time::Duration::from_millis(5));
    assert!(m.app.undo_step(&mut m.deck));
    std::thread::sleep(std::time::Duration::from_millis(5));
    assert!(m.app.undo_step(&mut m.deck));
    std::thread::sleep(std::time::Duration::from_millis(5));
    assert!(m.app.redo_step(&mut m.deck));
    std::thread::sleep(std::time::Duration::from_millis(5));
    assert!(m.app.redo_step(&mut m.deck));
    assert_eq!(mark_ids(&m.app), ["m1", "m3"]);
    assert!(!m.app.can_redo());
}

#[test]
fn duplicate_id_external_records_are_never_lost_by_redo_or_delete() {
    for polled in [false, true] {
        let d = make_project(if polled { "dup-id-polled" } else { "dup-id-unpolled" });
        write_marks5(
            &d,
            &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None), ("m3", 1.0, 1.1, "open", None)],
        );
        let mut model = Model::new();
        model.open(&d);
        model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck);
        assert!(model.app.undo_step(&mut model.deck));

        let mut disk = saved_marks(&d);
        let mut dup = super::marks::blank_mark("m2", 0.76, 0.88, MarkKind::Noise);
        dup.note = "external-duplicate".into();
        disk.marks.push(dup);
        d.write("marks.json", &serde_json::to_string(&disk).unwrap());
        if polled {
            model.poll();
        }
        assert!(model.app.redo_step(&mut model.deck));
        assert!(model.app.mark("m1").is_none());
        let m2s: Vec<_> = model.app.marks().iter().filter(|m| m.id == "m2").collect();
        assert_eq!(m2s.len(), 2);
        assert!(m2s.iter().any(|m| m.note == "external-duplicate"));

        // Direct delete on the ambiguous duplicate ID group must be a safe no-op.
        assert!(model.app.delete_marks(&["m2".into()], &mut model.deck).is_none());
        assert_eq!(model.app.marks().iter().filter(|m| m.id == "m2").count(), 2);

        // Undo restores m1 while keeping both m2 entries.
        assert!(model.app.undo_step(&mut model.deck));
        assert!(model.app.mark("m1").is_some());
        assert_eq!(model.app.marks().iter().filter(|m| m.id == "m2").count(), 2);
    }
}

#[test]
fn ordinary_delete_does_not_count_or_resurrect_unpolled_external_deletion() {
    let d = make_project("ext-delete-delta");
    write_marks5(
        &d,
        &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None), ("m3", 1.0, 1.1, "open", None)],
    );
    let mut model = Model::new();
    model.open(&d);

    let mut disk = saved_marks(&d);
    disk.marks.retain(|m| m.id != "m2");
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());

    let del = model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck).unwrap();
    assert_eq!(del.count(), 1);
    assert_eq!(mark_ids(&model.app), ["m3"]);

    assert!(model.app.undo_step(&mut model.deck));
    assert_eq!(mark_ids(&model.app), ["m1", "m3"]);
}

#[test]
fn verify_master_settings_on_disk_detects_external_change_and_reloads() {
    let d = make_project("master-verify-disk");
    let mut model = Model::new();
    model.open(&d);
    let mut approved = model.app.master_settings();
    approved.target = -14.0;
    assert!(model.app.set_master_settings(approved.clone()));
    assert!(model.app.verify_master_settings_on_disk(Some(&approved)).is_ok());

    let mut disk_file = settings(&d);
    let mut changed = approved.clone();
    changed.target = -11.0;
    disk_file.master = Some(changed);
    d.write("app.json", &serde_json::to_string(&disk_file).unwrap());

    assert_eq!(
        model.app.verify_master_settings_on_disk(Some(&approved)),
        Err("master_settings_changed")
    );
    assert_eq!(model.app.master_settings().target, -11.0);
}

#[test]
fn deleting_marker_cancels_pending_spare_listen_and_undo_requeues_render() {
    let d = make_project("spare-and-render");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None)]);
    write_candidates(&d, &[("s1", None, Some("m2"))], &[]);
    let mut model = Model::new();
    model.open(&d);

    // Queue a spare-slot listen for m2, then delete m2 before slot_loaded completes.
    model.app.listen_to(Some("s1"), Some("m2"), Some(false), true, &mut model.deck);
    model.app.delete_mark("m2", &mut model.deck);
    assert!(model.app.spare_listen.is_none());
    model.app.slot_loaded(SPARE_SLOT, "candidates/s1.wav", &mut model.deck);
    assert_eq!(model.app.active_slot(), 0);

    // Queue a card render on m1 while busy, delete m1, then undo: render must be re-scheduled.
    model.app.update_mark("m1", |m| {
        m.chain = Some(vec![crate::model::ChainCard::new("denoise", true, 0.6)]);
    });
    model.app.rendering_mark_id = Some("other".into());
    model.app.schedule_render("m1");
    model.app.take_engine_requests();
    assert!(model.app.render_again.iter().any(|x| x == "m1"));
    model.app.delete_mark("m1", &mut model.deck);
    assert!(!model.app.render_again.iter().any(|x| x == "m1"));
    model.app.render_finished("other", true, "", &mut model.deck);
    assert!(model.app.undo_step(&mut model.deck));
    let reqs = model.app.take_engine_requests();
    assert!(reqs.iter().any(|r| matches!(r, super::EngineRequest::Render { mark_id, .. } if mark_id == "m1")));
}

#[test]
fn short_mark_range_clears_active_band_solo() {
    let d = make_project("short-range-band");
    let mut model = Model::new();
    model.open(&d);
    model.app.set_selection(Some((0.1, 0.5)), &mut model.deck);
    model.app.set_selection_band(Some((900.0, 4000.0)), &mut model.deck);
    model.app.toggle_band_solo(&mut model.deck);
    assert!(model.app.band_solo);
    model.app.mark_range(0.30, 0.32, &mut model.deck);
    assert!(!model.app.band_solo);
    assert!(model.app.solo_band().is_none());
}

#[test]
fn mixed_timing_replay_preserves_externally_edited_mark_and_blocks_subsequent_delete() {
    for polled in [false, true] {
        let d = make_project(if polled { "mixed-replay-polled" } else { "mixed-replay-unpolled" });
        write_marks5(
            &d,
            &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None), ("m3", 1.0, 1.1, "open", None)],
        );
        let mut model = Model::new();
        model.open(&d);
        model.app.set_mark_timing("m2", 0.61, 0.81, &mut model.deck);
        model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck);
        assert!(model.app.undo_step(&mut model.deck));
        assert!(model.app.undo_step(&mut model.deck));

        let mut disk = saved_marks(&d);
        let b = disk.marks.iter_mut().find(|m| m.id == "m2").unwrap();
        b.start = 0.75;
        b.end = 0.95;
        b.updated = "2099-01-01T00:00:00.000+09:00".into();
        d.write("marks.json", &serde_json::to_string(&disk).unwrap());
        if polled {
            model.poll();
        }
        assert!(model.app.redo_step(&mut model.deck));
        let b_after_timing = model.app.mark("m2").unwrap();
        close(b_after_timing.start, 0.75, 1e-6);
        close(b_after_timing.end, 0.95, 1e-6);

        assert!(model.app.redo_step(&mut model.deck));
        assert!(model.app.mark("m1").is_none());
        let b_after_del = model.app.mark("m2").unwrap();
        close(b_after_del.start, 0.75, 1e-6);
        close(b_after_del.end, 0.95, 1e-6);
        assert!(model.app.mark("m3").is_some());
    }

    // External note-only change also blocks timing replay from overwriting range.
    let d_note = make_project("mixed-replay-note");
    write_marks5(&d_note, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None)]);
    let mut model = Model::new();
    model.open(&d_note);
    model.app.set_mark_timing("m2", 0.61, 0.81, &mut model.deck);
    assert!(model.app.undo_step(&mut model.deck));
    let mut disk = saved_marks(&d_note);
    disk.marks.iter_mut().find(|m| m.id == "m2").unwrap().note = "external-note".into();
    d_note.write("marks.json", &serde_json::to_string(&disk).unwrap());
    model.poll();
    assert!(model.app.redo_step(&mut model.deck));
    let b = model.app.mark("m2").unwrap();
    close(b.start, 0.5, 1e-6);
    assert_eq!(b.note, "external-note");

    // Local non-undo SetNote before Undo still allows timing Undo to succeed.
    let d_local = make_project("mixed-replay-local-note");
    write_marks5(&d_local, &[("m2", 0.5, 0.6, "open", None)]);
    let mut m = Model::new();
    m.open(&d_local);
    m.app.set_mark_timing("m2", 0.61, 0.81, &mut m.deck);
    m.app.set_note("m2", "local note");
    assert!(m.app.undo_step(&mut m.deck));
    close(m.app.mark("m2").unwrap().start, 0.5, 1e-6);
    assert_eq!(m.app.mark("m2").unwrap().note, "local note");
}

#[test]
fn set_master_settings_checked_rejects_conflict_preserves_unrelated_fields_and_unreadable_file() {
    let d = make_project("master-settings-checked");
    let mut model = Model::new();
    model.open(&d);
    let mut initial = model.app.master_settings();
    initial.target = -14.0;
    assert!(model.app.set_master_settings_checked(initial.clone(), None).is_ok());

    // External writer changes master.target, lyrics_offset, and adds an extra extension field.
    let raw_conflict = serde_json::json!({
        "schema_version": 1,
        "lyrics_offset": 2.4,
        "master": {
            "denoise": false, "soften": false, "polish": false,
            "loudness": true, "target": -11.0, "ceiling": -1.0,
            "loudness_mode": "gain", "lra": 11.0
        },
        "custom_ext": {"keep": true}
    });
    d.write("app.json", &raw_conflict.to_string());
    let mut edited = initial.clone();
    edited.denoise = true;
    assert_eq!(
        model.app.set_master_settings_checked(edited.clone(), Some(&initial)),
        Err("master_settings_changed")
    );
    let on_disk: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(d.join("app.json")).unwrap()).unwrap();
    assert_eq!(on_disk["master"]["target"], -11.0);
    assert_eq!(on_disk["lyrics_offset"], 2.4);
    assert_eq!(on_disk["custom_ext"]["keep"], true);

    // Matching expected preserves unrelated fields added externally on disk.
    let raw_match = serde_json::json!({
        "schema_version": 1,
        "lyrics_offset": 2.4,
        "master": {
            "denoise": false, "soften": false, "polish": false,
            "loudness": true, "target": -14.0, "ceiling": -1.0,
            "loudness_mode": "gain", "lra": 11.0
        },
        "custom_ext": {"keep": true}
    });
    d.write("app.json", &raw_match.to_string());
    model.poll();
    assert!(model.app.set_master_settings_checked(edited, Some(&initial)).is_ok());
    let saved_json: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(d.join("app.json")).unwrap()).unwrap();
    assert_eq!(saved_json["master"]["denoise"], true);
    assert_eq!(saved_json["lyrics_offset"], 2.4);
    assert_eq!(saved_json["custom_ext"]["keep"], true);

    // Corrupt app.json is refused without overwriting.
    d.write("app.json", "{broken");
    assert_eq!(
        model.app.set_master_settings_checked(initial.clone(), Some(&initial)),
        Err("app_json_unreadable")
    );
    assert_eq!(std::fs::read_to_string(d.join("app.json")).unwrap(), "{broken");
}

#[test]
fn delete_marks_checked_rejects_stale_revision_including_keep_and_chain() {
    let d = make_project("delete-checked-rev");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None)]);
    let mut model = Model::new();
    model.open(&d);
    let rev = super::marks::mark_revision(model.app.mark("m2").unwrap());
    let mut revs = std::collections::BTreeMap::new();
    revs.insert("m2".into(), rev.clone());

    let mut disk = saved_marks(&d);
    disk.marks.iter_mut().find(|m| m.id == "m2").unwrap().keep = vec!["timing".into()];
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());
    assert_eq!(
        model.app.delete_marks_checked(&["m2".into()], Some(&revs), &mut model.deck),
        Err("marks_changed")
    );
    assert!(model.app.mark("m2").is_some());

    let rev_after_keep = super::marks::mark_revision(model.app.mark("m2").unwrap());
    revs.insert("m2".into(), rev_after_keep);
    let mut disk2 = saved_marks(&d);
    disk2.marks.iter_mut().find(|m| m.id == "m2").unwrap().chain = Some(vec![crate::model::ChainCard::new("denoise", true, 0.4)]);
    d.write("marks.json", &serde_json::to_string(&disk2).unwrap());
    assert_eq!(
        model.app.delete_marks_checked(&["m2".into()], Some(&revs), &mut model.deck),
        Err("marks_changed")
    );
    assert!(model.app.mark("m2").is_some());

    let rev_after_chain = super::marks::mark_revision(model.app.mark("m2").unwrap());
    revs.insert("m2".into(), rev_after_chain);
    let deleted = model.app.delete_marks_checked(&["m2".into()], Some(&revs), &mut model.deck).unwrap();
    assert_eq!(deleted.map(|x| x.count()), Some(1));
    assert!(model.app.mark("m2").is_none());
}

#[test]
fn reconcile_missing_marks_file_treats_marks_as_deleted_without_recreating_file() {
    let d = make_project("missing-marks-file");
    write_marks5(
        &d,
        &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None), ("m3", 1.0, 1.1, "open", None)],
    );
    let mut model = Model::new();
    model.open(&d);
    std::fs::remove_file(d.join("marks.json")).unwrap();
    assert!(model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck).is_none());
    assert!(!d.join("marks.json").exists());
    assert!(model.app.marks().is_empty());

    // Moving away an unreadable marks.json still recovers the in-memory marks.
    let d2 = make_project("recover-unreadable-marks");
    write_marks5(&d2, &[("m1", 0.1, 0.2, "open", None)]);
    let mut m2 = Model::new();
    m2.open(&d2);
    d2.write("marks.json", "{corrupt");
    m2.poll();
    assert!(m2.app.marks_unreadable);
    std::fs::remove_file(d2.join("marks.json")).unwrap();
    m2.poll();
    assert!(!m2.app.marks_unreadable);
    assert!(d2.join("marks.json").exists());
    assert_eq!(mark_ids(&m2.app), ["m1"]);
}

#[test]
fn undo_reschedules_queued_replacement_render_even_when_old_candidate_exists() {
    let d = make_project("requeue-replacement-render");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None), ("m3", 1.0, 1.1, "open", None)]);
    write_candidates(&d, &[("cards-m2", Some(1), Some("m2"))], &[]);
    let mut model = Model::new();
    model.open(&d);

    model.app.update_mark("m2", |m| {
        m.chain = Some(vec![crate::model::ChainCard::new("denoise", true, 0.8)]);
    });
    model.app.rendering_mark_id = Some("m1".into());
    model.app.schedule_render("m2");
    model.app.take_engine_requests();
    assert!(model.app.render_again.iter().any(|x| x == "m2"));

    model.app.delete_marks(&["m2".into(), "m3".into()], &mut model.deck);
    assert!(!model.app.render_again.iter().any(|x| x == "m2"));
    model.app.render_finished("m1", true, "", &mut model.deck);

    assert!(model.app.undo_step(&mut model.deck));
    let reqs = model.app.take_engine_requests();
    assert!(reqs.iter().any(|r| matches!(r, super::EngineRequest::Render { mark_id, .. } if mark_id == "m2")));

    // All-off queued removal render also re-schedules on Undo.
    model.app.render_finished("m2", true, "", &mut model.deck);
    model.app.update_mark("m2", |m| {
        m.chain = Some(vec![crate::model::ChainCard::new("denoise", false, 0.8)]);
    });
    model.app.rendering_mark_id = Some("m1".into());
    model.app.schedule_render("m2");
    model.app.take_engine_requests();
    model.app.delete_mark("m2", &mut model.deck);
    model.app.render_finished("m1", true, "", &mut model.deck);
    assert!(model.app.undo_step(&mut model.deck));
    let reqs2 = model.app.take_engine_requests();
    assert!(reqs2.iter().any(|r| matches!(r, super::EngineRequest::Render { mark_id, .. } if mark_id == "m2")));
}

#[test]
fn listening_to_already_open_mark_resets_deck_band_solo() {
    let d = make_project("listen-resets-band");
    write_marks5(&d, &[("m2", 0.5, 0.6, "open", None)]);
    write_candidates(&d, &[("fix1", Some(1), Some("m2"))], &[]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m2"));
    model.app.set_selection(Some((0.1, 0.4)), &mut model.deck);
    model.app.set_selection_band(Some((900.0, 4000.0)), &mut model.deck);
    model.app.toggle_band_solo(&mut model.deck);
    assert!(model.app.band_solo);
    assert!(model.deck.player().soloed_band().is_some());

    model.app.listen_to(Some("fix1"), Some("m2"), None, true, &mut model.deck);
    assert!(!model.app.band_solo);
    assert!(model.app.solo_band().is_none());
    assert!(model.deck.player().soloed_band().is_none());
}

#[test]
fn fresh_noise_mark_reports_has_chain_false_despite_default_declick_card() {
    let d = make_project("has-chain-state");
    let mut model = Model::new();
    model.open(&d);
    model.app.set_selection(Some((0.2, 0.3)), &mut model.deck);
    model.app.add_mark(&mut model.deck);
    let state = model.app.state_json(&model.deck);
    assert_eq!(state["marks"][0]["has_chain"], serde_json::json!(false));
    let cards = state["open_mark"]["cards"].as_array().unwrap();
    assert!(cards.iter().any(|c| c["kind"] == "declick" && c["active"] == true));

    let id = state["marks"][0]["id"].as_str().unwrap().to_string();
    model.app.set_card(&id, CardKind::Denoise, &super::marks::CardChange { on: Some(true), ..Default::default() }, false);
    let updated = model.app.state_json(&model.deck);
    assert_eq!(updated["marks"][0]["has_chain"], serde_json::json!(true));
}

#[test]
fn the_list_counts_what_waits_and_opens_the_next_to_choose() {
    let d = make_project("counts");
    write_marks5(
        &d,
        &[("m1", 0.1, 0.1, "open", None), ("m2", 0.2, 0.2, "open", None), ("m3", 0.3, 0.3, "resolved", Some("original")), ("m4", 0.4, 0.4, "resolved", Some("gone")), ("m5", 0.5, 0.5, "open", None), ("m6", 0.6, 0.6, "resolved", Some("c6"))],
    );
    write_candidates(&d, &[("c2", Some(1), Some("m2")), ("c5", Some(2), Some("m5")), ("c6", Some(3), Some("m6"))], &[]);
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(model.app.candidates().len(), 3);
    model.app.request("m1");
    assert_eq!(model.app.state_of(&model.app.marks()[3]), MarkState::ChosenMissing); // its chosen fix was removed
    assert_eq!(model.app.mark_counts(), MarkCounts { to_choose: 3, waiting: 1, done: 2 });
    let next = |m: &Model, after: Option<&str>| m.app.next_to_choose(after).map(|x| x.id.clone());
    assert_eq!(next(&model, None).as_deref(), Some("m2"));
    for want in ["m2", "m4", "m5", "m2"] {
        model.app.open_next_to_choose(&mut model.deck); // wraps around
        assert_eq!(model.app.selected_mark_id(), Some(want));
    }
    model.app.choose(Some("c2"), Some("m2"));
    assert_eq!(model.app.mark_counts(), MarkCounts { to_choose: 2, waiting: 1, done: 3 });
    assert_eq!(next(&model, None).as_deref(), Some("m4"));
    assert_eq!(next(&model, Some("m5")).as_deref(), Some("m4")); // wraps around, past the one chosen
    assert!(!model.app.is_finished(&model.app.marks()[3].clone())); // a removed choice waits again
    assert!(model.app.is_finished(&model.app.marks()[2].clone()));
    model.app.choose(None, Some("m4"));
    assert_eq!(next(&model, Some("m5")), None); // the open one itself is not "next"
    assert_eq!(next(&model, None).as_deref(), Some("m5"));
}

#[test]
fn marking_the_same_spot_again_opens_the_marker_there() {
    let d = make_project("dupe");
    let mut model = Model::new();
    model.open(&d);
    let sel = |m: &mut Model, a: f64, b: f64| m.app.set_selection(Some((a, b)), &mut m.deck);
    sel(&mut model, 0.2, 0.4);
    model.app.add_mark(&mut model.deck);
    let first = model.app.selected_mark_id().unwrap().to_string();
    model.select(None);
    sel(&mut model, 0.2, 0.4);
    model.app.add_mark(&mut model.deck);
    assert_eq!(model.app.marks().len(), 1);
    assert_eq!(model.app.selected_mark_id(), Some(first.as_str()));
    assert_eq!(model.app.selection(), None);
    model.select(None);
    model.app.seek(0.7, &mut model.deck);
    model.app.add_mark(&mut model.deck); // a point
    let point = model.app.selected_mark_id().unwrap().to_string();
    model.app.add_mark(&mut model.deck); // again: it opens, the playhead stays
    assert_eq!(model.app.selected_mark_id(), Some(point.as_str()));
    close(model.deck.cursor(), 0.7, 1e-6);
    model.app.add_mark(&mut model.deck);
    assert_eq!(model.app.marks().len(), 2);
    sel(&mut model, 0.2, 0.4); // the same range with a band is another spot
    model.app.set_selection_band(Some((1000.0, 3000.0)), &mut model.deck);
    model.app.add_mark(&mut model.deck);
    assert_eq!(model.app.marks().len(), 3);
    model.select(None);
    sel(&mut model, 0.205, 0.405); // within 10 ms on both ends: the same spot
    model.app.add_mark(&mut model.deck);
    assert_eq!(model.app.marks().len(), 3);
    assert_eq!(model.app.selected_mark_id(), Some(first.as_str()));
    sel(&mut model, 0.2, 0.6); // another end: another spot
    model.app.add_mark(&mut model.deck);
    sel(&mut model, 0.25, 0.4); // another start
    model.app.add_mark(&mut model.deck);
    assert_eq!(model.app.marks().len(), 5);
}

// MARK: the number keys and the top switch

#[test]
fn opening_a_marker_leaves_another_markers_fix() {
    let d = make_project("follow");
    write_marks5(&d, &[("mA", 0.1, 0.2, "open", None), ("mB", 0.6, 0.7, "open", None)]);
    write_candidates(&d, &[("a1", Some(1), Some("mA")), ("b1", Some(2), Some("mB")), ("loose", Some(3), None)], &[]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("mA"));
    assert_eq!(model.app.candidate_in(1).map(|c| c.id.as_str()), Some("a1"));
    model.app.press_digit(1, &mut model.deck);
    assert_eq!(heard(&model).as_deref(), Some("a1"));
    model.select(Some("mB")); // A's fix sounds like the original here: hear the original
    assert_eq!(model.app.active_slot(), 0);
    assert_eq!(model.app.fixed_label().korean(), "b1"); // ` goes to B's fix
    assert_eq!(model.app.last_candidate_id(), Some("a1")); // still the fix really heard
    assert_eq!(model.app.candidate_in(1).map(|c| c.id.as_str()), Some("b1")); // B's fix 1 has key 1 now
    model.app.choose(Some("b1"), Some("mB"));
    model.select(Some("mA"));
    model.app.press_digit(1, &mut model.deck);
    model.select(Some("mB")); // B has a choice: hear it, as soon as its audio is in
    assert_eq!(heard(&model).as_deref(), Some("b1"));
    model.app.listen_to(Some("loose"), None, None, true, &mut model.deck); // a fix without a marker plays from its row
    model.pump();
    assert_eq!(model.app.active_slot(), SPARE_SLOT);
    model.select(Some("mA")); // a fix without a marker is left alone
    assert_eq!(heard(&model).as_deref(), Some("loose"));
    assert_eq!(model.app.last_candidate_id(), Some("loose"));

    model.pump();
    model.app.press_digit(1, &mut model.deck);
    model.app.toggle_removed(&mut model.deck); // hearing what A's fix took out
    assert!(model.app.hearing_removed());
    model.select(Some("mB")); // B's chosen fix, not B's difference
    assert_eq!(heard(&model).as_deref(), Some("b1"));
    assert!(!model.app.hearing_removed());

    // from the original too: a marker whose fix is chosen opens on that fix; one with nothing chosen opens on
    // what was playing
    model.select(None);
    model.app.set_active(0, &mut model.deck);
    model.select(Some("mB"));
    assert_eq!(heard(&model).as_deref(), Some("b1"));
    model.select(None);
    model.app.set_active(0, &mut model.deck);
    model.select(Some("mA"));
    assert_eq!(model.app.active_slot(), 0);

    // deleting a marker stops playing its hidden fix and returns to the original; if the user explicitly plays
    // the orphaned fix later, opening another marker leaves it playing in the spare slot (Mac parity)
    model.app.press_digit(1, &mut model.deck);
    model.app.delete_mark("mA", &mut model.deck);
    assert_eq!(model.app.active_slot(), 0);
    assert!(heard(&model).is_none());
    model.app.listen_to(Some("a1"), None, None, true, &mut model.deck);
    model.pump();
    assert_eq!(heard(&model).as_deref(), Some("a1"));
    model.select(Some("mB"));
    assert_eq!(heard(&model).as_deref(), Some("a1"));
    assert_eq!(model.app.active_slot(), SPARE_SLOT);
    assert_eq!(model.deck.player().active(), SPARE_SLOT);
    assert_eq!(model.app.candidate_in(1).map(|c| c.id.as_str()), Some("b1"));
}

#[test]
fn a_compare_row_offers_the_choice_of_the_sound_it_shows() {
    let g = ["soft", "normal", "hard"];
    assert_eq!(row_choice(&g, Some("normal"), Some("normal")), (true, true)); // ✓ 선택됨
    assert_eq!(row_choice(&g, Some("hard"), Some("normal")), (true, false)); // 이걸로 선택
    assert_eq!(row_choice(&g, Some("hard"), Some("other")), (false, false));
    assert_eq!(row_choice(&[], None, Some("original")), (true, true)); // 원본 유지
    assert_eq!(row_choice(&[], None, Some("normal")), (false, false));
    assert_eq!(row_choice(&g, Some("soft"), None), (false, false));
}

#[test]
fn the_top_switch_waits_for_a_fix_still_loading() {
    let d = make_project("abwait");
    write_marks5(&d, &[("mB", 0.6, 0.7, "open", None)]);
    write_candidates(&d, &[("b1", Some(1), Some("mB"))], &[]);
    let mut model = Model::new();
    model.open(&d);
    model.app.select_mark(Some("mB"), &mut model.deck); // b1 is still being read
    assert!(!model.app.loaded_slots().contains(&1));
    model.app.toggle_removed(&mut model.deck); // R before it is in: nothing starts, no difference left on
    assert_eq!(model.app.active_slot(), 0);
    assert!(!model.app.hearing_removed());
    assert!(!model.looping());
    assert!(!model.deck.is_playing());
    assert!(model.app.status().unwrap().korean().contains('1'));
    model.pump(); // once it is in, R's difference plays
    assert_eq!(model.app.active_slot(), 1);
    assert!(model.app.hearing_removed());
    model.app.stop(&mut model.deck);
}

#[test]
fn the_top_switch_compares_at_the_open_marker() {
    let d = make_project("ab");
    write_marks5(&d, &[("mA", 0.1, 0.2, "open", None), ("mB", 0.6, 0.7, "open", None), ("mC", 0.9, 0.95, "open", None)]);
    write_candidates(&d, &[("a1", Some(1), Some("mA")), ("bk", None, Some("mB"))], &[("bk", 10)]); // B's tenth: no number key
    std::fs::copy(d.join("audio.wav"), d.join("master-cd34.wav")).unwrap();
    d.write("master.json", &master_json("master-cd34.wav", "", PLAIN_SETTINGS, r#"{"i":null,"tp":null}"#));
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("mA"));
    assert!(model.app.loaded_slots().contains(&1) && model.app.loaded_slots().contains(&MASTER_SLOT));
    model.app.press_digit(1, &mut model.deck);
    model.select(Some("mB")); // B's only fix has no number key
    assert_eq!(model.app.active_slot(), 0);
    model.app.toggle_ab(&mut model.deck); // `: B's fix, loaded into the spare slot (not A's)
    model.pump();
    assert_eq!(model.app.active_slot(), SPARE_SLOT);
    model.app.stop(&mut model.deck);
    assert_eq!(model.app.candidate_in(SPARE_SLOT).map(|c| c.id.as_str()), Some("bk"));

    // a marker with no fix of its own: `, R and the top switch stay with the original
    model.select(Some("mA"));
    model.app.press_digit(1, &mut model.deck);
    model.select(Some("mC"));
    assert_eq!(model.app.active_slot(), 0);
    assert_eq!(model.app.fixed_slot(), 0);
    assert_eq!(model.app.fixed_label().korean(), "수정본");
    assert_eq!(model.app.fixed_key(), None);
    model.app.toggle_ab(&mut model.deck);
    assert_eq!(model.app.active_slot(), 0);
    model.app.toggle_removed(&mut model.deck);
    assert_eq!(model.app.active_slot(), 0);
    assert!(!model.app.hearing_removed());
    model.select(Some("mA")); // at A, R hears what A's fix took out
    assert_eq!(model.app.fixed_key(), Some(1));
    model.app.toggle_removed(&mut model.deck);
    model.pump();
    assert_eq!(heard(&model).as_deref(), Some("a1"));
    assert!(model.app.hearing_removed());
    model.app.set_active(0, &mut model.deck);

    // comparing the original with the 완성본: opening a marker keeps that pair
    model.select(None);
    model.app.listen_master(&mut model.deck);
    model.app.toggle_ab(&mut model.deck);
    assert_eq!(model.app.active_slot(), 0);
    model.select(Some("mA"));
    model.app.toggle_ab(&mut model.deck);
    assert_eq!(model.app.active_slot(), MASTER_SLOT);
    model.app.stop(&mut model.deck);
}

#[test]
fn a_fix_still_loading_does_not_reopen_the_marker_left() {
    let d = make_project("late");
    write_marks5(&d, &[("mA", 0.1, 0.2, "open", None), ("mB", 0.6, 0.7, "open", None)]);
    write_candidates(&d, &[("keyed", Some(1), Some("mA")), ("tenth", None, Some("mA"))], &[("keyed", 1), ("tenth", 10)]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("mA"));
    let tenth = model.app.candidate("tenth").unwrap().clone();
    assert_eq!(model.app.key_of(&tenth), None); // the 10th fix of its marker has no number key
    model.app.listen_to(Some("tenth"), Some("mA"), None, true, &mut model.deck); // into the spare slot first
    model.app.select_mark(Some("mB"), &mut model.deck); // ↓ before it is in
    model.pump();
    assert_eq!(model.app.spare_loading_id, None);
    model.app.stop(&mut model.deck);
    assert!(model.app.loaded_slots().contains(&SPARE_SLOT)); // it did load; it just did not take over
    assert_eq!(model.app.selected_mark_id(), Some("mB"));
    assert_ne!(model.app.active_slot(), SPARE_SLOT);
}

#[test]
fn click_inside_paused_loop_stays_where_clicked() {
    let a = make_project("e");
    let mut model = Model::new();
    model.open(&a);
    model.app.set_selection(Some((0.2, 0.8)), &mut model.deck);
    model.app.set_looping(true, &mut model.deck); // paused: jumps to the loop start
    close(model.deck.cursor(), 0.2, 1e-9);
    model.app.seek(0.5, &mut model.deck); // a click inside the loop must not snap back to 0.2
    close(model.deck.cursor(), 0.5, 1e-9);
}

#[test]
fn iso_keeps_milliseconds_and_reads_both_offsets() {
    let a = iso::now();
    assert!(a.contains('.'), "{a}");
    assert!(iso::parse("2026-11-12T10:00:00.123+09:00").is_some());
    assert!(iso::parse("2026-11-12T10:00:00.100+09:00").unwrap() < iso::parse("2026-11-12T10:00:00.900+09:00").unwrap());
    assert_eq!(iso::parse("2026-11-12T10:00:00+09:00"), iso::parse("2026-11-12T10:00:00+0900"));
}

fn cand(id: &str, mark: Option<&str>, group: Option<&str>, strength: Option<&str>) -> Candidate {
    let mut v = serde_json::json!({"id": id, "label": "칙 줄임", "file": format!("candidates/{id}.wav")});
    if let Some(m) = mark {
        v["mark_id"] = m.into();
    }
    if let Some(g) = group {
        v["group"] = g.into();
    }
    if let Some(s) = strength {
        v["strength"] = s.into();
    }
    serde_json::from_value(v).unwrap()
}

#[test]
fn strengths_fold_into_one_row_in_soft_normal_hard_order() {
    let m1 = Some("m1");
    let items = listen_items(&[
        cand("a", m1, None, None),
        cand("h", m1, Some("g"), Some("hard")),
        cand("s", m1, Some("g"), Some("soft")),
        cand("n", m1, Some("g"), Some("normal")),
        cand("n2", m1, Some("g"), Some("normal")), // made again: the newer 보통 wins
        cand("x", m1, Some("lonely"), Some("soft")), // a group of one is a plain row
        cand("o", Some("m2"), Some("g"), Some("soft")), // same group name at another mark: separate
    ]);
    let rows: Vec<Vec<String>> = items.iter().map(|i| i.members().iter().map(|c| c.id.clone()).collect()).collect();
    assert_eq!(rows, [vec!["a"], vec!["s", "n2", "h"], vec!["n"], vec!["x"], vec!["o"]]);
}

#[test]
fn strength_is_part_of_the_title_only_outside_its_group_row() {
    let m = SongApp::new();
    assert_eq!(m.title_of(&cand("s", Some("m1"), Some("g"), Some("soft"))).korean(), "칙 줄임 · 약하게");
    assert_eq!(m.title_of(&cand("a", Some("m1"), None, None)).korean(), "칙 줄임");
    assert_eq!(m.title_of(&cand("q", Some("m1"), None, Some("soft"))).korean(), "칙 줄임", "no group: the engine would have refused it");
}

#[test]
fn box_marks_keep_their_band_and_solo_follows_the_open_mark() {
    let d = make_project("band");
    let mut model = Model::new();
    model.open(&d);
    model.app.set_selection(Some((0.2, 0.4)), &mut model.deck);
    model.app.set_selection_band(Some((2000.0, 6000.0)), &mut model.deck);
    model.app.add_mark(&mut model.deck);
    let boxed = model.app.marks()[0].clone();
    assert_eq!(boxed.band(), Some((2000.0, 6000.0)));
    assert_eq!(model.app.selection_band, None); // the box went into the mark
    assert!(model.app.request_text(&boxed.id).unwrap().korean().contains("2.0–6.0kHz"));
    model.app.toggle_band_solo(&mut model.deck);
    assert!(model.app.band_solo);
    assert_eq!(model.app.solo_band(), Some((2000.0, 6000.0))); // what the top bar shows as "…만"
    model.deck.seek(0.8);
    model.app.set_selection(None, &mut model.deck);
    model.app.add_mark(&mut model.deck); // a plain mark, now open: no band
    assert_eq!(model.app.marks().last().unwrap().band(), None);
    assert!(!model.app.band_solo); // solo turned itself off
    model.app.clear_band(&boxed.id, &mut model.deck);
    assert_eq!(model.app.mark(&boxed.id).unwrap().band(), None);
    assert_eq!(crate::model::text::fmt::band(300.0, 1200.0), "300Hz–1.2kHz");
}

#[test]
fn cards_start_from_the_mark_and_keep_the_users_changes() {
    use super::marks::{default_chain, CardChange};
    let d = make_project("cards");
    let mut model = Model::new();
    model.open(&d);
    model.deck.seek(0.3);
    model.app.add_mark(&mut model.deck);
    let m = model.app.marks()[0].clone();
    let on = |cs: &[crate::model::ChainCard]| cs.iter().filter(|c| c.on).map(|c| c.kind.clone()).collect::<Vec<_>>();
    assert_eq!(on(&model.app.cards(&m)), ["declick"]); // a point of noise
    assert_eq!(model.app.cards(&m).iter().map(|c| c.kind.as_str()).collect::<Vec<_>>(), CardKind::ALL.iter().map(|k| k.raw()).collect::<Vec<_>>());
    model.app.update_mark(&m.id, |x| x.amount = MarkAmount::Hard);
    assert_eq!(model.app.cards(&model.app.marks()[0].clone())[0].amount, 0.8);
    model.app.set_card(&m.id, CardKind::Denoise, &CardChange { on: Some(true), ..Default::default() }, false);
    model.app.set_card(&m.id, CardKind::Declick, &CardChange { amount: Some(0.237), ..Default::default() }, false);
    let mine = model.app.marks()[0].chain.clone().unwrap();
    assert_eq!(on(&mine), ["declick", "denoise"]);
    assert_eq!(mine[0].amount, 0.24);
    model.app.update_mark(&m.id, |x| x.amount = MarkAmount::Soft); // the user's cards stay
    assert_eq!(model.app.cards(&model.app.marks()[0].clone())[0].amount, 0.24);
    let mut ranged = m.clone();
    ranged.end = 2.0;
    ranged.fmin = Some(3000.0);
    ranged.fmax = Some(8000.0);
    assert_eq!(on(&default_chain(&ranged)), ["deshimmer", "eq"]);
    ranged.kind = MarkKind::Melody;
    assert!(on(&default_chain(&ranged)).is_empty());
    let c: Candidate = serde_json::from_str(r#"{"id":"cards-m","slot":3,"label":"카드로 고친 소리","file":"c.wav","cards":true,"chain":[{"kind":"declick","on":true,"amount":0.4}]}"#).unwrap();
    assert_eq!(c.chain.as_ref().unwrap()[0].amount, 0.4);
    assert_eq!(c.cards, Some(true));
}

#[test]
fn saving_before_poll_keeps_external_additions_receipts_and_local_edits() {
    let d = make_project("marks-add");
    write_marks(&d, &[mark_row("first", 0.1, 0.2)]);
    let mut model = Model::new();
    model.open(&d);
    let mut external = saved_marks(&d);
    external.marks.push(serde_json::from_str(&mark_row("remote", 0.5, 0.6)).unwrap());
    external.taken_ai_marks = Some([("ai".into(), "remote".into())].into());
    external.extra.insert("future".into(), serde_json::json!(true));
    d.write("marks.json", &serde_json::to_string(&external).unwrap());
    model.app.marks[0].note = "mine".into();
    assert!(model.app.write_marks());
    let saved = saved_marks(&d);
    assert_eq!(saved.marks[0].note, "mine");
    assert_eq!(saved.marks[1].id, "remote");
    assert_eq!(saved.taken_ai_marks, external.taken_ai_marks);
    assert_eq!(saved.extra, external.extra);
    assert_eq!(model.app.marks, saved.marks);
    assert_eq!(model.app.marks_on_disk, saved.marks);
}

#[test]
fn saving_before_poll_preserves_external_changes_and_deletions() {
    let d = make_project("marks-edit");
    write_marks(&d, &[mark_row("first", 0.1, 0.2), mark_row("second", 0.3, 0.4), mark_row("third", 0.5, 0.6)]);
    let mut model = Model::new();
    model.open(&d);
    let mut external = saved_marks(&d);
    external.marks[1].note = "external".into();
    external.marks.pop();
    d.write("marks.json", &serde_json::to_string(&external).unwrap());
    model.app.marks[0].note = "local".into();
    model.app.marks[1].note = "conflicting edit".into();
    model.app.marks.push(serde_json::from_str(&mark_row("new", 0.7, 0.8)).unwrap());
    assert!(model.app.write_marks());
    assert_eq!(mark_ids(&model.app), ["first", "second", "new"]);
    assert_eq!(saved(&d)[0].note, "local");
    assert_eq!(saved(&d)[1].note, "external");
    assert_eq!(model.app.marks_on_disk, saved(&d));
}

#[cfg(unix)]
#[test]
fn marks_write_failure_does_not_pretend_saved() {
    use std::os::unix::fs::PermissionsExt;
    let d = make_project("ro-marks");
    let mut model = Model::new();
    model.open(&d);
    model.deck.seek(0.3);
    model.app.add_mark(&mut model.deck);
    let id = model.app.marks()[0].id.clone();
    assert_eq!(saved(&d).len(), 1);
    std::fs::set_permissions(d.path(), std::fs::Permissions::from_mode(0o555)).unwrap();
    model.app.update_mark(&id, |m| m.note = "실패해야 함".into());
    std::fs::set_permissions(d.path(), std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(model.app.status().unwrap().korean().contains("marks.json을 저장하지 못했어요"));
    assert_eq!(saved(&d)[0].note, "");
}

#[test]
fn move_and_nudge_mark_preserve_span_at_zero_and_re_sort() {
    let d = make_project("bounds");
    let mut model = Model::new();
    model.open(&d);
    model.app.set_selection(Some((0.1, 0.3)), &mut model.deck);
    model.app.add_mark(&mut model.deck);
    let m1 = model.app.selected_mark_id().unwrap().to_string();
    model.app.set_selection(Some((0.5, 0.6)), &mut model.deck);
    model.app.add_mark(&mut model.deck);
    let m2 = model.app.selected_mark_id().unwrap().to_string();

    model.app.move_mark(&m1, -0.5, &mut model.deck);
    let at_start = model.app.mark(&m1).unwrap().clone();
    close(at_start.start, 0.0, 1e-6);
    close(at_start.end, 0.2, 1e-6);

    model.app.select_mark_with(Some(&m1), false, true, &mut model.deck);
    model.app.nudge_selected_mark(-1.0, &mut model.deck);
    let after = model.app.mark(&m1).unwrap().clone();
    close(after.start, 0.0, 1e-6);
    close(after.end, 0.2, 1e-6);

    model.app.move_mark(&m1, 0.9, &mut model.deck);
    let at_end = model.app.mark(&m1).unwrap().clone();
    close(at_end.start, 0.8, 1e-6);
    close(at_end.end, 1.0, 1e-6);

    model.app.move_mark(&m1, 0.7, &mut model.deck);
    assert_eq!(mark_ids(&model.app), [m2, m1]);
}

#[test]
fn looping_resets_when_loop_range_becomes_nil() {
    let d = make_project("loop-nil");
    let mut model = Model::new();
    model.open(&d);
    model.app.set_selection(Some((0.2, 0.5)), &mut model.deck);
    model.app.set_looping(true, &mut model.deck);
    assert!(model.looping());
    model.app.click_to(0.3, &mut model.deck);
    assert_eq!(model.app.selection(), None);
    assert_eq!(model.app.loop_range(), None);
    assert!(!model.looping());
}

// MARK: AI

#[test]
fn mcp_status_reads_receipt_and_marks_seen() {
    use super::ai::McpStatus;
    let d = make_project("mcpcheck");
    let mut model = Model::new();
    model.open(&d);
    model.app.add_mark(&mut model.deck);
    let id = model.app.marks()[0].id.clone();
    model.app.request(&id);
    let mark = model.app.marks()[0].clone();
    let dir = crate::files::atomic::testdir::TestDir::new("mcp");
    let path = dir.path().join("mcp_seen.json");
    let now = iso::parse(&iso::now()).unwrap();
    let at = |ms: i64| iso::format(ms, 9 * 3600);
    // the engine writes the project's folder name composed; a Mac may hand it out decomposed
    let decomposed: String = unicode_normalization::UnicodeNormalization::nfd("mcpcheck").collect();
    std::fs::write(&path, format!(r#"{{"schema_version":1,"last_seen":"{}","last_tool":"get_requests","profile":"full","project_requests_seen":{{"{decomposed}":"{}"}}}}"#, at(now), at(now + 5000))).unwrap();
    match model.app.refresh_mcp(&path, now) {
        McpStatus::Connected { profile, .. } => assert_eq!(profile.as_deref(), Some("full")),
        other => panic!("expected connected, got {other:?}"),
    }
    assert!(model.app.mark_request_seen_by_ai(&mark));
    let old = at(now - 3_600_000);
    std::fs::write(&path, format!(r#"{{"schema_version":1,"last_seen":"{old}","last_tool":"get_requests","profile":"core","project_requests_seen":{{"mcpcheck":"{old}"}}}}"#)).unwrap();
    match model.app.refresh_mcp(&path, now) {
        McpStatus::SeenBefore { profile, .. } => assert_eq!(profile.as_deref(), Some("core")),
        other => panic!("expected seen before, got {other:?}"),
    }
    assert!(!model.app.mark_request_seen_by_ai(&mark));
    std::fs::remove_file(&path).unwrap();
    assert_eq!(model.app.refresh_mcp(&path, now), McpStatus::NotConnected);
}

/// AI marks (the engine's add_marks): taken with a receipt, refused with one, one Ctrl+Z takes the batch
/// back, and the receipts keep them from coming in again.
#[test]
fn ai_marks_come_in_once_and_one_undo_takes_them_back() {
    let d = make_project("aimarks");
    write_marks(&d, &[mark_row("m1", 0.2, 0.4)]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m1"));
    write_ai_marks(
        &d,
        &[
            ai_row("a1", "0.6", 0.7, "noise", ""),
            ai_row("a2", "0.205", 0.405, "noise", ""), // m1's spot: joins it
            ai_row("a3", "0.5", 2.0, "noise", ""),     // past the song's end: refused
            ai_row("a4", "0.8", 0.8, "nonsense", ""),  // an unknown kind: refused
        ],
    );
    model.poll();
    assert_eq!(mark_ids(&model.app), ["m1", "a1"]);
    assert_eq!(model.app.selected_mark_id(), Some("m1")); // the open marker stays
    let taken = model.app.taken_ai_marks();
    assert_eq!(taken.get("a1").map(String::as_str), Some("a1"));
    assert_eq!(taken.get("a2").map(String::as_str), Some("m1"));
    assert_eq!(taken.get("a3").map(String::as_str), Some(""));
    assert_eq!(model.app.status().map(|t| t.korean()).as_deref(), Some("AI가 마커 1개를 추가했어요"));
    assert_eq!(model.app.mark("a1").unwrap().source.as_deref(), Some("ai"));
    assert_eq!(model.app.undo_name(), Some("AI 마커 추가"));
    model.app.undo_step(&mut model.deck);
    assert_eq!(mark_ids(&model.app), ["m1"]);
    model.app.redo_step(&mut model.deck);
    assert_eq!(mark_ids(&model.app), ["m1", "a1"]);
    model.app.undo_step(&mut model.deck);
    // the same file read again (another app's write, or this one reopened): nothing comes back
    model.open(&d);
    assert_eq!(mark_ids(&model.app), ["m1"]);
    // 숨기기 on an AI mark: gone, and its receipt stays
    write_ai_marks(&d, &[ai_row("a1", "0.6", 0.7, "noise", ""), ai_row("a5", "0.9", 0.95, "noise", "")]);
    model.poll();
    assert_eq!(mark_ids(&model.app), ["m1", "a5"]);
    model.app.remove_ai_marks(&["a5".to_string()].into_iter().collect(), &mut model.deck);
    assert_eq!(mark_ids(&model.app), ["m1"]);
    assert!(model.app.taken_ai_marks().contains_key("a5"));
}

// MARK: undo

#[test]
fn song_undo_covers_kind_clear_band_reset_cards_choose_drag_and_dismiss_finding() {
    use super::marks::CardChange;
    let d = make_project("song-undo");
    let id = "m1";
    d.write("marks.json", r#"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.5,"fmin":1000,"fmax":3000,"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"open","created":"","updated":""}]}"#);
    write_candidates(&d, &[("c1", Some(1), Some(id))], &[]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some(id));
    let first = |m: &Model| m.app.marks()[0].clone();

    // set_kind undo/redo
    model.app.set_kind(id, MarkKind::Melody);
    assert!(model.app.can_undo());
    assert_eq!(first(&model).kind, MarkKind::Melody);
    model.app.undo_step(&mut model.deck);
    assert_eq!(first(&model).kind, MarkKind::Noise);
    model.app.redo_step(&mut model.deck);
    assert_eq!(first(&model).kind, MarkKind::Melody);

    // clear_band undo/redo
    model.app.clear_band(id, &mut model.deck);
    assert_eq!(first(&model).fmin, None);
    assert_eq!(first(&model).fmax, None);
    model.app.undo_step(&mut model.deck);
    assert_eq!(first(&model).fmin, Some(1000.0));
    assert_eq!(first(&model).fmax, Some(3000.0));
    model.app.redo_step(&mut model.deck);
    assert_eq!(first(&model).fmin, None);

    // reset_cards undo
    model.app.set_card(id, CardKind::Deess, &CardChange { on: Some(true), amount: Some(0.7), ..Default::default() }, false);
    assert!(first(&model).chain.is_some());
    model.app.reset_cards(id);
    assert_eq!(first(&model).chain, None);
    model.app.undo_step(&mut model.deck);
    assert_eq!(first(&model).chain.unwrap().iter().find(|c| c.kind == "deess").map(|c| c.amount), Some(0.7));
    model.cancel_renders();

    // choose + reopen undo
    model.app.choose(Some("c1"), Some(id));
    assert_eq!(first(&model).status, "resolved");
    assert_eq!(first(&model).chosen_candidate_id.as_deref(), Some("c1"));
    model.app.clear_choice(id);
    assert_eq!(first(&model).status, "open");
    assert_eq!(first(&model).chosen_candidate_id, None);
    model.app.undo_step(&mut model.deck);
    assert_eq!(first(&model).status, "resolved");
    assert_eq!(first(&model).chosen_candidate_id.as_deref(), Some("c1"));
    model.app.undo_step(&mut model.deck);
    assert_eq!(first(&model).status, "open");
    assert_eq!(first(&model).chosen_candidate_id, None);

    // nudge_selected_mark + a drag, each one step
    let s0 = first(&model).start;
    model.app.nudge_selected_mark(0.1, &mut model.deck);
    close(first(&model).start, s0 + 0.1, 1e-6);
    model.app.undo_step(&mut model.deck);
    close(first(&model).start, s0, 1e-6);
    model.app.begin_mark_drag(id);
    model.app.move_mark(id, s0 + 0.1, &mut model.deck);
    model.app.move_mark(id, s0 + 0.25, &mut model.deck);
    model.app.end_mark_drag(id);
    close(first(&model).start, s0 + 0.25, 1e-6);
    model.app.undo_step(&mut model.deck);
    close(first(&model).start, s0, 1e-6);

    // dismiss_finding + reset_dismissed_findings undo
    model.app.dismiss_finding("sib-1");
    assert!(model.app.dismissed_findings.contains("sib-1"));
    model.app.undo_step(&mut model.deck);
    assert!(!model.app.dismissed_findings.contains("sib-1"));
    model.app.dismiss_finding("sib-1");
    model.app.reset_dismissed_findings();
    assert!(model.app.dismissed_findings.is_empty());
    model.app.undo_step(&mut model.deck);
    assert!(model.app.dismissed_findings.contains("sib-1"));

    // delete_mark -> a later field edit -> undo_delete keeps the newer field undo
    model.app.set_selection(Some((0.6, 0.8)), &mut model.deck);
    model.app.set_selection_band(None, &mut model.deck);
    model.app.add_mark(&mut model.deck);
    let id2 = model.app.marks().last().unwrap().id.clone();
    let kind2 = model.app.mark(&id2).unwrap().kind;
    model.app.delete_mark(id, &mut model.deck);
    assert!(model.app.deleted_mark().is_some());
    model.app.set_kind(&id2, MarkKind::Ending);
    assert_eq!(model.app.deleted_mark().map(|d| d.command_z), Some(false));
    model.app.undo_delete(&mut model.deck);
    assert!(model.app.mark(id).is_some());
    assert!(model.app.can_undo());
    assert_eq!(model.app.undo_name(), Some("마커 유형 변경"));
    model.app.undo_step(&mut model.deck);
    assert_eq!(model.app.mark(&id2).unwrap().kind, kind2);
}

#[test]
fn stale_chosen_mark_tracked_on_move_and_cleared_on_render_or_reopen() {
    let d = make_project("stale-fix");
    let id = "m1";
    let card = "cards-m1";
    d.write("marks.json", r#"{"schema_version":1,"marks":[{"id":"m1","start":0.1,"end":0.4,"fmin":800,"fmax":2500,"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"open","created":"","updated":""}]}"#);
    write_candidates(&d, &[(card, Some(1), Some(id))], &[]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some(id));
    model.app.choose(Some(card), Some(id));
    assert!(model.app.stale_chosen_marks().is_empty());
    // moving the mark flags the chosen card fix as stale
    model.app.nudge_selected_mark(0.1, &mut model.deck);
    assert!(model.app.stale_chosen_marks().contains(id));
    assert_eq!(model.app.release_checklist(None).quality, super::checklist::CheckState::Review);
    // a render that finished clears it
    model.app.render_finished(id, true, "", &mut model.deck);
    assert!(!model.app.stale_chosen_marks().contains(id));
    // resizing flags it again, reopening clears it
    model.app.update_mark(id, |m| m.end += 0.1);
    assert!(model.app.stale_chosen_marks().contains(id));
    model.app.clear_choice(id);
    assert!(!model.app.stale_chosen_marks().contains(id));
    // clearing the band of a chosen card fix flags it, choosing the original clears it
    model.app.choose(Some(card), Some(id));
    model.app.clear_band(id, &mut model.deck);
    assert!(model.app.stale_chosen_marks().contains(id));
    model.app.choose(None, Some(id));
    assert!(!model.app.stale_chosen_marks().contains(id));
}

#[test]
fn choosing_the_same_card_fix_again_keeps_it_stale() {
    let d = make_project("stale-rechoose");
    let (id, card) = ("m1", "cards-m1");
    d.write("marks.json", r#"{"schema_version":1,"marks":[{"id":"m1","start":0.1,"end":0.4,"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"open","created":"","updated":""}]}"#);
    write_candidates(&d, &[(card, None, Some(id)), ("c2", None, Some(id))], &[]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some(id));
    model.app.choose(Some(card), Some(id));
    model.app.nudge_selected_mark(0.1, &mut model.deck);
    assert!(model.app.stale_chosen_marks().contains(id));
    // the old render does not fit the new place any better for being chosen again
    model.app.choose(Some(card), Some(id));
    assert!(model.app.stale_chosen_marks().contains(id));
    assert_eq!(model.app.release_checklist(None).quality, super::checklist::CheckState::Review);
    // another fix of the marker is not the stale render
    model.app.choose(Some("c2"), Some(id));
    assert!(!model.app.stale_chosen_marks().contains(id));
}

/// A card fix with `rendered_mark`, chosen in marks.json: what the files say counts after reopening.
fn write_rendered_card(d: &Project, mark: &str, rendered: &str, region: &str) {
    std::fs::create_dir_all(d.join("candidates")).unwrap();
    std::fs::copy(d.join("audio.wav"), d.join("candidates/cards-m1.wav")).unwrap();
    d.write("marks.json", &format!(r#"{{"schema_version":1,"marks":[{mark}]}}"#));
    d.write(
        "candidates.json",
        &format!(r#"{{"schema_version":1,"candidates":[{{"id":"cards-m1","label":"이펙트","file":"candidates/cards-m1.wav","mark_id":"m1","region":{region},"cards":true{rendered}}}]}}"#),
    );
}

#[test]
fn a_rendered_mark_that_no_longer_matches_is_stale_after_reopening() {
    let mark = |start: f64, end: f64, fmax: u32| {
        format!(r#"{{"id":"m1","start":{start},"end":{end},"fmin":800,"fmax":{fmax},"stem":"vocals","harmonics":"partials","kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"cards-m1","created":"","updated":""}}"#)
    };
    let record = r#","rendered_mark":{"start":0.1,"end":0.4,"fmin":800.0,"fmax":2500.0,"stem":"vocals","harmonics":"partials"}"#;
    let open = |d: &Project| {
        let mut model = Model::new();
        model.open(d);
        model
    };
    // the same place and settings: not stale
    let d = make_project("rendered-same");
    write_rendered_card(&d, &mark(0.1, 0.4, 2500), record, "[0.0,1.15]");
    let model = open(&d);
    assert!(model.app.stale_chosen_marks().is_empty());
    assert!(model.app.persistent_stale_marks().is_empty());
    // within the tolerance (5 ms, 0.3 Hz): still not stale
    let d = make_project("rendered-tol");
    write_rendered_card(&d, &mark(0.105, 0.4, 2500), record, "[0.0,1.15]");
    assert!(open(&d).app.stale_chosen_marks().is_empty());
    // moved after the render: stale, on reopening too, and choosing it again does not clear it
    let d = make_project("rendered-moved");
    write_rendered_card(&d, &mark(0.3, 0.6, 2500), record, "[0.0,1.35]");
    let mut model = open(&d);
    assert!(model.app.persistent_stale_marks().contains("m1"));
    assert!(model.app.stale_chosen_marks().contains("m1"));
    model.app.choose(Some("cards-m1"), Some("m1"));
    assert!(model.app.stale_chosen_marks().contains("m1"));
    let state = model.app.state_json(&model.deck);
    assert_eq!(state["marks"][0]["stale"], serde_json::json!(true));
    // another band: stale
    let d = make_project("rendered-band");
    write_rendered_card(&d, &mark(0.1, 0.4, 4000), record, "[0.0,1.15]");
    assert!(open(&d).app.stale_chosen_marks().contains("m1"));
    // the chain asked for differs from what the marker renders with now: stale
    let d = make_project("rendered-chain");
    let with_chain = r#","rendered_mark":{"start":0.1,"end":0.4,"fmin":800.0,"fmax":2500.0,"stem":"vocals","harmonics":"partials","chain":[{"kind":"deess","on":true,"amount":0.9}]}"#;
    write_rendered_card(&d, &mark(0.1, 0.4, 2500), with_chain, "[0.0,1.15]");
    assert!(open(&d).app.stale_chosen_marks().contains("m1"));
}

#[test]
fn empty_chain_is_all_off_in_checklist_stale_check() {
    let open = |d: &Project| {
        let mut model = Model::new();
        model.open(d);
        model
    };
    let mark_with_chain = |chain_json: &str| {
        format!(
            r#"{{"id":"m1","start":0.1,"end":0.8,"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"cards-m1","chain":{chain_json},"created":"","updated":""}}"#
        )
    };
    let empty_rm = r#","rendered_mark":{"start":0.1,"end":0.8,"chain":[]}"#;
    let active_rm = r#","rendered_mark":{"start":0.1,"end":0.8,"chain":[{"kind":"denoise","on":true,"amount":0.3}]}"#;

    // chain: [] matches rendered_mark.chain: [] (not stale).
    let d1 = make_project("empty-chain-match");
    write_rendered_card(&d1, &mark_with_chain("[]"), empty_rm, "[0.0,1.55]");
    assert!(open(&d1).app.stale_chosen_marks().is_empty());

    // chain: [] is stale against rendered_mark with active denoise.
    let d2 = make_project("empty-chain-vs-active");
    write_rendered_card(&d2, &mark_with_chain("[]"), active_rm, "[0.0,1.55]");
    assert!(open(&d2).app.stale_chosen_marks().contains("m1"));

    // chain: null (default denoise on for 0.7 s noise mark) is stale against rendered_mark.chain: [].
    let d3 = make_project("null-chain-vs-empty");
    write_rendered_card(&d3, &mark_with_chain("null"), empty_rm, "[0.0,1.55]");
    assert!(open(&d3).app.stale_chosen_marks().contains("m1"));

    // chain: null matches rendered_mark with default denoise on.
    let d4 = make_project("null-chain-vs-active");
    write_rendered_card(&d4, &mark_with_chain("null"), active_rm, "[0.0,1.55]");
    assert!(open(&d4).app.stale_chosen_marks().is_empty());
}

#[test]
fn an_older_card_fix_without_rendered_mark_is_stale_only_outside_its_region() {
    let mark = |start: f64, end: f64| {
        format!(r#"{{"id":"m1","start":{start},"end":{end},"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"cards-m1","created":"","updated":""}}"#)
    };
    let stale = |name: &str, start: f64, end: f64| {
        let d = make_project(name);
        write_rendered_card(&d, &mark(start, end), "", "[0.2,0.8]");
        let mut model = Model::new();
        model.open(&d);
        model.app.stale_chosen_marks().contains("m1")
    };
    // the padded render covers the mark (no false positive from the padding), and a small move inside it
    assert!(!stale("legacy-inside", 0.4, 0.6));
    assert!(!stale("legacy-moved-inside", 0.25, 0.79));
    // the mark reaching past the stretch that was rendered
    assert!(stale("legacy-outside", 0.5, 0.95));
    assert!(stale("legacy-before", 0.05, 0.3));
}

#[test]
fn unsaved_marks_block_close_and_switch_while_clean_unreadable_closes_cleanly() {
    let d1 = make_project("dirty-close");
    let d2 = make_project("other-switch");
    write_marks5(&d1, &[("m1", 0.2, 0.4, "open", None)]);

    let mut model = Model::new();
    model.open(&d1);
    // Add a second mark so memory differs from disk and undo is non-empty, then block writes by replacing marks.json with a directory.
    let marks_path = d1.join("marks.json");
    std::fs::remove_file(&marks_path).unwrap();
    std::fs::create_dir(&marks_path).unwrap();

    model.deck.seek(0.6);
    model.app.add_mark(&mut model.deck);
    model.app.set_kind("m1", MarkKind::Ending);
    assert!(model.app.has_unsaved_marks());
    assert!(model.app.can_undo());

    assert!(!model.app.flush(&model.deck));
    assert!(model.app.close_project(&mut model.deck, false).is_err());
    assert_eq!(model.app.root(), Some(d1.path()));
    assert_eq!(model.app.marks().len(), 2);
    assert!(model.app.can_undo());
    assert!(model.app.open(d2.path(), &mut model.deck).is_err());
    assert_eq!(model.app.root(), Some(d1.path()));

    // Restoring writability lets close_project save the buffered edits cleanly
    std::fs::remove_dir(&marks_path).unwrap();
    assert!(model.app.close_project(&mut model.deck, false).is_ok());
    assert_eq!(model.app.root(), None);
    assert_eq!(saved(&d1).len(), 2);

    // Clean unreadable marks.json still closes cleanly without overwriting
    let clean_bad = make_project("clean-bad");
    std::fs::write(clean_bad.join("marks.json"), b"{not valid json").unwrap();
    let mut clean_model = Model::new();
    clean_model.open(&clean_bad);
    assert!(!clean_model.app.has_unsaved_marks());
    assert!(clean_model.app.close_project(&mut clean_model.deck, false).is_ok());
    assert_eq!(clean_model.app.root(), None);
    assert_eq!(std::fs::read(clean_bad.join("marks.json")).unwrap(), b"{not valid json");
}

#[test]
fn local_edits_and_drags_overridden_by_external_merge_never_claim_external_undo() {
    // 1. Unpolled external timing move wins during SetMarkTiming -> Undo must NOT reset external range.
    let d = make_project("r4-p1-02-timing");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None)]);
    let mut model = Model::new();
    model.open(&d);
    let mut disk = saved_marks(&d);
    let ext = disk.marks.iter_mut().find(|m| m.id == "m2").unwrap();
    ext.start = 0.75;
    ext.end = 0.95;
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());

    model.app.set_mark_timing("m2", 0.61, 0.81, &mut model.deck);
    close(model.app.mark("m2").unwrap().start, 0.75, 1e-6);
    assert!(!model.app.can_undo());
    close(saved_marks(&d).marks.iter().find(|m| m.id == "m2").unwrap().start, 0.75, 1e-6);

    // 2. Drag started -> external edit polled before EndMarkDrag -> EndMarkDrag must NOT register Undo.
    let d_drag = make_project("r4-p1-02-drag");
    write_marks5(&d_drag, &[("m2", 0.5, 0.6, "open", None)]);
    let mut m_drag = Model::new();
    m_drag.open(&d_drag);
    m_drag.app.begin_mark_drag("m2");
    m_drag.app.move_mark("m2", 0.61, &mut m_drag.deck);
    let mut disk_drag = saved_marks(&d_drag);
    let ext_drag = disk_drag.marks.iter_mut().find(|m| m.id == "m2").unwrap();
    ext_drag.start = 0.75;
    ext_drag.end = 0.95;
    d_drag.write("marks.json", &serde_json::to_string(&disk_drag).unwrap());
    m_drag.poll();
    m_drag.app.end_mark_drag("m2");
    assert!(!m_drag.app.can_undo());
    close(m_drag.app.mark("m2").unwrap().start, 0.75, 1e-6);
}

#[test]
fn mark_edge_drag_collapses_into_one_undo_step_and_cancel_leaves_none() {
    let d = make_project("mark-edge-drag-undo");
    write_marks5(&d, &[("m1", 0.4, 0.8, "open", None)]);
    let mut model = Model::new();
    model.open(&d);

    // Drag start/end edges repeatedly -> one single undo step back to original span.
    model.app.begin_mark_drag("m1");
    model.app.set_mark_timing("m1", 0.3, 0.8, &mut model.deck);
    model.app.set_mark_timing("m1", 0.25, 0.9, &mut model.deck);
    model.app.set_mark_timing("m1", -1.0, 99.0, &mut model.deck); // clamped to [0, duration]
    assert!(!model.app.can_undo(), "no undo step until EndMarkDrag");
    model.app.end_mark_drag("m1");
    assert!(model.app.can_undo());
    close(model.app.mark("m1").unwrap().start, 0.0, 1e-6);
    assert!(model.app.mark("m1").unwrap().end <= 1.0 + 1e-6);
    assert!(model.app.undo_step(&mut model.deck));
    close(model.app.mark("m1").unwrap().start, 0.4, 1e-6);
    close(model.app.mark("m1").unwrap().end, 0.8, 1e-6);
    assert!(!model.app.can_undo(), "whole edge drag must be one undo step");

    // Cancel flow: move edge, restore original timing, end drag -> zero undo steps.
    model.app.begin_mark_drag("m1");
    model.app.set_mark_timing("m1", 0.2, 0.9, &mut model.deck);
    model.app.set_mark_timing("m1", 0.4, 0.8, &mut model.deck);
    model.app.end_mark_drag("m1");
    assert!(!model.app.can_undo());

    // Standalone SetMarkTiming outside BeginMarkDrag still records its own undo step.
    model.app.set_mark_timing("m1", 0.45, 0.85, &mut model.deck);
    assert!(model.app.can_undo());
    assert!(model.app.undo_step(&mut model.deck));
    close(model.app.mark("m1").unwrap().start, 0.4, 1e-6);
    close(model.app.mark("m1").unwrap().end, 0.8, 1e-6);
}

#[test]
fn mark_drag_ignores_writes_after_external_edit_on_release_cancel_and_move() {
    let write_ext = |d: &Project, start: f64, end: f64| {
        let mut disk = saved_marks(d);
        let ext = disk.marks.iter_mut().find(|m| m.id == "m1").unwrap();
        ext.start = start;
        ext.end = end;
        d.write("marks.json", &serde_json::to_string(&disk).unwrap());
    };

    // 1. Polled external edit + Release SetMarkTiming
    let d1 = make_project("drag-ext-polled-release");
    write_marks5(&d1, &[("m1", 0.4, 0.8, "open", None)]);
    let mut m1 = Model::new();
    m1.open(&d1);
    m1.app.begin_mark_drag("m1");
    m1.app.set_mark_timing("m1", 0.3, 0.8, &mut m1.deck);
    write_ext(&d1, 0.75, 0.95);
    m1.poll();
    m1.app.set_mark_timing("m1", 0.2, 0.8, &mut m1.deck);
    m1.app.end_mark_drag("m1");
    assert!(!m1.app.can_undo());
    close(m1.app.mark("m1").unwrap().start, 0.75, 1e-6);
    close(m1.app.mark("m1").unwrap().end, 0.95, 1e-6);
    close(saved_marks(&d1).marks[0].start, 0.75, 1e-6);
    close(saved_marks(&d1).marks[0].end, 0.95, 1e-6);

    // 2. Polled external edit + Cancel restore SetMarkTiming
    let d2 = make_project("drag-ext-polled-cancel");
    write_marks5(&d2, &[("m1", 0.4, 0.8, "open", None)]);
    let mut m2 = Model::new();
    m2.open(&d2);
    m2.app.begin_mark_drag("m1");
    m2.app.set_mark_timing("m1", 0.3, 0.8, &mut m2.deck);
    write_ext(&d2, 0.75, 0.95);
    m2.poll();
    m2.app.set_mark_timing("m1", 0.4, 0.8, &mut m2.deck);
    m2.app.end_mark_drag("m1");
    assert!(!m2.app.can_undo());
    close(m2.app.mark("m1").unwrap().start, 0.75, 1e-6);
    close(saved_marks(&d2).marks[0].start, 0.75, 1e-6);

    // 3. Polled external edit + MoveMark
    let d3 = make_project("drag-ext-polled-move");
    write_marks5(&d3, &[("m1", 0.4, 0.8, "open", None)]);
    let mut m3 = Model::new();
    m3.open(&d3);
    m3.app.begin_mark_drag("m1");
    m3.app.move_mark("m1", 0.3, &mut m3.deck);
    write_ext(&d3, 0.75, 0.95);
    m3.poll();
    m3.app.move_mark("m1", 0.2, &mut m3.deck);
    m3.app.end_mark_drag("m1");
    assert!(!m3.app.can_undo());
    close(m3.app.mark("m1").unwrap().start, 0.75, 1e-6);
    close(saved_marks(&d3).marks[0].start, 0.75, 1e-6);

    // 4. Unpolled external edit + SetMarkTiming and MoveMark
    let d4 = make_project("drag-ext-unpolled");
    write_marks5(&d4, &[("m1", 0.4, 0.8, "open", None)]);
    let mut m4 = Model::new();
    m4.open(&d4);
    m4.app.begin_mark_drag("m1");
    m4.app.set_mark_timing("m1", 0.3, 0.8, &mut m4.deck);
    write_ext(&d4, 0.75, 0.95);
    m4.app.set_mark_timing("m1", 0.2, 0.8, &mut m4.deck);
    m4.app.move_mark("m1", 0.1, &mut m4.deck);
    m4.app.end_mark_drag("m1");
    assert!(!m4.app.can_undo());
    close(m4.app.mark("m1").unwrap().start, 0.75, 1e-6);
    close(saved_marks(&d4).marks[0].start, 0.75, 1e-6);

    // 5. Duplicate mark ID appearing during drag invalidates writes and undo
    let d5 = make_project("drag-ext-dup-id");
    write_marks5(&d5, &[("m1", 0.4, 0.8, "open", None)]);
    let mut m5 = Model::new();
    m5.open(&d5);
    m5.app.begin_mark_drag("m1");
    let mut dup_disk = saved_marks(&d5);
    let mut copy = dup_disk.marks[0].clone();
    copy.start = 0.7;
    copy.end = 0.9;
    dup_disk.marks.push(copy);
    d5.write("marks.json", &serde_json::to_string(&dup_disk).unwrap());
    m5.app.set_mark_timing("m1", 0.1, 0.3, &mut m5.deck);
    m5.app.move_mark("m1", 0.15, &mut m5.deck);
    m5.app.end_mark_drag("m1");
    assert!(!m5.app.can_undo());
    assert_eq!(saved_marks(&d5).marks.len(), 2);
}

#[test]
fn mark_drag_cancel_restores_non_stale_card_fix_without_clearing_preexisting_stale() {
    let mark = r#"{"id":"m1","start":0.4,"end":0.8,"fmin":800,"fmax":2500,"stem":"vocals","harmonics":"partials","kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"cards-m1","created":"","updated":""}"#;
    let record = r#","rendered_mark":{"start":0.4,"end":0.8,"fmin":800.0,"fmax":2500.0,"stem":"vocals","harmonics":"partials"}"#;

    // Normal chosen cards-m1 WAV: drag then cancel restores non-stale state.
    let d = make_project("drag-cancel-non-stale");
    write_rendered_card(&d, mark, record, "[0.2,0.9]");
    let mut model = Model::new();
    model.open(&d);
    assert!(model.app.stale_chosen_marks().is_empty());
    model.app.begin_mark_drag("m1");
    model.app.set_mark_timing("m1", 0.3, 0.8, &mut model.deck);
    assert!(model.app.stale_chosen_marks().contains("m1"));
    model.app.set_mark_timing("m1", 0.4, 0.8, &mut model.deck);
    model.app.end_mark_drag("m1");
    assert!(!model.app.can_undo());
    assert!(model.app.stale_chosen_marks().is_empty());

    // Pre-existing stale mark: drag then cancel must keep it stale.
    model.app.stale_chosen_marks.insert("m1".into());
    model.app.begin_mark_drag("m1");
    model.app.set_mark_timing("m1", 0.3, 0.8, &mut model.deck);
    model.app.set_mark_timing("m1", 0.4, 0.8, &mut model.deck);
    model.app.end_mark_drag("m1");
    assert!(model.app.stale_chosen_marks().contains("m1"));

    // Non-drag mutation mid-drag: drag then cancel must keep it stale.
    let d2 = make_project("drag-cancel-mid-mutation");
    write_rendered_card(&d2, mark, record, "[0.2,0.9]");
    let mut m2 = Model::new();
    m2.open(&d2);
    assert!(m2.app.stale_chosen_marks().is_empty());
    m2.app.begin_mark_drag("m1");
    m2.app.set_mark_timing("m1", 0.3, 0.8, &mut m2.deck);
    m2.app.update_mark("m1", |m| m.fmax = Some(2600.0));
    m2.app.set_mark_timing("m1", 0.4, 0.8, &mut m2.deck);
    m2.app.end_mark_drag("m1");
    assert!(m2.app.stale_chosen_marks().contains("m1"));

    // Committed drag (timing changed): remains stale with one undo step.
    let d3 = make_project("drag-commit-stale");
    write_rendered_card(&d3, mark, record, "[0.2,0.9]");
    let mut m3 = Model::new();
    m3.open(&d3);
    m3.app.begin_mark_drag("m1");
    m3.app.set_mark_timing("m1", 0.3, 0.8, &mut m3.deck);
    m3.app.end_mark_drag("m1");
    assert!(m3.app.can_undo());
    assert!(m3.app.stale_chosen_marks().contains("m1"));
}

#[test]
fn begin_mark_drag_checked_and_cancel_reject_pre_begin_external_edit_and_duplicate_ids() {
    // 1. Pre-begin external edit: BeginMarkDrag rejects stale UI baseline and leaves disk/undo untouched.
    let d1 = make_project("drag-checked-pre-begin-ext");
    write_marks5(&d1, &[("m1", 0.4, 0.8, "open", None)]);
    let mut m1 = Model::new();
    m1.open(&d1);
    let mut disk = saved_marks(&d1);
    disk.marks[0].start = 0.75;
    disk.marks[0].end = 0.95;
    d1.write("marks.json", &serde_json::to_string(&disk).unwrap());
    assert!(!m1.app.begin_mark_drag_checked("m1", Some((0.4, 0.8))));
    assert!(!m1.app.can_undo());
    close(m1.app.mark("m1").unwrap().start, 0.75, 1e-6);
    close(saved_marks(&d1).marks[0].start, 0.75, 1e-6);

    // 2. Duplicate IDs: checked Begin rejects and raw MoveMark leaves both entries intact.
    let d2 = make_project("drag-checked-dup-id");
    write_marks5(&d2, &[("m1", 0.4, 0.8, "open", None)]);
    let mut m2 = Model::new();
    m2.open(&d2);
    let mut dup_disk = saved_marks(&d2);
    let mut copy = dup_disk.marks[0].clone();
    copy.start = 0.75;
    copy.end = 0.95;
    dup_disk.marks.push(copy);
    d2.write("marks.json", &serde_json::to_string(&dup_disk).unwrap());
    assert!(!m2.app.begin_mark_drag_checked("m1", Some((0.4, 0.8))));
    m2.app.move_mark("m1", 0.2, &mut m2.deck);
    assert!(!m2.app.can_undo());
    let after = saved_marks(&d2);
    assert_eq!(after.marks.len(), 2);
    close(after.marks[0].start, 0.4, 1e-6);
    close(after.marks[1].start, 0.75, 1e-6);

    // 3. cancel_mark_drag restores non-stale card fix without undo, and ignores writes after mid-drag external edit.
    let mark = r#"{"id":"m1","start":0.4,"end":0.8,"fmin":800,"fmax":2500,"stem":"vocals","harmonics":"partials","kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"cards-m1","created":"","updated":""}"#;
    let record = r#","rendered_mark":{"start":0.4,"end":0.8,"fmin":800.0,"fmax":2500.0,"stem":"vocals","harmonics":"partials"}"#;
    let d3 = make_project("drag-cancel-core-snapshot");
    write_rendered_card(&d3, mark, record, "[0.2,0.9]");
    let mut m3 = Model::new();
    m3.open(&d3);
    assert!(m3.app.begin_mark_drag_checked("m1", Some((0.4, 0.8))));
    m3.app.set_mark_timing("m1", 0.3, 0.8, &mut m3.deck);
    assert!(m3.app.stale_chosen_marks().contains("m1"));
    m3.app.cancel_mark_drag("m1", &mut m3.deck);
    assert!(!m3.app.can_undo());
    close(m3.app.mark("m1").unwrap().start, 0.4, 1e-6);
    close(m3.app.mark("m1").unwrap().end, 0.8, 1e-6);
    assert!(m3.app.stale_chosen_marks().is_empty());

    assert!(m3.app.begin_mark_drag_checked("m1", Some((0.4, 0.8))));
    m3.app.set_mark_timing("m1", 0.3, 0.8, &mut m3.deck);
    let mut ext3 = saved_marks(&d3);
    ext3.marks[0].start = 0.75;
    ext3.marks[0].end = 0.95;
    d3.write("marks.json", &serde_json::to_string(&ext3).unwrap());
    m3.app.cancel_mark_drag("m1", &mut m3.deck);
    assert!(!m3.app.can_undo());
    close(m3.app.mark("m1").unwrap().start, 0.75, 1e-6);
    close(saved_marks(&d3).marks[0].start, 0.75, 1e-6);
}

#[test]
fn ai_import_undo_preserves_externally_replaced_marker_with_same_id() {
    let d = make_project("r4-p1-03-ai-undo");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None)]);
    let ai_doc = serde_json::json!({
        "schema_version": 1,
        "marks": [{"id":"m1a2b3c4d","start":0.75,"end":0.95,"kind":"noise","note":"ai-orig","amount":"normal","keep":["melody","timing"],"created":"2026-11-23T10:00:00.000+09:00"}]
    });
    d.write("ai_marks.json", &ai_doc.to_string());
    let mut model = Model::new();
    model.open(&d);
    model.poll();
    assert!(model.app.mark("m1a2b3c4d").is_some());

    model.app.delete_marks(&["m1".into(), "m1a2b3c4d".into()], &mut model.deck);
    assert!(model.app.mark("m1a2b3c4d").is_none());

    // Externally re-create same ID with different source/note, keeping receipts.
    let mut disk = saved_marks(&d);
    let mut repl = blank_mark_for_test("m1a2b3c4d", 0.75, 0.95);
    repl.source = Some("ios".into());
    repl.note = "replacement".into();
    disk.marks.push(repl);
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());

    assert!(model.app.undo_step(&mut model.deck)); // Undo batch delete -> restores m1, keeps replacement
    assert_eq!(model.app.mark("m1a2b3c4d").unwrap().note, "replacement");
    assert!(model.app.undo_step(&mut model.deck)); // Undo AI import -> must NOT delete replacement
    let kept = model.app.mark("m1a2b3c4d").expect("externally replaced marker must survive AI import undo");
    assert_eq!(kept.source.as_deref(), Some("ios"));
    assert_eq!(kept.note, "replacement");
}

#[test]
fn banner_restore_retires_token_so_later_undo_never_resurrects_deleted_mark() {
    for batch in [false, true] {
        let d = make_project(if batch { "r4-p1-04-batch" } else { "r4-p1-04-single" });
        write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None), ("m3", 1.0, 1.1, "open", None)]);
        let mut model = Model::new();
        model.open(&d);
        if batch {
            model.app.delete_marks(&["m1".into(), "m2".into()], &mut model.deck);
        } else {
            model.app.delete_mark("m2", &mut model.deck);
        }
        model.app.set_mark_timing("m3", 1.25, 1.35, &mut model.deck);
        assert_eq!(model.app.deleted_mark().map(|x| x.command_z), Some(false));
        model.app.undo_delete(&mut model.deck);
        assert!(model.app.mark("m2").is_some());

        // Externally delete m2, then undo twice.
        let mut disk = saved_marks(&d);
        disk.marks.retain(|m| m.id != "m2");
        d.write("marks.json", &serde_json::to_string(&disk).unwrap());

        assert!(model.app.undo_step(&mut model.deck)); // Undoes m3 timing
        close(model.app.mark("m3").unwrap().start, 1.0, 1e-6);
        assert!(!model.app.undo_step(&mut model.deck), "retired restore token must not remain on undo stack (batch={batch})");
        assert!(model.app.mark("m2").is_none(), "externally deleted m2 must not resurrect (batch={batch})");
    }
}

fn blank_mark_for_test(id: &str, start: f64, end: f64) -> Mark {
    super::marks::blank_mark(id, start, end, MarkKind::Noise)
}

#[cfg(unix)]
#[test]
fn dirty_edits_and_new_mark_survive_checked_delete_and_reload() {
    use std::os::unix::fs::PermissionsExt;
    struct DirModeGuard {
        path: std::path::PathBuf,
        mode: u32,
    }
    impl Drop for DirModeGuard {
        fn drop(&mut self) {
            let _ = std::fs::set_permissions(&self.path, std::fs::Permissions::from_mode(self.mode));
        }
    }

    let d = make_project("r5-p1-01-dirty-reload-delete");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.4, 0.5, "open", None), ("m3", 0.7, 0.8, "open", None)]);
    let mut model = Model::new();
    model.open(&d);

    let orig_mode = std::fs::metadata(d.path()).unwrap().permissions().mode();
    std::fs::set_permissions(d.path(), std::fs::Permissions::from_mode(0o555)).unwrap();
    let guard = DirModeGuard { path: d.path().to_path_buf(), mode: orig_mode };
    model.app.set_note("m3", "must keep");
    model.app.mark_range(0.85, 0.95, &mut model.deck);
    let m4 = model.app.selected_mark_id().unwrap().to_string();
    assert!(model.app.has_unsaved_marks());
    drop(guard);

    // An external edit to m1 polled before saving must keep m3's dirty note and new m4.
    let mut ext = saved_marks(&d);
    ext.marks.iter_mut().find(|m| m.id == "m1").unwrap().note = "ext-m1".into();
    d.write("marks.json", &serde_json::to_string(&ext).unwrap());
    model.poll();
    assert_eq!(model.app.mark("m1").unwrap().note, "ext-m1");
    assert_eq!(model.app.mark("m3").unwrap().note, "must keep");
    assert!(model.app.mark(&m4).is_some());

    // Now test checked deletion while dirty: repeat write block briefly so m3 is dirty again.
    std::fs::set_permissions(d.path(), std::fs::Permissions::from_mode(0o555)).unwrap();
    let guard2 = DirModeGuard { path: d.path().to_path_buf(), mode: orig_mode };
    model.app.set_note("m3", "must keep 2");
    assert!(model.app.has_unsaved_marks());
    drop(guard2);

    let mut revs = std::collections::BTreeMap::new();
    revs.insert("m1".to_string(), super::marks::mark_revision(model.app.mark("m1").unwrap()));
    revs.insert("m2".to_string(), super::marks::mark_revision(model.app.mark("m2").unwrap()));
    let deleted = model.app.delete_marks_checked(&["m1".into(), "m2".into()], Some(&revs), &mut model.deck).unwrap();
    assert_eq!(deleted.unwrap().count(), 2);
    assert_eq!(model.app.mark("m3").unwrap().note, "must keep 2");
    assert_eq!(saved_marks(&d).marks.iter().find(|m| m.id == "m3").unwrap().note, "must keep 2");
    assert!(saved_marks(&d).marks.iter().any(|m| m.id == m4));
    assert!(model.app.undo_step(&mut model.deck));
    assert_eq!(model.app.mark("m3").unwrap().note, "must keep 2");
}

#[test]
fn ai_import_duplicate_redo_persists_remapped_receipt_to_disk() {
    let d = make_project("r5-p2-01-ai-dup-receipt");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None)]);
    let ai_doc = serde_json::json!({
        "schema_version": 1,
        "marks": [{"id":"m1a2b3c4d","start":0.5,"end":0.6,"kind":"noise","note":"ai-orig","amount":"normal","keep":["melody","timing"],"created":"2026-11-23T10:00:00.000+09:00"}]
    });
    d.write("ai_marks.json", &ai_doc.to_string());
    let mut model = Model::new();
    model.open(&d);
    model.poll();
    assert!(model.app.mark("m1a2b3c4d").is_some());
    assert!(model.app.undo_step(&mut model.deck));
    assert!(model.app.mark("m1a2b3c4d").is_none());

    // Place a manual mark Y at the same spot on disk before Redo.
    let mut disk = saved_marks(&d);
    disk.marks.push(blank_mark_for_test("m7ab24cde", 0.5, 0.6));
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());

    assert!(model.app.redo_step(&mut model.deck));
    assert_eq!(model.app.taken_ai_marks().get("m1a2b3c4d").map(String::as_str), Some("m7ab24cde"));
    // Verify persisted on disk even after closing and reopening.
    let disk_after = saved_marks(&d);
    assert_eq!(
        disk_after.taken_ai_marks.as_ref().and_then(|t| t.get("m1a2b3c4d")).map(String::as_str),
        Some("m7ab24cde")
    );
    let mut reopened = Model::new();
    reopened.open(&d);
    assert_eq!(reopened.app.taken_ai_marks().get("m1a2b3c4d").map(String::as_str), Some("m7ab24cde"));
}

#[test]
fn field_undo_after_unpolled_external_delete_clears_deck_band() {
    let d = make_project("r5-p2-02-undo-clears-band");
    write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None)]);
    let mut model = Model::new();
    model.open(&d);
    model.app.set_kind("m2", MarkKind::Beat);
    model.app.update_mark("m1", |m| {
        m.fmin = Some(900.0);
        m.fmax = Some(4000.0);
    });
    model.select(Some("m1"));
    model.app.toggle_band_solo(&mut model.deck);
    assert!(model.deck.player().soloed_band().is_some());

    // Externally delete m1 before polling, then undo m2's kind edit.
    let mut disk = saved_marks(&d);
    disk.marks.retain(|m| m.id != "m1");
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());

    assert!(model.app.undo_step(&mut model.deck));
    assert_eq!(model.app.selected_mark_id(), None);
    assert!(!model.app.band_solo);
    assert_eq!(model.deck.player().soloed_band(), None);
}

#[test]
fn reopening_same_project_with_unreadable_marks_preserves_markers_on_repair() {
    for (idx, (prior_poll, close_recover)) in [(false, false), (false, true), (true, false), (true, true)]
        .into_iter()
        .enumerate()
    {
        let d = make_project(&format!("r6-p1-01-reopen-{idx}"));
        write_marks5(&d, &[("m1", 0.1, 0.2, "open", None), ("m2", 0.5, 0.6, "open", None)]);
        let original = std::fs::read_to_string(d.path().join("marks.json")).unwrap();
        let mut model = Model::new();
        model.open(&d);
        assert_eq!(model.app.marks().len(), 2);

        std::fs::write(d.path().join("marks.json"), b"{broken").unwrap();
        if prior_poll {
            model.app.poll_files(&mut model.deck);
            assert!(model.app.marks_unreadable);
        }
        model.app.release_with_force(&model.deck, true).unwrap();
        model.app.open_with_force(d.path(), &mut model.deck, false).unwrap();
        assert!(model.app.marks_unreadable);
        assert_eq!(model.app.marks().len(), 2, "case {idx}: marks lost on reopen while unreadable");

        std::fs::write(d.path().join("marks.json"), &original).unwrap();
        if close_recover {
            model.app.close_project(&mut model.deck, false).unwrap();
        } else {
            model.app.poll_files(&mut model.deck);
            assert!(!model.app.marks_unreadable);
            assert_eq!(model.app.marks().len(), 2, "case {idx}: marks erased on repair poll");
        }
        let after = saved_marks(&d);
        let ids: Vec<&str> = after.marks.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids, vec!["m1", "m2"], "case {idx}: disk marks corrupted on repair");
    }
}

#[test]
fn dirty_merge_preserves_distinct_nearby_marker_and_restores_chronological_order() {
    let base = vec![
        blank_mark_for_test("a", 0.1, 0.2),
        blank_mark_for_test("b", 0.5, 0.6),
        blank_mark_for_test("c", 1.0, 1.1),
    ];
    // Local distinct mark D placed 6 ms from unchanged baseline mark C.
    let mut mine = base.clone();
    mine.push(blank_mark_for_test("d", 1.006, 1.106));

    // Case 1: file == base -> D must survive.
    let merged_same = crate::app::merge_after_stop(&base, &mine, &base);
    assert!(merged_same.iter().any(|m| m.id == "d"), "distinct nearby local mark D dropped when disk unchanged");

    // Case 2: external edit touches A only, C unchanged -> D must still survive.
    let mut file_a_edited = base.clone();
    file_a_edited[0].note = "external".into();
    let merged_a = crate::app::merge_after_stop(&base, &mine, &file_a_edited);
    assert!(merged_a.iter().any(|m| m.id == "d"), "distinct nearby local mark D dropped when unrelated A changed");
    assert_eq!(merged_a.iter().find(|m| m.id == "a").unwrap().note, "external");

    // Case 3 (P2-06): dirty move of C before B merged while A is deleted keeps chronological order [C, B].
    let mut moved_mine = base.clone();
    moved_mine[2].start = 0.25;
    moved_mine[2].end = 0.35;
    let file_no_a = vec![base[1].clone(), base[2].clone()];
    let merged_order = crate::app::merge_after_stop(&base, &moved_mine, &file_no_a);
    let ids: Vec<&str> = merged_order.iter().map(|m| m.id.as_str()).collect();
    assert_eq!(ids, vec!["c", "b"], "merged marks must stay chronologically sorted");
}

#[test]
fn reset_dismissed_findings_undo_preserves_other_sessions_dismissal() {
    let d = make_project("r6-p2-05-findings-delta");
    let mut h1 = Model::new();
    let mut h2 = Model::new();
    h1.open(&d);
    h2.open(&d);

    h1.app.dismiss_finding("A");
    assert!(h1.app.dismissed_findings.contains("A"));
    h1.app.reset_dismissed_findings();
    assert!(h1.app.dismissed_findings.is_empty());

    // Other session dismisses B concurrently after H1's reset.
    h2.app.dismiss_finding("B");
    assert!(h2.app.dismissed_findings.contains("B"));

    let read_dismissed = || -> BTreeSet<String> {
        let s: crate::model::AppSettingsFile =
            serde_json::from_str(&std::fs::read_to_string(d.path().join("app.json")).unwrap()).unwrap();
        s.dismissed_findings.unwrap_or_default().into_iter().collect()
    };

    // H1 Undo restores only A, keeping B.
    assert!(h1.app.undo_step(&mut h1.deck));
    assert_eq!(read_dismissed(), BTreeSet::from(["A".to_string(), "B".to_string()]));

    // H1 Redo removes only A, keeping B.
    assert!(h1.app.redo_step(&mut h1.deck));
    assert_eq!(read_dismissed(), BTreeSet::from(["B".to_string()]));
}

#[test]
fn ai_receipt_remap_survives_stale_session_unrelated_save() {
    use std::collections::BTreeMap;
    let d = make_project("r6-p2-03-receipt-merge");
    let mut f = crate::model::MarksFile::new(vec![
        blank_mark_for_test("m1", 0.1, 0.2),
        blank_mark_for_test("m2", 0.5, 0.6),
    ]);
    f.taken_ai_marks = Some(BTreeMap::from([("x".to_string(), "x".to_string())]));
    d.write("marks.json", &serde_json::to_string(&f).unwrap());

    let mut h1 = Model::new();
    let mut h2 = Model::new();
    h1.open(&d);
    h2.open(&d);

    // H1 remaps receipt x -> y on disk.
    let mut h1_file = saved_marks(&d);
    h1_file.taken_ai_marks = Some(BTreeMap::from([("x".to_string(), "y".to_string())]));
    d.write("marks.json", &serde_json::to_string(&h1_file).unwrap());
    h1.app.poll_files(&mut h1.deck);
    assert_eq!(h1.app.taken_ai_marks().get("x").map(String::as_str), Some("y"));

    // Unpolled stale H2 saves an unrelated note edit.
    h2.app.set_note("m1", "note from stale h2");
    assert_eq!(
        saved_marks(&d).taken_ai_marks.as_ref().and_then(|t| t.get("x")).map(String::as_str),
        Some("y"),
        "stale H2 note save must not revert H1's receipt remap"
    );

    // Reset H2 back to stale x->x receipt state and test checked delete too.
    let mut h3 = Model::new();
    let mut stale_disk = saved_marks(&d);
    stale_disk.taken_ai_marks = Some(BTreeMap::from([("x".to_string(), "x".to_string())]));
    d.write("marks.json", &serde_json::to_string(&stale_disk).unwrap());
    h3.open(&d);
    let m2_rev = crate::app::marks::mark_revision(h3.app.mark("m2").unwrap());
    let mut remapped_disk = saved_marks(&d);
    remapped_disk.taken_ai_marks = Some(BTreeMap::from([("x".to_string(), "y".to_string())]));
    d.write("marks.json", &serde_json::to_string(&remapped_disk).unwrap());

    let revs = BTreeMap::from([("m2".to_string(), m2_rev)]);
    h3.app.delete_marks_checked(&["m2".to_string()], Some(&revs), &mut h3.deck).unwrap();
    assert_eq!(
        saved_marks(&d).taken_ai_marks.as_ref().and_then(|t| t.get("x")).map(String::as_str),
        Some("y"),
        "stale H3 checked delete must not revert H1's receipt remap"
    );
}

#[test]
fn poll_vanished_selection_cleanup_never_clears_next_selected_mark() {
    let d = make_project("r6-p2-01-vanished-select");
    write_marks5(&d, &[("a", 0.1, 0.2, "open", None), ("b", 0.5, 0.6, "open", None)]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("a"));
    model.app.set_looping(true, &mut model.deck);
    assert!(model.looping());

    let mut disk = saved_marks(&d);
    disk.marks.retain(|m| m.id != "a");
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());

    model.app.poll_files(&mut model.deck);
    assert_eq!(model.app.selected_mark_id(), None);
    assert!(!model.looping(), "poll_files must clear loop of externally deleted selection immediately");
    assert!(model.app.pending_vanished_marks.is_empty());
    assert!(model.app.pending_vanished_open_id.is_none());

    model.select(Some("b"));
    assert_eq!(model.app.selected_mark_id(), Some("b"));
}

#[test]
fn two_distinct_nearby_local_additions_survive_merge_with_external_edit() {
    use std::collections::BTreeMap;
    let d = make_project("r7-p1-01-two-nearby");
    write_marks5(&d, &[("a", 0.05, 0.10, "open", None), ("b", 0.15, 0.20, "open", None), ("c", 0.30, 0.35, "open", None)]);
    let mut model = Model::new();
    model.open(&d);
    let rev_a = crate::app::marks::mark_revision(model.app.mark("a").unwrap());
    let rev_b = crate::app::marks::mark_revision(model.app.mark("b").unwrap());

    // Block writes with malformed marks.json while adding D and E locally.
    let valid_original = saved_marks(&d);
    std::fs::write(d.path().join("marks.json"), b"{broken").unwrap();
    model.app.poll_files(&mut model.deck);
    assert!(model.app.marks_unreadable);

    model.app.mark_range(0.50, 0.55, &mut model.deck);
    let d_id = model.app.selected_mark_id().unwrap().to_string();
    model.app.mark_range(0.70, 0.75, &mut model.deck);
    let e_id = model.app.selected_mark_id().unwrap().to_string();
    model.app.set_note(&d_id, "draft D");
    model.app.set_note(&e_id, "draft E");
    model.app.update_mark(&e_id, |m| {
        m.start = 0.506;
        m.end = 0.556;
    });
    assert_eq!(model.app.marks().len(), 5);

    // Repair marks.json with an unrelated external edit on C.
    let mut edited = valid_original;
    edited.marks.iter_mut().find(|m| m.id == "c").unwrap().note = "external C".into();
    d.write("marks.json", &serde_json::to_string(&edited).unwrap());
    model.app.poll_files(&mut model.deck);
    assert!(!model.app.marks_unreadable);

    let revs = BTreeMap::from([("a".to_string(), rev_a), ("b".to_string(), rev_b)]);
    model.app.delete_marks_checked(&["a".to_string(), "b".to_string()], Some(&revs), &mut model.deck).unwrap();
    let ids: Vec<&str> = model.app.marks().iter().map(|m| m.id.as_str()).collect();
    assert_eq!(ids, vec!["c", d_id.as_str(), e_id.as_str()]);
    assert_eq!(model.app.mark(&d_id).unwrap().note, "draft D");
    assert_eq!(model.app.mark(&e_id).unwrap().note, "draft E");
    assert_eq!(model.app.mark("c").unwrap().note, "external C");

    assert!(model.app.undo_step(&mut model.deck));
    let ids_after_undo: Vec<&str> = model.app.marks().iter().map(|m| m.id.as_str()).collect();
    assert_eq!(ids_after_undo, vec!["a", "b", "c", d_id.as_str(), e_id.as_str()]);
}

#[test]
fn moving_broken_marks_aside_before_close_or_reopen_preserves_retained_marks() {
    for mode in 0..3 {
        let d = make_project(&format!("r7-p1-05-broken-moved-{mode}"));
        write_marks5(&d, &[("a", 0.1, 0.2, "open", None), ("b", 0.5, 0.6, "open", None), ("c", 1.0, 1.1, "open", None)]);
        let mut model = Model::new();
        model.open(&d);
        model.app.set_note("c", "kept C");
        assert_eq!(model.app.marks().len(), 3);

        std::fs::write(d.path().join("marks.json"), b"{broken").unwrap();
        model.app.poll_files(&mut model.deck);
        assert!(model.app.marks_unreadable);

        // Move the broken file aside before the next poll.
        std::fs::rename(d.path().join("marks.json"), d.path().join("marks.broken.json")).unwrap();
        match mode {
            0 => model.app.close_project(&mut model.deck, false).unwrap(),
            1 => {
                model.app.release_with_force(&model.deck, true).unwrap();
                model.app.open_with_force(d.path(), &mut model.deck, false).unwrap();
                assert!(!model.app.marks_unreadable);
            }
            _ => {
                let other = make_project("r7-p1-05-other");
                model.app.open_with_force(other.path(), &mut model.deck, false).unwrap();
            }
        }
        let disk = saved_marks(&d);
        let ids: Vec<&str> = disk.marks.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids, vec!["a", "b", "c"], "mode {mode}: moved broken marks.json must recover retained copy");
        assert_eq!(disk.marks.iter().find(|m| m.id == "c").unwrap().note, "kept C");
    }

    // Control: normal external deletion when marks.json was NOT unreadable stays deleted.
    let d = make_project("r7-p1-05-normal-delete");
    write_marks5(&d, &[("a", 0.1, 0.2, "open", None)]);
    let mut model = Model::new();
    model.open(&d);
    std::fs::remove_file(d.path().join("marks.json")).unwrap();
    model.app.close_project(&mut model.deck, false).unwrap();
    assert!(!d.path().join("marks.json").exists(), "clean external deletion must not resurrect marks");
}

#[test]
fn explicit_archive_retires_stale_pending_unarchive_retry() {
    let d = make_project("r7-p2-02-archive-retires-retry");
    let mut model = Model::new();
    model.open(&d);
    let cand = "cards-b".to_string();

    // Queue pending unarchive via malformed app.json.
    std::fs::write(d.path().join("app.json"), b"{broken").unwrap();
    assert!(model.app.unarchive_candidate_for_render(&cand).is_err());
    assert!(model.app.pending_unarchive.contains_key(&cand));

    // Repair settings empty and explicitly archive cards-b before any poll.
    std::fs::write(d.path().join("app.json"), br#"{"schema_version":1,"lyrics_offset":0.0}"#).unwrap();
    assert!(model.app.try_archive(std::slice::from_ref(&cand)).unwrap());
    assert!(!model.app.pending_unarchive.contains_key(&cand));

    let s: crate::model::AppSettingsFile =
        serde_json::from_str(&std::fs::read_to_string(d.path().join("app.json")).unwrap()).unwrap();
    assert_eq!(s.archived_candidates, Some(vec![cand]));
}

#[test]
fn failed_settings_undo_and_redo_preserve_history_stack() {
    let d = make_project("r7-p2-03-settings-undo-fail");
    let mut model = Model::new();
    model.open(&d);
    let valid = br#"{"schema_version":1,"lyrics_offset":0.0}"#;

    // 1. Archive undo/redo failure keeps entry on stack (preserving archive_tokens on restore).
    std::fs::write(d.path().join("app.json"), valid).unwrap();
    model.app.try_archive(&["c1".into()]).unwrap();
    let archived_app_bytes = std::fs::read(d.path().join("app.json")).unwrap();
    std::fs::write(d.path().join("app.json"), b"{broken").unwrap();
    assert!(model.app.try_undo_step(&mut model.deck).is_err());
    assert_eq!(model.app.undo_name(), Some("보관"));
    std::fs::write(d.path().join("app.json"), &archived_app_bytes).unwrap();
    assert!(model.app.try_undo_step(&mut model.deck).unwrap());
    let unarchived_app_bytes = std::fs::read(d.path().join("app.json")).unwrap();
    std::fs::write(d.path().join("app.json"), b"{broken").unwrap();
    assert!(model.app.try_redo_step(&mut model.deck).is_err());
    assert_eq!(model.app.redo_name(), Some("보관"));
    std::fs::write(d.path().join("app.json"), &unarchived_app_bytes).unwrap();
    assert!(model.app.try_redo_step(&mut model.deck).unwrap());

    // 2. DismissFinding undo/redo failure keeps entry on stack.
    model.app.try_dismiss_finding("f1").unwrap();
    std::fs::write(d.path().join("app.json"), b"{broken").unwrap();
    assert!(model.app.try_undo_step(&mut model.deck).is_err());
    assert_eq!(model.app.undo_name(), Some("점검 항목 제외"));
    std::fs::write(d.path().join("app.json"), br#"{"schema_version":1,"lyrics_offset":0.0,"archived_candidates":["c1"],"dismissed_findings":["f1"]}"#).unwrap();
    assert!(model.app.try_undo_step(&mut model.deck).unwrap());
    std::fs::write(d.path().join("app.json"), b"{broken").unwrap();
    assert!(model.app.try_redo_step(&mut model.deck).is_err());
    assert_eq!(model.app.redo_name(), Some("점검 항목 제외"));
    std::fs::write(d.path().join("app.json"), br#"{"schema_version":1,"lyrics_offset":0.0,"archived_candidates":["c1"]}"#).unwrap();
    assert!(model.app.try_redo_step(&mut model.deck).unwrap());

    // 3. ResetDismissedFindings undo/redo failure keeps entry on stack.
    model.app.try_reset_dismissed_findings().unwrap();
    std::fs::write(d.path().join("app.json"), b"{broken").unwrap();
    assert!(model.app.try_undo_step(&mut model.deck).is_err());
    assert_eq!(model.app.undo_name(), Some("제외한 항목 다시 보기"));
    std::fs::write(d.path().join("app.json"), br#"{"schema_version":1,"lyrics_offset":0.0,"archived_candidates":["c1"]}"#).unwrap();
    assert!(model.app.try_undo_step(&mut model.deck).unwrap());
    std::fs::write(d.path().join("app.json"), b"{broken").unwrap();
    assert!(model.app.try_redo_step(&mut model.deck).is_err());
    assert_eq!(model.app.redo_name(), Some("제외한 항목 다시 보기"));
    std::fs::write(d.path().join("app.json"), br#"{"schema_version":1,"lyrics_offset":0.0,"archived_candidates":["c1"],"dismissed_findings":["f1"]}"#).unwrap();
    assert!(model.app.try_redo_step(&mut model.deck).unwrap());
}

#[test]
fn deferred_dirty_save_and_checked_delete_preserve_ambiguous_duplicate_ids() {
    use std::collections::BTreeMap;

    // 1. Blocked delete of A + exact duplicate A inserted on disk -> both A records preserved.
    let d1 = make_project("r8-p1-01-dup-exact");
    write_marks5(&d1, &[("a", 0.1, 0.2, "open", None), ("b", 0.5, 0.6, "open", None), ("c", 0.8, 0.9, "open", None)]);
    let mut m1 = Model::new();
    m1.open(&d1);
    let orig_a = saved_marks(&d1).marks.into_iter().find(|m| m.id == "a").unwrap();
    std::fs::write(d1.path().join("marks.json"), b"{broken").unwrap();
    m1.app.poll_files(&mut m1.deck);
    assert!(m1.app.marks_unreadable);
    m1.app.delete_mark("a", &mut m1.deck);
    let mut dup_disk = crate::model::MarksFile::new(vec![orig_a.clone(), orig_a.clone(), m1.app.mark("b").unwrap().clone(), m1.app.mark("c").unwrap().clone()]);
    d1.write("marks.json", &serde_json::to_string(&dup_disk).unwrap());
    m1.app.poll_files(&mut m1.deck);
    assert_eq!(m1.app.marks().iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), vec!["a", "a", "b", "c"]);
    assert_eq!(saved_marks(&d1).marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), vec!["a", "a", "b", "c"]);

    // 2. Blocked delete of A + differing second A -> both A records preserved verbatim.
    let d2 = make_project("r8-p1-01-dup-diff");
    write_marks5(&d2, &[("a", 0.1, 0.2, "open", None), ("b", 0.5, 0.6, "open", None), ("c", 0.8, 0.9, "open", None)]);
    let mut m2 = Model::new();
    m2.open(&d2);
    let orig_a2 = saved_marks(&d2).marks.into_iter().find(|m| m.id == "a").unwrap();
    let mut second_a2 = orig_a2.clone();
    second_a2.note = "second".into();
    std::fs::write(d2.path().join("marks.json"), b"{broken").unwrap();
    m2.app.poll_files(&mut m2.deck);
    m2.app.delete_mark("a", &mut m2.deck);
    dup_disk.marks = vec![orig_a2, second_a2, m2.app.mark("b").unwrap().clone(), m2.app.mark("c").unwrap().clone()];
    d2.write("marks.json", &serde_json::to_string(&dup_disk).unwrap());
    m2.app.poll_files(&mut m2.deck);
    let a_notes: Vec<&str> = m2.app.marks().iter().filter(|m| m.id == "a").map(|m| m.note.as_str()).collect();
    assert_eq!(a_notes, vec!["", "second"]);

    // 3. Blocked dirty edit on A + exact duplicate A -> both A records preserved verbatim.
    let d3 = make_project("r8-p1-01-dup-edit");
    write_marks5(&d3, &[("a", 0.1, 0.2, "open", None), ("b", 0.5, 0.6, "open", None), ("c", 0.8, 0.9, "open", None)]);
    let mut m3 = Model::new();
    m3.open(&d3);
    let orig_a3 = saved_marks(&d3).marks.into_iter().find(|m| m.id == "a").unwrap();
    std::fs::write(d3.path().join("marks.json"), b"{broken").unwrap();
    m3.app.poll_files(&mut m3.deck);
    m3.app.set_note("a", "local");
    dup_disk.marks = vec![orig_a3.clone(), orig_a3, m3.app.mark("b").unwrap().clone(), m3.app.mark("c").unwrap().clone()];
    d3.write("marks.json", &serde_json::to_string(&dup_disk).unwrap());
    m3.app.poll_files(&mut m3.deck);
    let disk3 = saved_marks(&d3);
    let a_notes3: Vec<&str> = disk3.marks.iter().filter(|m| m.id == "a").map(|m| m.note.as_str()).collect();
    assert_eq!(a_notes3, vec!["", ""]);

    // 4. Unrelated checked delete [B, C] while dirty delete A meets duplicate A -> AABC -> AA.
    let d4 = make_project("r8-p1-01-checked-del");
    write_marks5(&d4, &[("a", 0.1, 0.2, "open", None), ("b", 0.5, 0.6, "open", None), ("c", 0.8, 0.9, "open", None)]);
    let mut m4 = Model::new();
    m4.open(&d4);
    let disk4 = saved_marks(&d4);
    let orig_a4 = disk4.marks.iter().find(|m| m.id == "a").unwrap().clone();
    let b4 = disk4.marks.iter().find(|m| m.id == "b").unwrap().clone();
    let c4 = disk4.marks.iter().find(|m| m.id == "c").unwrap().clone();
    let revs = BTreeMap::from([
        ("b".to_string(), crate::app::marks::mark_revision(&b4)),
        ("c".to_string(), crate::app::marks::mark_revision(&c4)),
    ]);
    // Lock file block keeps marks_unreadable=false while dirty deletion is pending in memory.
    let lock_path = d4.path().join(".app-write.lock");
    let _ = std::fs::remove_file(&lock_path);
    std::fs::create_dir(&lock_path).unwrap();
    m4.app.delete_mark("a", &mut m4.deck);
    let _ = std::fs::remove_dir(&lock_path);
    d4.write("marks.json", &serde_json::to_string(&crate::model::MarksFile::new(vec![orig_a4.clone(), orig_a4, b4, c4])).unwrap());
    let deleted = m4.app.delete_marks_checked(&["b".into(), "c".into()], Some(&revs), &mut m4.deck).unwrap();
    assert_eq!(deleted.unwrap().count(), 2);
    assert_eq!(saved_marks(&d4).marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), vec!["a", "a"]);

    // 5. Blocked batch Redo [A, B] + duplicate B inserted on disk -> ABBC -> BBC.
    let d5 = make_project("r8-p1-01-batch-redo");
    write_marks5(&d5, &[("a", 0.1, 0.2, "open", None), ("b", 0.5, 0.6, "open", None), ("c", 0.8, 0.9, "open", None)]);
    let mut m5 = Model::new();
    m5.open(&d5);
    let orig_b5 = saved_marks(&d5).marks.into_iter().find(|m| m.id == "b").unwrap();
    let orig_a5 = saved_marks(&d5).marks.into_iter().find(|m| m.id == "a").unwrap();
    let orig_c5 = saved_marks(&d5).marks.into_iter().find(|m| m.id == "c").unwrap();
    m5.app.delete_marks(&["a".into(), "b".into()], &mut m5.deck);
    assert!(m5.app.undo_step(&mut m5.deck));
    let lock_path5 = d5.path().join(".app-write.lock");
    let _ = std::fs::remove_file(&lock_path5);
    std::fs::create_dir(&lock_path5).unwrap();
    assert!(m5.app.redo_step(&mut m5.deck));
    let _ = std::fs::remove_dir(&lock_path5);
    d5.write("marks.json", &serde_json::to_string(&crate::model::MarksFile::new(vec![orig_a5, orig_b5.clone(), orig_b5, orig_c5])).unwrap());
    m5.app.poll_files(&mut m5.deck);
    assert_eq!(saved_marks(&d5).marks.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), vec!["b", "b", "c"]);
}

#[test]
fn archive_refuses_candidate_chosen_externally_before_poll() {
    let d = make_project("r8-p2-02-desktop-archive");
    write_marks5(&d, &[("a", 0.1, 0.2, "open", None)]);
    let wav = std::fs::read(d.path().join("audio.wav")).unwrap();
    std::fs::create_dir_all(d.path().join("candidates")).unwrap();
    std::fs::write(d.path().join("candidates/ca.wav"), &wav).unwrap();
    d.write(
        "candidates.json",
        &serde_json::json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":"a","file":"candidates/ca.wav","label":"Fix A","created":"2026-12-20T00:00:00Z"}]}).to_string(),
    );
    let mut model = Model::new();
    model.open(&d);

    let mut disk = saved_marks(&d);
    disk.marks[0].status = "resolved".into();
    disk.marks[0].chosen_candidate_id = Some("ca".into());
    d.write("marks.json", &serde_json::to_string(&disk).unwrap());

    assert!(!model.app.try_archive(&["ca".into()]).unwrap());
    assert_eq!(model.app.mark("a").unwrap().chosen_candidate_id.as_deref(), Some("ca"));
    assert!(!d.path().join("app.json").exists() || {
        let s: crate::model::AppSettingsFile =
            serde_json::from_str(&std::fs::read_to_string(d.path().join("app.json")).unwrap()).unwrap();
        s.archived_candidates.is_none()
    });
}

#[test]
fn master_and_codec_enriched_state_and_listen_master_around() {
    let d = make_project("v021-master-codec");
    crate::audio::pcm::wav::write_f32(&d.join("audio.wav"), 2, 48000, &vec![0.0; 48000 * 2 * 4]).unwrap();
    d.write("project.json", r#"{"schema_version":1,"title":"v021-master-codec","slug":"v021-master-codec","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":4.0}"#);
    let wav = std::fs::read(d.path().join("audio.wav")).unwrap();
    std::fs::write(d.path().join("master-1.wav"), &wav).unwrap();
    std::fs::write(d.path().join("codec-apple.f32"), vec![0u8; 64]).unwrap();
    d.write(
        "master.json",
        &serde_json::json!({
            "schema_version": 1,
            "file": "master-1.wav",
            "created": "2026-12-28T00:00:00Z",
            "duration": 4.0,
            "sample_rate": 48000,
            "loudness": {
                "on": true, "mode": "true_peak_limit", "effective_mode": "true_peak_limit",
                "target": -14.0, "ceiling": -1.0,
                "before": {"i": -18.0, "tp": -2.0}, "after": {"i": -14.0, "tp": -1.0},
                "gain_db": 4.0, "stopped_by_peak": false, "target_met": true,
                "max_gr_db": 2.4, "max_gr_time_s": 1.5,
                "gr_peaks": [{"at": 1.5, "db": 2.4}]
            },
            "diagnostics": {"peak_time_s": 1.5, "clip_runs": 0, "low_corr": 0.9},
            "changed": [],
            "warnings": [],
            "inputs": {"fixes": [], "settings": {"denoise": false, "soften": false, "loudness": true, "target": -14.0, "ceiling": -1.0}}
        }).to_string(),
    );
    d.write(
        "codec.json",
        &serde_json::json!({
            "schema_version": 1, "recipe": 3, "master_file": "master-1.wav", "created": "2026-12-28T00:00:00Z",
            "sample_rate": 48000, "channels": 2,
            "master_tp": -1.0, "suggested_ceiling": -1.8,
            "previous_summary": {"master_file": "master-0.wav", "ceiling": -0.5, "worst_tp": 0.4, "over_ceiling_count": 1, "overs_samples": 0},
            "versions": [{
                "preset": "apple", "service": "Apple Music", "codec": "AAC", "file": "codec-apple.f32",
                "kbps": 256, "rate": 48000, "channels": 2,
                "tp": -0.2, "peak_margin": -0.8, "peak_time_s": 2.1,
                "overs": {"samples": 0, "count": 0, "places": []},
                "tp_peaks": [{"at": 2.1, "tp": -0.2}]
            }]
        }).to_string(),
    );
    let mut model = Model::new();
    model.open(&d);
    model.app.poll_files(&mut model.deck);
    model.app.loaded.insert(crate::audio::MASTER_SLOT);

    let st = model.app.state_json(&model.deck);
    assert_eq!(st["master"]["loudness"]["max_gr_time_s"], serde_json::json!(1.5));
    assert_eq!(st["master"]["loudness"]["gr_peaks"][0]["at"], serde_json::json!(1.5));
    assert_eq!(st["master"]["loudness"]["peak_time_s"], serde_json::json!(1.5));
    assert_eq!(st["codec"][0]["peak_margin"], serde_json::json!(-0.8));
    assert_eq!(st["codec"][0]["peak_time_s"], serde_json::json!(2.1));
    assert_eq!(st["codec"][0]["tp_peaks"][0]["tp"], serde_json::json!(-0.2));
    assert_eq!(st["codec_summary"]["suggested_ceiling"], serde_json::json!(-1.8));
    assert_eq!(st["codec_summary"]["previous_summary"]["worst_tp"], serde_json::json!(0.4));

    model.app.listen_master_around(Some((0.2, 2.2)), &mut model.deck);
    assert_eq!(model.deck.active_slot(), crate::audio::MASTER_SLOT);
    assert!(model.deck.looping());
    assert!((model.deck.cursor() - 0.2).abs() < 1e-6);

    // Point timestamp expands to [pt - 1.0, pt + 1.0] clamped to duration.
    model.app.listen_master_around(Some((2.0, 2.0)), &mut model.deck);
    assert!(model.deck.looping());
    assert_eq!(model.app.selection, Some((1.0, 3.0)));
    assert!((model.deck.cursor() - 1.0).abs() < 1e-6);

    // P2-02: Master longer than original song can still loop past original duration.
    let d_long = make_project("v021-master-longer");
    let mut long_buf = vec![0.0f32; 48000 * 2 * 7];
    long_buf[0] = 0.0;
    crate::audio::pcm::wav::write_f32(&d_long.join("master-long.wav"), 2, 48000, &long_buf).unwrap();
    d_long.write(
        "master.json",
        &serde_json::json!({
            "schema_version": 1, "file": "master-long.wav", "created": "2026-12-28T00:00:00Z",
            "duration": 7.0, "sample_rate": 48000,
            "loudness": {"on": true, "target": -14.0, "ceiling": -1.0, "before": {"i": -18.0, "tp": -2.0}, "after": {"i": -14.0, "tp": -1.0}, "gain_db": 4.0, "stopped_by_peak": false},
            "changed": [], "warnings": [],
            "inputs": {"fixes": [], "settings": {"denoise": false, "soften": false, "loudness": true, "target": -14.0, "ceiling": -1.0}}
        }).to_string(),
    );
    let mut m_long = Model::new();
    m_long.open(&d_long);
    let pcm = crate::audio::Pcm::load(&d_long.join("master-long.wav"), &d_long.join(".cache")).unwrap();
    m_long.deck.player().set_source(crate::audio::MASTER_SLOT, Some(pcm));
    m_long.app.poll_files(&mut m_long.deck);
    m_long.app.loaded.insert(crate::audio::MASTER_SLOT);
    assert_eq!(m_long.app.state_json(&m_long.deck)["master"]["duration"], serde_json::json!(7.0));
    m_long.app.listen_master_around(Some((6.0, 6.0)), &mut m_long.deck);
    assert_eq!(m_long.deck.active_slot(), crate::audio::MASTER_SLOT);
    assert!(m_long.deck.looping());
    assert_eq!(m_long.app.selection, Some((5.0, 7.0)));
    assert!((m_long.deck.cursor() - 5.0).abs() < 1e-6);
}
