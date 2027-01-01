//! `TransportTests.swift`, test for test: 처음으로 (the button and Home), and the timeline's lanes.
//!
//! The Mac tests drive `AppModel` and the AppKit timeline view; here the same steps go to what those two
//! are made of in this crate: [`Transport`] over a player with no device, [`Viewport`] and
//! [`TimelineLayout`].

use std::sync::Arc;

use crate::audio::transport::Transport;
use crate::audio::{OutputFormat, OutputKind, Pcm, Player};
use crate::layout::{Rect, TimelineLayout, Viewport, ZoomCommand};

/// `ProjectTestCase.makeProject`: a song of one silent second at 48 kHz, stereo, read into the original's slot.
fn open_project() -> Transport {
    let player = Arc::new(Player::with_output(48000.0, 2, OutputKind::Headless(OutputFormat { sample_rate: 48000.0, channels: 2 })));
    player.set_source(0, Some(Pcm::from_samples(2, 48000.0, vec![0.0; 96000]).unwrap()));
    Transport::new(player, 1.0)
}

#[test]
fn home_goes_back_to_the_start_and_ends_a_loop_elsewhere() {
    let mut model = open_project();
    model.seek(0.6);
    assert!((model.cursor() - 0.6).abs() < 1e-9);
    let _ = model.go_to_start(); // Home
    assert!(model.cursor().abs() < 1e-9);
    // looping a stretch that does not hold 0:00: going to the start ends the loop, as any move outside it does
    model.set_selection(Some((0.5, 0.8)));
    model.set_looping(true);
    assert_eq!(model.player().loop_range(), Some((0.5, 0.8)));
    let _ = model.go_to_start();
    assert!(model.cursor().abs() < 1e-9);
    assert!(!model.looping());
    assert_eq!(model.player().loop_range(), None, "and the player has none either");
}

#[test]
fn going_to_the_start_scrolls_the_timeline_there_at_the_same_zoom() {
    let mut model = open_project();
    assert_eq!(model.loaded_slots_mask() & 1, 1); // the song read: the view fits it once, then not again
    let mut c = Viewport::new(1200.0, model.duration());
    c.zoom_by(4.0, c.x(0.9)); // zoomed in near the end
    assert!(c.view_start > 0.1);
    let zoom = c.pps;
    let command = model.go_to_start();
    assert_eq!(command, ZoomCommand::Start);
    c.apply(command, model.cursor());
    assert!(c.view_start.abs() < 1e-9);
    assert!((c.pps - zoom).abs() < 1e-9, "the zoom stays");
}

/// An open marker: its fixed versions sit under the original, 차이 under them, then the two spectrograms
/// (원본 over the compared one); 음표 and the instruments follow and are reached by scrolling.
#[test]
fn timeline_layout_stacks_an_open_markers_lanes() {
    for (w, h) in [(960.0, 540.0), (1440.0, 850.0)] {
        let mut layout = TimelineLayout {
            stem_count: 4,
            gutter: TimelineLayout::GUTTER_STEMS,
            note_rows: 16,
            take_count: 4,
            paired_spectrum: true,
            ..TimelineLayout::new(Rect::new(0.0, 0.0, w, h), true)
        };
        assert_eq!(layout.wave().min_y(), layout.pinned_height() + TimelineLayout::SECTIONS + TimelineLayout::LYRICS);
        assert!(layout.wave().height >= TimelineLayout::WAVE_MIN);
        assert_eq!(layout.take_header_rect().min_y(), layout.wave().max_y());
        for i in 0..4 {
            assert_eq!(layout.take_rect(i).height, TimelineLayout::TAKE_ROW);
            assert_eq!(layout.take_rect(i).min_y(), layout.take_header_rect().max_y() + i as f64 * TimelineLayout::TAKE_ROW);
        }
        assert_eq!(layout.diff_rect().min_y(), layout.take_rect(3).max_y());
        let lanes = layout.spectro_lanes();
        assert_eq!(lanes.len(), 2);
        assert_eq!(lanes[0].min_y(), layout.diff_rect().max_y());
        assert_eq!(lanes[1].min_y(), lanes[0].max_y());
        assert!(lanes[0].height >= 100.0);
        assert_eq!(layout.notes_lane().min_y(), lanes[1].max_y());
        assert!(layout.stem_rect(0).min_y() > layout.notes_lane().max_y() - 0.5);
        // the instruments are below the fold, and scrolling to the bottom brings the last one in
        assert!(layout.max_scroll_y() > 0.0);
        layout.scroll_y = layout.max_scroll_y();
        assert!(layout.stem_rect(3).max_y() <= h + 0.5);
    }
    // one spectrogram while nothing is compared, folded to a strip when it is off
    let bounds = Rect::new(0.0, 0.0, 1440.0, 850.0);
    let single = TimelineLayout { gutter: TimelineLayout::GUTTER_STEMS, ..TimelineLayout::new(bounds, true) };
    assert_eq!(single.spectro_lanes().len(), 1);
    let folded = TimelineLayout { gutter: TimelineLayout::GUTTER_STEMS, ..TimelineLayout::new(bounds, false) };
    assert!(folded.spectro_lanes().is_empty());
    assert_eq!(folded.spectro_fold_lane().height, TimelineLayout::SPECTRO_FOLD);
}

#[test]
fn timeline_layout_keeps_spectrogram_and_12_stems_accessible_on_small_windows() {
    for (w, h) in [(960.0, 540.0), (1100.0, 760.0)] {
        for note_rows in [0, 16] {
            let mut layout = TimelineLayout { stem_count: 12, gutter: TimelineLayout::GUTTER_STEMS, note_rows, ..TimelineLayout::new(Rect::new(0.0, 0.0, w, h), true) };
            assert!(layout.spectro().height >= TimelineLayout::SPECTRO_MIN);
            assert!(layout.wave().height >= TimelineLayout::WAVE_MIN);
            if h == 540.0 || note_rows > 0 {
                assert!(layout.max_scroll_y() > 0.0);
            }
            // the pinned lanes: 곡 전체, the ruler and 마커
            assert_eq!(layout.overview_lane().min_y(), 0.0);
            assert_eq!(layout.ruler_lane().min_y(), layout.overview_height());
            assert_eq!(layout.markers_lane().max_y(), layout.pinned_height());

            // every stem has easy-to-hit height and is reachable between pinned markers and window bottom
            for i in 0..12 {
                layout.scroll_y = 0.0;
                let stem = layout.stem_rect(i);
                assert!(stem.height >= 26.0);
                layout.scroll_y = (stem.min_y() - layout.pinned_height()).max(0.0).min(layout.max_scroll_y());
                let scrolled_stem = layout.stem_rect(i);
                assert!(scrolled_stem.min_y() >= layout.pinned_height() - 0.5);
                assert!(scrolled_stem.max_y() <= h + 0.5);
            }

            // scrolling to bottom reveals the entire spectrogram below pinned lanes
            layout.scroll_y = layout.max_scroll_y();
            assert_eq!(layout.overview_lane().min_y(), 0.0);
            assert_eq!(layout.markers_lane().max_y(), layout.pinned_height());
            assert!(layout.spectro().min_y() >= layout.pinned_height());
            assert!(layout.spectro().max_y() <= h + 0.5);
        }
    }
}

#[test]
fn timeline_layout_axis_overrides_clamp_and_ignore_non_finite() {
    let bounds = Rect::new(0.0, 0.0, 1200.0, 800.0);
    let base = TimelineLayout { stem_count: 4, ..TimelineLayout::new(bounds, true) };
    let with_nan = TimelineLayout {
        overview_override: Some(f64::NAN),
        wave_override: Some(f64::INFINITY),
        spectro_override: Some(f64::NEG_INFINITY),
        stem_row_override: Some(f64::NAN),
        ..base.clone()
    };
    assert_eq!(with_nan.overview_height(), base.overview_height());
    assert_eq!(with_nan.wave().height, base.wave().height);
    assert_eq!(with_nan.spectro().height, base.spectro().height);
    assert_eq!(with_nan.stem_row(), base.stem_row());

    let low = TimelineLayout {
        overview_override: Some(10.0),
        wave_override: Some(10.0),
        spectro_override: Some(10.0),
        stem_row_override: Some(5.0),
        ..base.clone()
    };
    assert_eq!(low.overview_height(), TimelineLayout::OVERVIEW_DRAG_MIN);
    assert_eq!(low.wave().height, TimelineLayout::WAVE_DRAG_MIN);
    assert_eq!(low.spectro().height, TimelineLayout::SPECTRO_DRAG_MIN);
    assert_eq!(low.stem_row(), TimelineLayout::STEM_ROW_DRAG_MIN);

    let high = TimelineLayout {
        overview_override: Some(999.0),
        wave_override: Some(999.0),
        spectro_override: Some(999.0),
        stem_row_override: Some(999.0),
        ..base.clone()
    };
    assert_eq!(high.overview_height(), TimelineLayout::OVERVIEW_DRAG_MAX);
    assert_eq!(high.wave().height, TimelineLayout::WAVE_DRAG_MAX);
    assert_eq!(high.spectro().height, TimelineLayout::SPECTRO_DRAG_MAX);
    assert_eq!(high.stem_row(), TimelineLayout::STEM_ROW_DRAG_MAX);

    let low_win = TimelineLayout {
        overview_override: Some(220.0),
        ..TimelineLayout::new(Rect::new(0.0, 0.0, 960.0, 460.0), true)
    };
    assert_eq!(low_win.overview_height(), 460.0 - TimelineLayout::DETAIL_MIN_ROOM);

    assert_eq!(TimelineLayout::GUTTER_MIN, 148.0);
    assert_eq!(TimelineLayout::INSPECTOR_MIN, 328.0);

    // Monotonic stem-row drag at height 650 (auto wave height stays pinned).
    let h650 = TimelineLayout { stem_count: 4, ..TimelineLayout::new(Rect::new(0.0, 0.0, 1200.0, 650.0), true) };
    let h650_grow = TimelineLayout { stem_row_override: Some(38.0), ..h650.clone() };
    assert_eq!(h650_grow.wave().height, h650.wave().height);
    assert!(h650_grow.stem_rect(0).max_y() > h650.stem_rect(0).max_y());

    // Tall 900-high timeline: spectrogram drag stays continuous above 380.
    let h900 = TimelineLayout::new(Rect::new(0.0, 0.0, 1200.0, 900.0), true);
    let auto_spec = h900.spectro().height;
    assert!(auto_spec > TimelineLayout::SPECTRO_DRAG_MAX);
    let h900_drag = TimelineLayout { spectro_override: Some(auto_spec - 1.0), ..h900 };
    assert_eq!(h900_drag.spectro().height, auto_spec - 1.0);

    // Paired spectrum floor is 180.
    let paired = TimelineLayout {
        paired_spectrum: true,
        take_count: 1,
        spectro_override: Some(90.0),
        ..TimelineLayout::new(Rect::new(0.0, 0.0, 1200.0, 800.0), true)
    };
    assert_eq!(paired.spectro().height, 180.0);
}
