//! `PlayerTests.swift` (`ModelTests`), test for test, but for the one that needs the beat editor's mixer
//! (`testBeatMixerReclaimReleasesRetiredAndFinishedAuditions`: `BeatMixer` is not part of this crate).

use std::sync::Mutex;

use super::pcm::{wav, Pcm};
use crate::analysis::{Spectrogram, SpectrogramOptions};
use crate::error::CoreError;
use crate::files::atomic::testdir::TestDir;
use crate::model::{CandidatesFile, MarkAmount, MarksFile};

#[test]
fn mark_round_trip_keeps_engine_fields() {
    let json = r#"
    {"schema_version":1,"marks":[{"id":"m1","start":1.5,"end":1.5,"kind":"noise","note":"칙","amount":"soft",
    "keep":["melody"],"status":"open","created":"x","updated":"y","harmonics":"gaps",
    "chain":[{"kind":"attenuate","on":true,"amount":0.5,"ref":"repeat","offset":62.29}],
    "anchor":{"line":9,"word":0,"text":"어느새","word_start":1.58,"offset":-0.08,"est":false}}]}
    "#;
    let f: MarksFile = serde_json::from_str(json).unwrap();
    assert!(f.marks[0].is_point());
    assert_eq!(f.marks[0].anchor.as_ref().map(|a| a.offset), Some(-0.08));
    assert_eq!(f.marks[0].harmonics.as_deref(), Some("gaps"));
    assert_eq!(f.marks[0].chain.as_ref().and_then(|c| c.first()).and_then(|c| c.offset), Some(62.29));
    let back: MarksFile = serde_json::from_slice(&serde_json::to_vec(&f).unwrap()).unwrap();
    assert_eq!(back.marks, f.marks);
}

#[test]
fn candidates_decode_with_engine_extras() {
    let json = r#"
    {"schema_version":1,"candidates":[{"id":"a-1","slot":1,"label":"약하게","file":"candidates/a-1.wav",
    "mark_id":null,"note":"","base":null,"region":[1.0,1.5],"changed":[[0.95,1.55]],
    "aligned_by_samples":1200,"duration":6.0,"created":"t"}]}
    "#;
    let f: CandidatesFile = serde_json::from_str(json).unwrap();
    assert_eq!(f.candidates[0].slot.0, Some(1));
    assert_eq!(f.candidates[0].changed.as_ref().and_then(|c| c.first()), Some(&vec![0.95, 1.55]));
}

#[test]
fn candidate_strength_and_melody_check_decode() {
    let json = r#"
    {"candidates":[{"id":"a","slot":1,"label":"칙 줄임","file":"c/a.wav","group":"g","strength":"hard",
    "melody":{"kept":false,"similarity":0.41,"differs":[[33.1,33.5]]}},
    {"id":"b","slot":2,"label":"x","file":"c/b.wav","strength":"loudest","melody":{"kept":null,"similarity":null,"differs":[]}}]}
    "#;
    let f: CandidatesFile = serde_json::from_str(json).unwrap();
    assert_eq!(f.candidates[0].strength_level(), Some(MarkAmount::Hard));
    assert!(f.candidates[0].melody_changed());
    assert_eq!(f.candidates[0].melody.as_ref().and_then(|m| m.differs.as_ref()).and_then(|d| d.first()), Some(&vec![33.1, 33.5]));
    assert_eq!(f.candidates[1].strength_level(), None, "an unknown strength does not drop the whole list");
    assert!(!f.candidates[1].melody_changed());
}

#[test]
fn pcm_cache_and_rms() {
    let dir = TestDir::new("ss-tone");
    let url = dir.path().join("tone.wav");
    let tone: Vec<f32> = (0..48000).flat_map(|i| [0.5 * (i as f32 * 2.0 * std::f32::consts::PI * 440.0 / 48000.0).sin(); 2]).collect();
    wav::write_f32(&url, 2, 48000, &tone).unwrap();
    let cache = dir.path().join(".cache");
    let pcm = Pcm::load(&url, &cache).unwrap();
    assert_eq!(pcm.frames(), 48000);
    assert_eq!(pcm.channels(), 2);
    assert!((pcm.rms(0, 48000) - 0.5 / 2.0f64.sqrt()).abs() < 1e-3);
    let again = Pcm::load(&url, &cache).unwrap(); // from cache
    assert_eq!(again.sample(1000, 1), pcm.sample(1000, 1));
    assert!(Spectrogram::compute(pcm.samples(), pcm.channels(), pcm.sample_rate(), &SpectrogramOptions::default()).is_ok());
}

/// Loads of one file not cached yet, at the same time: each decodes into a temp file of its own, so every
/// load gets the whole audio and one cache file is left. They used to share one temp file and move or delete
/// each other's half-written audio (a load failed, or mapped a cut-short file, and the cache was gone).
#[test]
fn loads_of_one_file_at_once_all_get_the_whole_audio() {
    let dir = TestDir::new("ss-loads");
    let cache = dir.path().join(".cache");
    let flat = vec![0.25f32; 96000 * 2];
    let problems: Mutex<Vec<String>> = Mutex::new(Vec::new());
    for run in 0..12 {
        let url = dir.path().join(format!("fix{run}.wav"));
        wav::write_f32(&url, 2, 48000, &flat).unwrap();
        std::thread::scope(|scope| {
            for _ in 0..3 {
                scope.spawn(|| match Pcm::load(&url, &cache) {
                    Ok(pcm) => {
                        if pcm.frames() != 96000 || pcm.sample(95_999, 1) != 0.25 {
                            problems.lock().unwrap().push(format!("run {run}: {} frames", pcm.frames()));
                        }
                    }
                    Err(e) => problems.lock().unwrap().push(format!("run {run}: {e}")),
                });
            }
        });
    }
    assert_eq!(*problems.lock().unwrap(), Vec::<String>::new());
    let left: Vec<String> = std::fs::read_dir(&cache).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
    assert_eq!(left.iter().filter(|n| n.ends_with(".f32")).count(), 12, "one cache file per audio file: {left:?}");
    assert_eq!(left.iter().filter(|n| n.ends_with(".part")).count(), 0, "no temp file left: {left:?}");
}

#[test]
fn pcm_map_rejects_zero_channels() {
    let dir = TestDir::new("pcm-zero");
    let raw = dir.path().join("test.f32");
    std::fs::write(&raw, [0u8; 128]).unwrap();
    match Pcm::map(&raw, 0, 48000.0) {
        Err(CoreError::InvalidAudio { .. }) => {}
        other => panic!("expected CoreError::InvalidAudio (PCM.LoadError.unreadable), got {:?}", other.map(|p| p.frames())),
    }
    assert!(Pcm::map(&raw, 2, 0.0).is_err());
}

#[test]
fn loudness_reference_range_and_compute_gains_match_mac() {
    use super::transport::{loudness_reference_range, Transport};
    use super::Player;
    use std::sync::Arc;

    // 1. Long loop stays unchanged.
    assert_eq!(loudness_reference_range(Some((5.0, 10.0)), 6.0, 30.0), (5.0, 10.0));
    // 2. Short loop expands centered to 3.0 s.
    let (a, b) = loudness_reference_range(Some((10.0, 10.2)), 10.0, 30.0);
    assert!((a - 8.6).abs() < 1e-9 && (b - 11.6).abs() < 1e-9);
    // 3. Near start clamps to (0.0, 3.0).
    let (a, b) = loudness_reference_range(Some((0.2, 0.4)), 0.2, 30.0);
    assert!((a - 0.0).abs() < 1e-9 && (b - 3.0).abs() < 1e-9);
    // 4. Near end clamps to (27.0, 30.0).
    let (a, b) = loudness_reference_range(Some((29.4, 29.8)), 29.5, 30.0);
    assert!((a - 27.0).abs() < 1e-9 && (b - 30.0).abs() < 1e-9);
    // 5. No loop keeps ±2 s; short song < 3.0 s returns (0.0, duration).
    assert_eq!(loudness_reference_range(None, 5.0, 30.0), (3.0, 7.0));
    assert_eq!(loudness_reference_range(Some((0.5, 0.7)), 0.5, 2.0), (0.0, 2.0));
    // 6. Out-of-range and non-finite cursor clamp safely inside duration.
    assert_eq!(loudness_reference_range(None, 40.0, 30.0), (28.0, 30.0));
    assert_eq!(loudness_reference_range(None, f64::INFINITY, 30.0), (0.0, 2.0));
    assert_eq!(loudness_reference_range(None, f64::NAN, 30.0), (0.0, 2.0));

    // Verify Transport::compute_gains uses the expanded 3.0 s window instead of just a 0.2 s loop.
    let sr = 1000.0;
    let frames = 6000usize;
    let orig_samples = vec![0.1f32; frames * 2];
    let mut fix_samples = vec![0.1f32; frames * 2];
    // Put a loud burst inside the 3.0 s window (around 2.0 s) on fix, outside the 0.2 s loop (3.0..3.2).
    for i in 1800..2200 {
        fix_samples[i * 2] = 0.8;
        fix_samples[i * 2 + 1] = 0.8;
    }
    let dir = TestDir::new("ss-lrm");
    let p0 = dir.path().join("orig.wav");
    let p1 = dir.path().join("fix.wav");
    wav::write_f32(&p0, 2, sr as u32, &orig_samples).unwrap();
    wav::write_f32(&p1, 2, sr as u32, &fix_samples).unwrap();
    let cache = dir.path().join(".cache");
    let player = Arc::new(Player::new(sr, 2));
    player.set_source(0, Some(Pcm::load(&p0, &cache).unwrap()));
    player.set_source(1, Some(Pcm::load(&p1, &cache).unwrap()));
    let mut tr = Transport::new(player, 6.0);
    tr.set_loudness_match(true);
    tr.set_selection(Some((3.0, 3.2)));
    tr.set_looping(true);
    let gains = tr.compute_gains();
    assert!(gains[1] < 0.8, "expected expanded 3.0 s window to attenuate fix gain, got {}", gains[1]);
}
