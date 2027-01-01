//! `TimelineFoldTests.swift`, test for test: the timeline's groups that fold (2026-12-13), the open marker's
//! fixed versions, the spectrogram, 음표 and the instruments; the pinned lanes that leave when the song has
//! nothing for them; the fixed versions' lane names.
//!
//! The Mac tests click the AppKit timeline and read its accessibility elements; here the same steps go to what
//! those are made of: [`SongApp`]'s fold state and [`TimelineLayout`]'s rectangles. Left out: that every lane
//! icon is an SF Symbol of the Mac (the WinUI shell has its own icons), hover shading and tooltips, and that the
//! fold settings never touch the Mac's `UserDefaults` (the shell keeps them; [`SongApp`] reads and writes no
//! settings store at all).

use super::folds::{take_label, TAKE_FOLD_AT};
use super::test_support::*;
use super::SongApp;
use crate::layout::{Group, Rect, TimelineLayout as L};
use crate::model::Candidate;

#[allow(clippy::too_many_arguments)]
fn layout(w: f64, h: f64, takes: usize, stems: usize, notes: usize, notes_folded: bool, stems_folded: bool, spectrum: bool) -> L {
    L {
        stem_count: stems,
        gutter: L::GUTTER_STEMS,
        note_rows: notes,
        take_count: takes,
        paired_spectrum: spectrum && takes > 0,
        notes_folded,
        stems_folded,
        ..L::new(Rect::new(0.0, 0.0, w, h), spectrum)
    }
}

fn plain(w: f64, h: f64, takes: usize) -> L {
    layout(w, h, takes, 0, 0, false, false, true)
}

// MARK: layout

#[test]
fn folded_fixed_versions_leave_one_lane_and_give_their_room_to_the_spectrogram() {
    // the window of the screenshot that started this: seven fixed versions against one
    let (seven, one) = (plain(1914.0, 1158.0, 7), plain(1914.0, 1158.0, 1));
    assert_eq!(one.take_rect(0).min_y(), one.take_header_rect().max_y());
    assert_eq!(one.diff_rect().min_y(), one.take_rect(0).max_y()); // 차이 right under the one lane
    assert_eq!(one.diff_rect().height, L::DIFF_ROW);
    assert_eq!(seven.spectro().min_y() - one.spectro().min_y(), 6.0 * L::TAKE_ROW); // 240 points higher
    // a laptop-sized window: each spectrogram 112 → 178 points (dual-stage top overview is 120pt)
    let heights = |l: &L| l.spectro_lanes().iter().map(|r| r.height).collect::<Vec<_>>();
    assert_eq!(heights(&plain(1440.0, 850.0, 7)), [112.0, 112.0]);
    assert_eq!(heights(&plain(1440.0, 850.0, 1)), [178.0, 178.0]);
    // with 음표 and the instruments open under it, their strip stays at the bottom
    assert_eq!(heights(&layout(1440.0, 850.0, 1, 4, 16, false, false, true)), [161.0, 161.0]);
}

#[test]
fn folded_notes_and_stems_are_one_row_each_and_in_view_at_an_open_marker() {
    let (w, h) = (1440.0, 850.0);
    let folded = layout(w, h, 1, 0, 0, true, true, true);
    assert_eq!(folded.notes_fold_lane().height, L::GROUP_HEADER);
    assert_eq!(folded.stems_fold_lane().height, 28.0);
    assert_eq!(folded.notes_lane(), Rect::ZERO);
    assert_eq!(folded.stems_lane(), Rect::ZERO);
    // under the spectrogram, one after the other, and the spectrogram leaves room for the rows themselves
    assert_eq!(folded.notes_fold_lane().min_y(), folded.spectro().max_y());
    assert_eq!(folded.stems_fold_lane().min_y(), folded.notes_fold_lane().max_y());
    assert_eq!(folded.content_bottom(), folded.stems_fold_lane().max_y());
    assert_eq!(folded.stems_fold_lane().max_y(), h);
    assert_eq!(folded.max_scroll_y(), 0.0); // no scrolling to see them
    // one folded, the other open: the strip that says "more below", as before
    let half = layout(w, h, 1, 4, 0, true, false, true);
    assert_eq!(half.notes_fold_lane().height, 28.0);
    assert_eq!(half.stems_header_rect().min_y(), half.notes_fold_lane().max_y());
    assert_eq!(half.spectro().max_y(), h - 34.0);
    assert_eq!(half.content_bottom(), half.stems_lane().max_y());
    // no marker open: the rows keep their place between 원본 and the spectrogram
    let none_open = layout(w, h, 0, 0, 0, true, true, true);
    assert_eq!(none_open.notes_fold_lane().min_y(), none_open.wave().max_y());
    assert_eq!(none_open.stems_fold_lane().min_y(), none_open.notes_fold_lane().max_y());
    assert_eq!(none_open.spectro().min_y(), none_open.stems_fold_lane().max_y());
    assert_eq!(none_open.spectro().max_y(), h);
    // a song with neither has neither row
    let neither = plain(w, h, 1);
    assert_eq!(neither.notes_fold_lane(), Rect::ZERO);
    assert_eq!(neither.stems_fold_lane(), Rect::ZERO);
    assert_eq!(neither.header_rect(Group::Notes), Rect::ZERO);
    assert_eq!(neither.header_rect(Group::Stems), Rect::ZERO);
}

#[test]
fn pinned_lanes_with_nothing_to_show_take_no_room() {
    let bounds = Rect::new(0.0, 0.0, 1200.0, 700.0);
    let full = L::new(bounds, false);
    assert_eq!(full.pinned_height(), L::PINNED);
    assert_eq!(full.sections_lane().min_y(), L::PINNED);
    assert_eq!(full.wave().min_y(), L::PINNED + L::SECTIONS + L::LYRICS);
    // no section names: scrollable 가사 moves up under pinned 마커
    let no_sections = L { has_sections: false, ..L::new(bounds, false) };
    assert_eq!(no_sections.sections_lane().height, 0.0);
    assert_eq!(no_sections.markers_lane().min_y(), L::OVERVIEW_IDEAL + L::RULER);
    assert_eq!(no_sections.wave().min_y(), L::PINNED + L::LYRICS);
    assert_eq!(no_sections.lyrics_lane().height, L::LYRICS);
    // no lyrics either: 곡 전체, the ruler and 마커 stay pinned
    let bare = L { has_sections: false, has_lyrics: false, ..L::new(bounds, false) };
    assert_eq!(bare.pinned_height(), L::PINNED);
    assert_eq!(bare.lyrics_lane().height, 0.0);
    assert_eq!(bare.lyrics_lane().max_y(), L::PINNED);
    assert_eq!(bare.wave().min_y(), L::PINNED);
    // the room goes to the lanes under them
    assert_eq!(bare.spectro_fold_lane().min_y(), bare.wave().max_y());
    assert_eq!(full.wave().height, L::WAVE_MAX);
    assert_eq!(bare.wave().height, L::WAVE_MAX);
}

#[test]
fn group_headers_are_the_header_columns_cell_folded_and_open() {
    let (w, h) = (1440.0, 850.0);
    let open = layout(w, h, 3, 4, 16, false, false, true);
    let shut = layout(w, h, 1, 0, 0, true, true, false);
    for l in [&open, &shut] {
        assert_eq!(l.header_rect(Group::Takes), Rect::new(0.0, l.take_header_rect().min_y(), L::GUTTER_STEMS, 36.0));
        for g in [Group::Spectrum, Group::Notes, Group::Stems] {
            assert_eq!(l.header_rect(g).height, 28.0);
            assert_eq!(l.header_rect(g).x, 0.0);
            assert_eq!(l.header_rect(g).width, L::GUTTER_STEMS);
        }
    }
    assert_eq!(open.header_rect(Group::Spectrum).min_y(), open.spectro().min_y()); // the top of the open lane's cell
    assert_eq!(open.header_rect(Group::Notes).min_y(), open.notes_lane().min_y());
    assert_eq!(open.header_rect(Group::Stems).max_y(), open.stems_lane().min_y()); // the strip over the rows
    assert_eq!(shut.header_rect(Group::Spectrum).min_y(), shut.spectro_fold_lane().min_y());
    assert_eq!(shut.header_rect(Group::Notes).min_y(), shut.notes_fold_lane().min_y());
    assert_eq!(shut.header_rect(Group::Stems).min_y(), shut.stems_fold_lane().min_y());
    assert!(!open.header_is_row(Group::Spectrum));
    assert!(shut.header_is_row(Group::Spectrum));
    // no marker open: no fixed versions' header
    assert_eq!(plain(w, h, 0).header_rect(Group::Takes), Rect::ZERO);
    // with the detail stage closed, none of the groups are shown
    let closed = L { detail_open: false, ..L::new(Rect::new(0.0, 0.0, w, h), false) };
    for g in [Group::Takes, Group::Spectrum, Group::Notes, Group::Stems] {
        assert_eq!(closed.header_rect(g), Rect::ZERO);
    }
}

// MARK: the fixed versions' fold

fn fixes(extra: &[Fix<'static>]) -> Vec<Fix<'static>> {
    let mut v: Vec<Fix<'static>> = vec![
        ("a1", Some(1), Some("m3")),
        ("a2", Some(2), Some("m3")),
        ("a3", Some(3), Some("m3")),
        ("b1", Some(1), Some("m4")),
        ("b2", Some(2), Some("m4")),
        ("b3", Some(3), Some("m4")),
        ("b4", Some(4), Some("m4")),
        ("c1", Some(1), Some("m1")),
    ];
    v.extend_from_slice(extra);
    v
}

/// A song with markers that have 3, 4, 1 and no fixed versions.
fn fold_project(name: &str) -> Project {
    let d = make_project(name);
    write_marks(&d, &[mark_row("m3", 0.10, 0.20), mark_row("m4", 0.30, 0.40), mark_row("m1", 0.50, 0.60), mark_row("m0", 0.70, 0.80)]);
    write_fixes(&d, &fixes(&[]));
    d
}

fn choices(app: &SongApp) -> Vec<(String, bool)> {
    app.take_fold_choice.iter().map(|(k, v)| (k.clone(), *v)).collect()
}

fn lane_ids(app: &SongApp) -> Vec<String> {
    app.take_lanes().into_iter().map(|c| c.id).collect()
}

#[test]
fn a_marker_with_four_fixed_versions_opens_folded_and_the_hand_set_choice_stays() {
    assert_eq!(TAKE_FOLD_AT, 4);
    let d = fold_project("foldrule");
    let mut model = Model::new();
    model.open(&d);
    assert!(!model.app.takes_folded());
    assert!(!model.app.can_fold_takes()); // no marker open
    model.select(Some("m3"));
    assert!(!model.app.takes_folded()); // three: all shown
    assert!(model.app.can_fold_takes());
    model.select(Some("m4"));
    assert!(model.app.takes_folded()); // four: folded
    model.app.set_takes_folded(false);
    assert!(!model.app.takes_folded());
    model.select(Some("m3"));
    model.app.toggle_takes_fold();
    assert!(model.app.takes_folded()); // folded by hand
    model.select(Some("m4"));
    assert!(!model.app.takes_folded()); // each marker keeps its own
    model.select(None);
    assert!(!model.app.takes_folded());
    model.select(Some("m3"));
    assert!(model.app.takes_folded());
    assert_eq!(choices(&model.app), [("m3".to_string(), true), ("m4".to_string(), false)]);
    // saying the same state twice changes nothing (the menu's switch and the env variable set, not toggle)
    model.app.set_takes_folded(true);
    model.app.set_takes_folded(true);
    assert!(model.app.takes_folded());
}

#[test]
fn a_fixed_version_arriving_at_an_open_marker_does_not_fold_its_lanes() {
    let d = fold_project("foldarrive");
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m3"));
    assert!(!model.app.takes_folded());
    write_fixes(&d, &fixes(&[("a4", Some(4), Some("m3"))]));
    model.poll();
    assert_eq!(model.app.shown_candidates(Some("m3")).len(), 4);
    assert!(!model.app.takes_folded()); // the new lane does not vanish as it comes
    assert!(choices(&model.app).is_empty()); // and nothing was chosen for the person
    model.select(Some("m4"));
    model.select(Some("m3"));
    assert!(model.app.takes_folded()); // opened again, it is a marker with four
    // a marker that had none: its first fixed versions follow the rule as they are read
    model.select(Some("m0"));
    assert!(!model.app.takes_folded());
    write_fixes(&d, &fixes(&[("a4", Some(4), Some("m3")), ("d1", Some(1), Some("m0")), ("d2", Some(2), Some("m0")), ("d3", Some(3), Some("m0")), ("d4", Some(4), Some("m0"))]));
    model.poll();
    assert_eq!(model.app.shown_candidates(Some("m0")).len(), 4);
    assert!(model.app.takes_folded());
}

#[test]
fn the_folded_lane_is_the_fixed_version_compared_with() {
    let d = fold_project("foldlane");
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m4"));
    assert!(model.app.takes_folded());
    let all: Vec<String> = model.app.all_takes().into_iter().map(|c| c.id).collect();
    assert_eq!(all, ["b1", "b2", "b3", "b4"]);
    assert_eq!(lane_ids(&model.app), ["b1"]); // none heard or chosen: the first
    let bounds = Rect::new(0.0, 0.0, 1200.0, 800.0);
    let l = model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0);
    assert_eq!(l.take_count, 1);
    assert_eq!(l.diff_rect().min_y(), l.take_rect(0).max_y());
    // the one chosen for the marker
    model.app.choose(Some("b3"), Some("m4"));
    assert_eq!(model.app.compare_fix().map(|c| c.id.clone()).as_deref(), Some("b3"));
    assert_eq!(lane_ids(&model.app), ["b3"]);
    // the one heard: its digit still plays it while it has no lane
    model.pump();
    assert!(model.app.loaded_slots().contains(&2));
    model.app.press_digit(2, &mut model.deck);
    assert_eq!(model.app.compare_fix().map(|c| c.id.clone()).as_deref(), Some("b2"));
    assert_eq!(lane_ids(&model.app), ["b2"]);
    // unfolded, every lane again
    model.app.set_takes_folded(false);
    assert_eq!(lane_ids(&model.app), ["b1", "b2", "b3", "b4"]);
    assert_eq!(model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0).take_count, 4);
}

#[test]
fn a_markers_only_fixed_version_has_nothing_to_fold() {
    let d = fold_project("foldone");
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m1"));
    let l = model.app.timeline_layout(Rect::new(0.0, 0.0, 1200.0, 800.0), L::GUTTER_STEMS, 0.0);
    assert_eq!(l.header_rect(Group::Takes).height, 36.0); // the header is there (the switch sits on it)
    assert!(!model.app.can_fold_takes()); // Ctrl+1 has nothing to act on
    model.app.set_takes_folded(true);
    model.app.toggle_takes_fold();
    assert!(!model.app.takes_folded());
    assert!(choices(&model.app).is_empty());
    assert_eq!(lane_ids(&model.app), ["c1"]);
    // two: the same header folds
    model.select(Some("m3"));
    assert!(model.app.can_fold_takes());
}

/// Two instruments and two parts' notes, as the engine writes them.
fn add_stems_and_notes(d: &Project) {
    std::fs::create_dir_all(d.join("stems")).unwrap();
    for part in ["vocals", "bass"] {
        std::fs::copy(d.join("audio.wav"), d.join(&format!("stems/{part}.wav"))).unwrap();
    }
    d.write(
        "stems.json",
        r#"{"schema_version":1,"parts":[
  {"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"gain":1.0,"take":1},
  {"part":"bass","name":"베이스","file":"stems/bass.wav","fix":false,"gain":1.0,"take":1}]}"#,
    );
    d.write(
        "melody.json",
        r#"{"schema_version":1,"hop":0.01,"tracks":[
  {"part":"bass","name":"베이스","source":"pitch","notes":[{"s":0.1,"e":0.4,"pitch":40,"cents":-3}]},
  {"part":"vocals","name":"보컬","source":"suno","notes":[{"s":0.1,"e":0.3,"pitch":64,"vel":90}]}]}"#,
    );
}

/// `testAClickOnAGroupsHeaderFoldsItAndOneBesideItDoesNot`, its model half: each group folds on its own, the
/// takes header names its marker and count, and unfolding brings back the part last shown.
#[test]
fn each_group_folds_on_its_own() {
    let d = fold_project("foldclick");
    add_stems_and_notes(&d);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m3"));
    model.app.set_show_spectrum(true);
    assert_eq!(model.app.note_part(), Some("vocals"));
    assert!(model.app.show_stems());
    let state = |a: &SongApp| [a.takes_folded(), a.show_spectrum(), a.notes_shown(), a.show_stems()];
    assert_eq!(state(&model.app), [false, true, true, true]);
    let bounds = Rect::new(0.0, 0.0, 1200.0, 1000.0);
    let l = model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0);
    assert!(!l.header_rect(Group::Takes).is_zero() && !l.header_rect(Group::Spectrum).is_zero());
    model.app.toggle_takes_fold();
    assert_eq!(state(&model.app), [true, true, true, true]);
    assert_eq!(model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0).take_count, 1);
    model.app.set_show_spectrum(false);
    assert_eq!(state(&model.app), [true, false, true, true]);
    // with the spectrogram folded, 음표 and the instruments are in view under it
    let l = model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0);
    for g in [Group::Notes, Group::Stems] {
        assert!(!l.header_rect(g).is_zero() && l.header_rect(g).max_y() <= bounds.height, "{g:?}");
    }
    model.app.toggle_notes_lane();
    assert_eq!(state(&model.app), [true, false, false, true]);
    model.app.set_show_stems(false);
    assert_eq!(state(&model.app), [true, false, false, false]);
    // folded, every header is a 28-point row (the fixed versions' 36)
    let l = model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0);
    assert_eq!(l.header_rect(Group::Takes).height, 36.0);
    for g in [Group::Spectrum, Group::Notes, Group::Stems] {
        assert_eq!(l.header_rect(g).height, 28.0);
        assert!(l.header_is_row(g));
    }
    assert_eq!(l.notes_fold_lane().height, 28.0);
    assert_eq!(l.stems_fold_lane().height, 28.0);
    // the takes header says whose fixed versions they are
    assert_eq!(model.app.takes_group_title().korean(), "마커 1의 수정본 3개");
    model.app.set_show_stems(true);
    model.app.toggle_notes_lane();
    model.app.toggle_takes_fold();
    model.app.set_show_spectrum(true);
    assert_eq!(state(&model.app), [false, true, true, true]);
    assert_eq!(model.app.note_part(), Some("vocals"));
}

#[test]
fn folding_the_stems_keeps_solo_and_mute_and_folding_the_notes_lets_the_picked_note_go() {
    let d = make_project("foldkeep");
    add_stems_and_notes(&d);
    let mut model = Model::new();
    model.open(&d);
    assert!(model.app.has_stems());
    assert!(model.app.has_notes());
    model.deck.set_stems(&[0], &[1]);
    let bounds = Rect::new(0.0, 0.0, 1200.0, 800.0);
    assert_eq!(model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0).stem_count, 2);
    model.app.set_show_stems(false);
    assert!(model.deck.stems_shaped()); // solo and mute stay with the transport
    let l = model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0);
    assert_eq!(l.stem_count, 0);
    assert_eq!(l.stems_fold_lane().height, 28.0);
    model.app.set_show_stems(true);
    assert!(model.deck.stems_shaped());
    assert_eq!(model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0).stem_count, 2);
    // 음표: the part last shown comes back; a note picked in the lane goes with the lane
    model.app.toggle_notes("bass");
    assert_eq!(model.app.note_part(), Some("bass"));
    let note = model.app.note_track().unwrap().notes[0].clone();
    model.app.pick_note("bass", note.pitch, note.s, note.e, false, &mut model.deck);
    assert!(model.app.picked_note().is_some());
    model.app.toggle_notes_lane();
    assert_eq!(model.app.note_part(), None);
    assert!(model.app.picked_note().is_none());
    assert!(!model.app.notes_shown());
    let l = model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0);
    assert_eq!(l.note_rows, 0);
    assert_eq!(l.notes_fold_lane().height, 28.0);
    model.app.toggle_notes_lane();
    assert_eq!(model.app.note_part(), Some("bass"));
    assert!(model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0).note_rows > 0);
    // the menu's switch says the state it wants: twice is once
    model.app.set_notes_shown(true);
    assert_eq!(model.app.note_part(), Some("bass"));
    model.app.set_notes_shown(false);
    model.app.set_notes_shown(false);
    assert_eq!(model.app.note_part(), None);
    assert_eq!(model.app.last_note_part(), Some("bass"));
}

#[test]
fn a_song_without_sections_or_lyrics_has_no_lane_for_them() {
    let d = make_project("foldpinned");
    let mut model = Model::new();
    model.open(&d);
    let bounds = Rect::new(0.0, 0.0, 1200.0, 800.0);
    assert!(model.app.words.is_empty());
    let l = model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0);
    assert!(!l.has_lyrics);
    assert!(!l.has_sections);
    assert_eq!(l.pinned_height(), L::PINNED);
    assert_eq!(l.wave().min_y(), L::PINNED);
    // closing the detail stage gives the whole window to the overview lane
    model.app.set_song_easy(true, &mut model.deck);
    let l = model.app.timeline_layout(bounds, L::GUTTER_STEMS, 0.0);
    assert!(!l.detail_open);
    assert_eq!(l.pinned_height(), bounds.height);
    assert_eq!(l.overview_lane(), bounds);
    assert_eq!(l.ruler_lane(), Rect::ZERO);
    assert_eq!(l.markers_lane(), Rect::ZERO);
    assert_eq!(l.wave(), Rect::ZERO);
    assert_eq!(l.takes_lane(), Rect::ZERO);
    assert_eq!(l.spectro(), Rect::ZERO);
    for g in [Group::Takes, Group::Spectrum, Group::Notes, Group::Stems] {
        assert_eq!(l.header_rect(g), Rect::ZERO);
    }
    assert!(!model.app.can_fold_takes());
    assert!(!model.app.has_lyrics(), "empty easy song must report has_lyrics false");
}

#[test]
fn dual_stage_elastic_overview_sticky_header_and_invariant_viewport() {
    use crate::layout::Viewport;
    let std_h = L::new(Rect::new(0.0, 0.0, 615.0, 484.0), false);
    assert_eq!(std_h.overview_height(), L::OVERVIEW_IDEAL);
    assert_eq!(std_h.pinned_height(), L::PINNED);

    let squeezed = L::new(Rect::new(0.0, 0.0, 615.0, 448.0), false);
    assert_eq!(squeezed.overview_height(), L::OVERVIEW_MIN);
    assert_eq!(squeezed.pinned_height(), L::OVERVIEW_MIN + L::DETAIL_PINNED);

    let closed = L { detail_open: false, ..L::new(Rect::new(0.0, 0.0, 615.0, 484.0), true) };
    assert_eq!(closed.overview_lane(), Rect::new(0.0, 0.0, 615.0, 484.0));
    assert_eq!(closed.ruler_lane(), Rect::ZERO);
    assert_eq!(closed.markers_lane(), Rect::ZERO);
    assert_eq!(closed.wave(), Rect::ZERO);
    assert_eq!(closed.takes_lane(), Rect::ZERO);
    assert_eq!(closed.spectro(), Rect::ZERO);
    assert_eq!(closed.max_scroll_y(), 0.0);

    let mut sticky = layout(615.0, 484.0, 4, 4, 16, false, false, true);
    assert!(!sticky.is_take_header_stuck());
    assert_eq!(sticky.diff_base_min_y(), sticky.diff_rect().min_y());
    assert_eq!(sticky.spectro_base_min_y(), sticky.spectro().min_y());
    sticky.scroll_y = sticky.takes_lane().min_y() - sticky.pinned_height() + 40.0;
    assert!(sticky.is_take_header_stuck());
    assert_eq!(sticky.take_header_rect().min_y(), sticky.pinned_height());
    sticky.scroll_y = sticky.max_scroll_y();
    let group_bottom = sticky.spectro().max_y();
    assert!(sticky.take_header_rect().min_y() <= group_bottom - L::TAKE_HEADER + 0.001);

    let mut v_plain = Viewport::new(615.0, 120.0);
    let v_easy = Viewport::easy(615.0, 120.0);
    assert_eq!(v_plain.overview_x(30.0), v_easy.overview_x(30.0));
    assert!((v_plain.overview_x_for(0.0, false) - Viewport::OVERVIEW_PAD).abs() < 1e-6);
    assert!((v_plain.overview_x_for(120.0, false) - (615.0 - Viewport::OVERVIEW_PAD)).abs() < 1e-6);
    v_plain.fit_all();
    assert!((v_plain.overview_x_for(0.0, true) - L::GUTTER_PLAIN).abs() < 1e-6);
    assert!((v_plain.overview_x_for(120.0, true) - 615.0).abs() < 1e-6);
    assert!((v_plain.overview_x_for(42.5, true) - v_plain.x(42.5)).abs() < 1e-6);
    assert!((v_plain.overview_t_for(v_plain.overview_x_for(42.5, true), true) - 42.5).abs() < 1e-6);
    assert!((v_plain.overview_t(v_plain.overview_x(42.5)) - 42.5).abs() < 1e-6);
    assert_eq!(v_plain.overview_t(0.0), 0.0);
    assert_eq!(v_plain.overview_t(999.0), 120.0);
}

#[test]
fn can_fold_takes_depends_only_on_fix_count_even_with_detail_stage_closed() {
    let d = fold_project("fold-compat");
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m3")); // 3 fixes
    assert!(model.app.can_fold_takes());
    model.app.set_song_easy(true, &mut model.deck);
    assert!(model.app.can_fold_takes());
    model.select(Some("m1")); // 1 fix
    assert!(!model.app.can_fold_takes());
}

// MARK: names on the lanes

#[test]
fn a_strength_group_writes_its_recipe_once_and_then_only_the_strength() {
    let fix = |id: &str, label: &str, group: Option<&str>, strength: Option<&str>| -> Candidate {
        let mut v = serde_json::json!({"id": id, "label": label, "file": format!("candidates/{id}.wav"), "mark_id": "m"});
        if let Some(g) = group {
            v["group"] = g.into();
        }
        if let Some(s) = strength {
            v["strength"] = s.into();
        }
        serde_json::from_value(v).unwrap()
    };
    let app = SongApp::new();
    let takes = [
        fix("a", "치익 소리 줄임", Some("g1"), Some("soft")),
        fix("b", "치익 소리 줄임", Some("g1"), Some("normal")),
        fix("c", "치익 소리 줄임", Some("g1"), Some("hard")),
        fix("d", "딸깍 소리 지움", None, None),
        fix("e", "치익 소리 줄임", Some("g2"), Some("soft")),
    ];
    let title = |c: &Candidate| app.title_of(c);
    let labels: Vec<_> = (0..takes.len()).map(|i| take_label(i, &takes, &title)).collect();
    let names: Vec<String> = labels.iter().map(|l| l.name.korean()).collect();
    let subs: Vec<Option<String>> = labels.iter().map(|l| l.sub.as_ref().map(|s| s.korean())).collect();
    assert_eq!(names, ["치익 소리 줄임", "보통", "세게", "딸깍 소리 지움", "치익 소리 줄임"]);
    assert_eq!(subs, [Some("약하게".to_string()), None, None, None, Some("약하게".to_string())]);
    // folded to one lane, it is a first lane: the whole name
    let one = take_label(0, &takes[2..3], &title);
    assert_eq!(one.name.korean(), "치익 소리 줄임");
    assert_eq!(one.sub.map(|s| s.korean()).as_deref(), Some("세게"));
}

// MARK: what is kept, and what is not

#[test]
fn another_project_or_none_starts_with_no_folds_chosen() {
    let d = fold_project("foldreset");
    add_stems_and_notes(&d);
    let other = fold_project("foldreset2");
    add_stems_and_notes(&other);
    let mut model = Model::new();
    model.open(&d);
    model.select(Some("m3"));
    model.app.set_takes_folded(true);
    model.app.toggle_notes("bass");
    assert_eq!(choices(&model.app), [("m3".to_string(), true)]);
    assert_eq!(model.app.last_note_part(), Some("bass"));
    // the same project opened again keeps them (as it keeps its undo steps)
    model.open(&d);
    assert_eq!(choices(&model.app), [("m3".to_string(), true)]);
    // another one: the same marker ids there mean other markers
    model.open(&other);
    assert!(choices(&model.app).is_empty());
    assert!(!model.app.takes_folded());
    assert_eq!(model.app.note_part(), Some("vocals")); // not the part the other song showed
    model.select(Some("m3"));
    assert!(!model.app.takes_folded()); // three, and no choice carried over
    model.select(Some("m4"));
    assert!(model.app.takes_folded());
    model.app.set_takes_folded(false);
    model.app.toggle_notes("bass");
    model.app.toggle_notes_lane();
    assert_eq!(model.app.last_note_part(), Some("bass"));
    // closed: nothing left for the next song
    model.app.close_project(&mut model.deck, false).unwrap();
    assert!(choices(&model.app).is_empty());
    assert_eq!(model.app.last_note_part(), None);
    assert!(!model.app.takes_folded());
    assert!(!model.app.can_fold_takes());
    model.open(&d);
    model.select(Some("m4"));
    assert!(model.app.takes_folded()); // the rule again, not the old choice
    assert_eq!(model.app.note_part(), Some("vocals"));
}

/// The spectrogram keeps two preferences: one for the rest of the song, one at a marker with fixed versions.
#[test]
fn the_spectrogram_follows_the_preference_of_where_it_is() {
    let d = fold_project("foldspectrum");
    let mut model = Model::new();
    model.open(&d);
    assert_eq!(model.app.spectrum_preferences(), (false, true));
    assert!(!model.app.show_spectrum());
    model.select(Some("m3"));
    assert!(model.app.show_spectrum()); // at a marker with fixed versions
    model.app.set_show_spectrum(false);
    assert_eq!(model.app.spectrum_preferences(), (false, false));
    model.select(None);
    model.app.set_show_spectrum(true);
    assert_eq!(model.app.spectrum_preferences(), (true, false));
    model.select(Some("m4"));
    assert!(!model.app.show_spectrum());
    model.select(Some("m0")); // no fixed versions: the rest's
    assert!(model.app.show_spectrum());
}
