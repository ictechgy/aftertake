//! `EasyTests.swift`, test for test: 쉽게 다듬기 (2026-12-13), the same markers and fixes as the detailed side,
//! reached by naming a sound.
//!
//! Left out, because they test the Mac's own settings store, not the song screen: that tests start on the
//! detailed side without saving the choice (`UserDefaults`), and the first-launch question (`askSide`,
//! `chooseSide`), which the WinUI shell keeps in its own settings. The side starts detailed here too
//! ([`SongApp::new`]), which the first test checks.

use super::easy::{easy_text, EasySound};
use super::test_support::*;
use super::SongApp;
use crate::model::text::fmt;
use crate::model::{Finding, MarkAmount, MarkKind, SessionFile};

fn on_kinds(m: &Model, id: &str) -> Vec<String> {
    let mark = m.app.mark(id).unwrap().clone();
    m.app.cards(&mark).into_iter().filter(|c| c.on).map(|c| c.kind).collect()
}

#[test]
fn tests_start_on_the_detailed_side() {
    let app = SongApp::new();
    assert!(!app.song_easy()); // the other tests were written for this side
}

#[test]
fn a_dragged_stretch_becomes_a_marker_and_repeats() {
    let d = make_project("easy-drag");
    let mut model = Model::easy(&d);
    model.app.mark_range(0.3, 0.9, &mut model.deck);
    let m = model.app.selected_mark().unwrap().clone();
    assert_eq!(model.app.marks().len(), 1);
    close(m.start, 0.3, 0.001); // the stretch as dragged, not the last 5 s
    close(m.end, 0.9, 0.001);
    assert_eq!(m.kind, MarkKind::Noise);
    assert_eq!(model.app.selection(), None);
    assert!(model.looping());
    assert_eq!(model.app.active_slot(), 0); // on the original
    assert_eq!(model.app.easy_outside(&m), None);
    model.app.mark_range(0.5, 0.52, &mut model.deck); // a slip of the mouse is not a place
    assert_eq!(model.app.marks().len(), 1);
    model.app.mark_range(-2.0, 0.2, &mut model.deck); // dragged past the song's start: held at 0
    assert_eq!(model.app.marks().len(), 2);
    close(model.app.selected_mark().unwrap().start, 0.0, 0.001);
}

#[test]
fn naming_a_sound_turns_on_its_one_card() {
    let d = make_project("easy-fix");
    write_marks(&d, &[mark_row("m1", 0.2, 0.7)]);
    let mut model = Model::easy(&d);
    model.app.easy_fix("m1", EasySound::Hiss);
    let _ = model.app.take_engine_requests();
    let m = model.app.marks()[0].clone();
    assert_eq!(on_kinds(&model, "m1"), ["denoise"]);
    assert_eq!(m.note, EasySound::Hiss.label().korean());
    assert_eq!(model.app.easy_card(&m), Some(crate::model::CardKind::Denoise));
    assert!(model.app.easy_making(&m)); // its fix is on the way: not the question again
    model.cancel_renders();
    // another sound: the card and the name follow
    model.app.easy_fix("m1", EasySound::Sibilant);
    model.cancel_renders();
    let m = model.app.marks()[0].clone();
    assert_eq!(on_kinds(&model, "m1"), ["deess"]);
    assert_eq!(m.note, EasySound::Sibilant.label().korean());
    // a note the person wrote is theirs to keep
    model.app.update_mark("m1", |x| x.note = "후렴 첫 줄".into());
    model.app.easy_fix("m1", EasySound::Click);
    model.cancel_renders();
    let m = model.app.marks()[0].clone();
    assert_eq!(m.note, "후렴 첫 줄");
    assert_eq!(on_kinds(&model, "m1"), ["declick"]);
}

#[test]
fn what_suno_has_to_redo_gets_no_card() {
    let d = make_project("easy-suno");
    write_marks(&d, &[mark_row("m1", 0.2, 0.7), mark_row("m2", 0.8, 0.9)]);
    let mut model = Model::easy(&d);
    model.app.easy_fix("m1", EasySound::Lyrics);
    model.app.easy_fix("m2", EasySound::Melody);
    assert!(model.no_render()); // nothing is made for them
    let a = model.app.mark("m1").unwrap().clone();
    let b = model.app.mark("m2").unwrap().clone();
    assert_eq!(a.kind, MarkKind::Other);
    assert_eq!(a.note, EasySound::Lyrics.label().korean());
    assert_eq!(model.app.easy_outside(&a), Some(EasySound::Lyrics));
    assert_eq!(b.kind, MarkKind::Melody);
    assert_eq!(model.app.easy_outside(&b), Some(EasySound::Melody));
    assert!(!model.app.easy_making(&a));
    assert_eq!(model.app.easy_state(&a).text.korean(), "Suno에서 고칠 것");
    // an ordinary 기타 marker with its own note is not taken for one
    model.app.update_mark("m1", |x| x.note = "숨소리".into());
    assert_eq!(model.app.easy_outside(model.app.mark("m1").unwrap()), None);
}

#[test]
fn the_level_moves_the_card_that_is_on() {
    let d = make_project("easy-level");
    write_marks(&d, &[mark_row("m1", 0.2, 0.7)]);
    let mut model = Model::easy(&d);
    model.app.easy_fix("m1", EasySound::Hiss);
    let first = |model: &Model| {
        let m = model.app.marks()[0].clone();
        model.app.cards(&m).into_iter().find(|c| c.on).unwrap().amount
    };
    let base = first(&model);
    model.app.set_easy_level("m1", MarkAmount::Hard);
    assert_eq!(model.app.marks()[0].amount, MarkAmount::Hard);
    close(first(&model), (base * 0.8 / 0.5 * 100.0).round() / 100.0, 0.001);
    assert_eq!(on_kinds(&model, "m1"), ["denoise"]);
    model.app.set_easy_level("m1", MarkAmount::Soft);
    assert_eq!(model.app.marks()[0].amount, MarkAmount::Soft);
    close(first(&model), base * 0.3 / 0.5, 0.011);
    model.cancel_renders();
}

const SIBILANCE_CHECKUP: &str = r#"{"schema_version":1,"checks":[{"check":"sibilance","name":"ㅅ·ㅈ·ㅊ 소리","found":1,"ran":true}],"findings":[
  {"id":"sibilance-0.4","check":"sibilance","scope":"place","start":0.4,"end":0.58,"fmin":5000,"fmax":10000,"score":7,
   "kind":"noise","title":"「소리」의 'ㅅ' 소리가 날카로운 것 같아요","detail":"이 곡의 다른 ㅅ·ㅈ·ㅊ보다 7dB 세요",
   "chain":[{"kind":"deess","on":true,"amount":0.4}]},
  {"id":"top","check":"top","scope":"song","score":1,"kind":"other","title":"15kHz 위 고음이 거의 없어요","detail":""}]}"#;

#[test]
fn a_found_place_is_named_in_plain_words_and_heard_with_what_is_around_it() {
    let d = make_project("easy-found");
    d.write("checkup.json", SIBILANCE_CHECKUP);
    let mut model = Model::easy(&d);
    let f = model.app.shown_findings().into_iter().find(|f| f.id == "sibilance-0.4").unwrap().clone();
    let top = model.app.shown_findings().into_iter().find(|f| f.id == "top").unwrap().clone();
    assert!(super::easy::easy_fixable(&f));
    assert!(!super::easy::easy_fixable(&top)); // told, not fixed
    model.app.easy_accept(&f.id, &mut model.deck);
    model.cancel_renders();
    let m = model.app.selected_mark().unwrap().clone();
    assert_eq!(m.note, "ㅅ 소리가 따가워요"); // not the finding's 치찰음 and dB
    assert_eq!(on_kinds(&model, &m.id), ["deess"]);
    close(m.start, 0.4, 0.001); // the marker keeps the finding's span
    close(m.end, 0.58, 0.001);
    assert!(model.looping());
    // 0.18 s is a stutter: the easy side repeats it with what is around it (here the whole 1 s song)
    assert_eq!(model.app.loop_range(), Some((0.0, 1.0)));
    model.app.set_song_easy(false, &mut model.deck);
    let (a, b) = model.app.loop_range().unwrap(); // the detailed side: the marker itself
    close(a, 0.4, 0.001);
    close(b, 0.58, 0.001);
}

#[test]
fn every_check_has_plain_words() {
    let finding = |check: &str| -> Finding {
        serde_json::from_value(serde_json::json!({"id": check, "check": check, "scope": "song", "kind": "other", "title": "t", "detail": "d"})).unwrap()
    };
    for check in ["sibilance", "resonance", "clipping", "level", "stereo", "top", "ending", "pitch"] {
        let t = easy_text(&finding(check));
        let (title, detail) = t.unwrap_or_else(|| panic!("{check}"));
        for word in ["dB", "kHz", "Hz", "LUFS", "치찰음"] {
            assert!(!title.korean().contains(word), "{check}: {word}");
            assert!(!detail.korean().contains(word), "{check}: {word}");
        }
    }
    assert!(easy_text(&finding("new-check")).is_none());
}

#[test]
fn opening_a_marker_repeats_it_only_on_the_easy_side() {
    let d = make_project("easy-open");
    write_marks(&d, &[mark_row("m1", 0.2, 0.7)]);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m1"));
    assert!(!model.looping()); // the detailed side: as before
    model.select(None);
    model.app.set_song_easy(true, &mut model.deck);
    model.select(Some("m1"));
    assert!(model.looping());
}

#[test]
fn places_over_the_waveform_are_markers_and_found_places() {
    let d = make_project("easy-places");
    d.write(
        "checkup.json",
        r#"{"schema_version":1,"checks":[{"check":"sibilance","name":"ㅅ·ㅈ·ㅊ 소리","found":1,"ran":true}],"findings":[
  {"id":"sibilance-0.1","check":"sibilance","scope":"place","start":0.1,"end":0.2,"fmin":5000,"fmax":10000,"score":7,
   "kind":"noise","title":"t","detail":"d","chain":[{"kind":"deess","on":true,"amount":0.4}]},
  {"id":"top","check":"top","scope":"song","score":1,"kind":"other","title":"t","detail":""}]}"#,
    );
    let hiss = EasySound::Hiss.label().korean();
    write_marks(
        &d,
        &[
            format!(r#"{{"id":"m1","start":0.4,"end":0.6,"kind":"noise","note":"{hiss}","amount":"normal","keep":[],"status":"open","created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:00.000+09:00"}}"#),
            r#"{"id":"m2","start":0.7,"end":0.9,"kind":"noise","note":"","amount":"normal","keep":[],"status":"resolved","chosen_candidate_id":"original","created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:00.000+09:00"}"#.to_string(),
        ],
    );
    let mut model = Model::easy(&d);
    let places = model.app.easy_places();
    let ids: Vec<&str> = places.iter().map(|p| p.id.as_str()).collect();
    assert_eq!(ids, ["f-sibilance-0.1", "m-m1", "m-m2"]); // in song order; the song-wide note is no place
    assert_eq!(places[0].label.korean(), "0:00 ㅅ 소리"); // two or three words, not the finding's sentence
    assert_eq!(places[0].mark_id, None);
    assert!(!places[0].done);
    assert_eq!(places[1].label.korean(), "0:00 쉬— 잡음");
    assert_eq!(places[1].mark_id.as_deref(), Some("m1"));
    assert!(!places[1].done);
    assert_eq!(places[2].label.korean(), "0:00 원본 유지"); // finished: drawn grey
    assert!(places[2].done);
    // a found place that became a marker is one place, the marker's
    model.app.easy_accept("sibilance-0.1", &mut model.deck);
    model.cancel_renders();
    let places = model.app.easy_places();
    assert_eq!(places.len(), 3);
    assert_eq!(places[0].label.korean(), "0:00 ㅅ 소리");
    assert!(places[0].mark_id.is_some());
    assert_eq!(fmt::clock(0.4), "0:00");
}

#[test]
fn closing_a_song_goes_back_to_the_list_and_keeps_its_work() {
    let d = make_project("easy-close");
    write_marks(&d, &[mark_row("m1", 0.2, 0.7)]);
    let mut model = Model::easy(&d);
    model.select(Some("m1"));
    model.app.close_project(&mut model.deck, false).unwrap();
    assert_eq!(model.app.root(), None); // the start screen
    assert!(model.app.marks().is_empty());
    assert_eq!(model.app.selected_mark_id(), None);
    assert!(!model.deck.is_playing());
    assert!(model.app.easy_places().is_empty());
    let saved: SessionFile = crate::files::ProjectFiles::new(d.path()).read("session.json").unwrap();
    assert_eq!(saved.open, Some(false)); // an AI reading the folder sees it is closed
    model.app.close_project(&mut model.deck, false).unwrap(); // nothing open: nothing to do
    model.open(&d);
    let ids: Vec<&str> = model.app.marks().iter().map(|m| m.id.as_str()).collect();
    assert_eq!(ids, ["m1"]); // the work is as it was left
}

/// Windows: a memo written in the person's language (the shell gave the words) is still that sound, and so is
/// one in Korean.
#[test]
fn a_sound_named_in_another_language_is_still_that_sound() {
    let d = make_project("easy-words");
    write_marks(&d, &[mark_row("m1", 0.2, 0.7), mark_row("m2", 0.8, 0.9)]);
    let mut model = Model::easy(&d);
    let mut words = std::collections::BTreeMap::new();
    words.insert(EasySound::Hiss.label_key().to_string(), "Hiss".to_string());
    model.app.set_note_words(words);
    model.app.easy_fix("m1", EasySound::Hiss);
    model.cancel_renders();
    let m1 = model.app.mark("m1").unwrap().clone();
    assert_eq!(m1.note, "Hiss");
    assert_eq!(model.app.easy_sound_of(&m1), Some(EasySound::Hiss));
    model.app.update_mark("m2", |x| x.note = EasySound::Hiss.label().korean());
    assert_eq!(model.app.easy_sound_of(model.app.mark("m2").unwrap()), Some(EasySound::Hiss));
    // another sound renames a memo in either language
    model.app.easy_fix("m2", EasySound::Click);
    model.cancel_renders();
    assert_eq!(model.app.mark("m2").unwrap().note, "톡, 틱 튀는 소리");
}
