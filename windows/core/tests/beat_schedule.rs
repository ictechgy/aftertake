use std::collections::BTreeMap;

use aftertake_core::beat::schedule::{Schedule, SAMPLE_RATE};
use aftertake_core::beat::BeatMixer;
use aftertake_core::model::beat::BeatDocument;
use serde::Deserialize;

#[derive(Deserialize)]
struct Golden {
    document: BeatDocument,
    sample_rate: u32,
    frames_per_step: u64,
    section_boundaries: Vec<u64>,
    events: Vec<Event>,
    mix: BTreeMap<String, Mix>,
}

#[derive(Debug, Deserialize)]
struct Event {
    row: String,
    step: u64,
    frame: u64,
}

#[derive(Deserialize)]
struct Mix {
    gain_db: f64,
    pan: f32,
    room_send: f32,
}

#[test]
fn multi_bar_pattern_fill_and_canonical_mix() {
    let golden: Golden =
        serde_json::from_str(include_str!("../../../contract/golden/beat-schedule.json")).unwrap();
    let doc = golden.document;
    assert!(doc.mixer.is_none());
    let schedule = Schedule::compile(&doc);
    assert_eq!(SAMPLE_RATE, golden.sample_rate);
    assert_eq!(
        schedule.frames_per_bar,
        (16 * golden.frames_per_step) as f64
    );
    let mut boundaries = vec![0];
    let mut bars = 0;
    for section in &doc.sections {
        bars += section.bars;
        boundaries.push((bars as f64 * schedule.frames_per_bar).round() as u64);
    }
    assert_eq!(boundaries, golden.section_boundaries);
    assert_eq!(Some(&schedule.total_frames), boundaries.last());
    assert_eq!(schedule.events.len(), golden.events.len());
    for (actual, expected) in schedule.events.iter().zip(golden.events) {
        assert_eq!(schedule.rows[actual.row_idx], expected.row, "{expected:?}");
        assert_eq!(
            actual.frame,
            expected.step * golden.frames_per_step,
            "{expected:?}"
        );
        assert_eq!(actual.frame, expected.frame, "{expected:?}");
    }

    let mixer = BeatMixer::new(doc);
    assert_eq!(mixer.schedule(), &schedule);
    assert_eq!(mixer.rows().len(), golden.mix.len());
    for row in mixer.rows() {
        let expected = &golden.mix[&row.id];
        assert_eq!(row.gain_db, expected.gain_db, "{}", row.id);
        assert_eq!(row.pan, expected.pan, "{}", row.id);
        assert_eq!(row.room_send, expected.room_send, "{}", row.id);
    }
}
