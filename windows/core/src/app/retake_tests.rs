//! Unit tests for Vocal Retake split eligibility, splice DSP, and take session handling.

use std::sync::mpsc;
use std::time::{Duration, Instant};

use super::retake::{render_splice, RetakeSession, RetakeSplice, RetakeSplit, RetakeWindow, RETAKE_SAMPLE_RATE};
use super::test_support::*;
use crate::audio::input::scripted::{jitter, lose, packets, Packet};
use crate::audio::input::AudioInput;
use crate::audio::pcm::wav;
use crate::audio::{OutputFormat, OutputKind};
use crate::error::{CoreError, Result};
use crate::model::stems::LicenseTier;
use crate::model::{ProjectMeta, StemsFile};

#[test]
fn split_eligibility_matches_mac_rules() {
    let local_ok: StemsFile = serde_json::from_str(
        r#"{"schema_version":1,"generation":"abc123","audio_sha256":"deadbeef","parts":[
            {"part":"vocals","name":"보컬","file":"stems/vocals-abc123.wav","fix":true,"pitch_ok":true},
            {"part":"instrumental","name":"반주","file":"stems/instrumental-abc123.wav","fix":true,"pitch_ok":true}
        ],"source":{"provider":"local-onnx","model":"kim-melband-roformer","license_tier":"dataset_notice","sample_locked":true,"residual_rms_db":-140.0}}"#,
    )
    .unwrap();
    let split = RetakeSplit::from_stems(Some(&local_ok), Some("deadbeef")).unwrap();
    assert_eq!(split.vocals, "vocals-abc123.wav");
    assert_eq!(split.backing, ["instrumental-abc123.wav"]);
    assert_eq!(split.generation.as_deref(), Some("abc123"));
    assert_eq!(split.license_tier, LicenseTier::DatasetNotice);

    let ext_ok: StemsFile = serde_json::from_str(
        r#"{"schema_version":1,"audio_sha256":"bead","parts":[
            {"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"pitch_ok":true},
            {"part":"drums","name":"드럼","file":"stems/drums.wav","fix":true,"pitch_ok":true},
            {"part":"other","name":"기타","file":"stems/other.wav","silent":true}
        ],"source":{"provider":"external","tool":"Logic Pro","license_tier":"cleared","sample_locked":true,"residual_rms_db":-135.0}}"#,
    )
    .unwrap();
    assert!(RetakeSplit::from_stems(Some(&ext_ok), Some("bead")).is_some());
    assert!(RetakeSplit::from_stems(Some(&ext_ok), Some("other")).is_none());

    let restricted: StemsFile = serde_json::from_str(
        r#"{"schema_version":1,"parts":[
            {"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"pitch_ok":true},
            {"part":"instrumental","name":"반주","file":"stems/instrumental.wav","fix":true,"pitch_ok":true}
        ],"source":{"provider":"local-onnx","model":"htdemucs","weights_license":"Research / MUSDB18 (#327)","sample_locked":true,"residual_rms_db":-140.0}}"#,
    )
    .unwrap();
    assert!(RetakeSplit::from_stems(Some(&restricted), None).is_none());

    let unlocked: StemsFile = serde_json::from_str(
        r#"{"schema_version":1,"parts":[
            {"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"pitch_ok":true},
            {"part":"instrumental","name":"반주","file":"stems/instrumental.wav","fix":true,"pitch_ok":true}
        ],"source":{"provider":"local-onnx","model":"kim-melband-roformer","license_tier":"dataset_notice","sample_locked":false,"residual_rms_db":-140.0}}"#,
    )
    .unwrap();
    assert!(RetakeSplit::from_stems(Some(&unlocked), None).is_none());
}

#[test]
fn window_and_splice_preserve_outside_and_blend_smoothly() {
    let mut point: crate::model::Mark = serde_json::from_str(&mark_row("p", 1.0, 1.0)).unwrap();
    assert!(RetakeWindow::new(&point, 5.0).is_err());
    point.start = 1.0;
    point.end = 2.0;
    let w = RetakeWindow::new(&point, 5.0).unwrap();
    assert_eq!(w.first_frame, 0);
    assert_eq!(w.frame_count, 3 * 48_000);
    assert_eq!((w.target_start, w.target_end), (48_000, 2 * 48_000));

    let frames = 4800;
    let ch = 2;
    let backing = vec![0.25f32; frames * ch];
    let old_vocal = vec![0.5f32; frames * ch];
    let voice = vec![-0.4f32; frames];
    let dry_mix = render_splice(&backing, &old_vocal, ch, &voice, 1000, 3000, 0.0, 0.0, &RetakeSplice { tail_fade_ms: 10.0, room_blend: 0.0 });
    assert_eq!(dry_mix.len(), frames * ch);
    assert!((dry_mix[0] - 0.75).abs() < 1e-6);
    assert!((dry_mix[999 * ch] - 0.75).abs() < 1e-6);
    assert!((dry_mix[3000 * ch] - 0.75).abs() < 1e-6);
    // inside center of replaced region: backing (0.25) + voice (-0.4) = -0.15
    assert!((dry_mix[2000 * ch] - (-0.15)).abs() < 1e-4, "{}", dry_mix[2000 * ch]);

    let wet_mix = render_splice(&backing, &old_vocal, ch, &voice, 1000, 3000, 0.0, 0.0, &RetakeSplice { tail_fade_ms: 80.0, room_blend: 0.3 });
    assert_ne!(wet_mix[2000 * ch], dry_mix[2000 * ch]);
}

/// A song of 3 s with a marker over 1-2 s, its stems at these levels.
fn open_session(name: &str, backing: f32, vocal: f32) -> (Project, RetakeSession) {
    let d = make_project(name);
    d.write(
        "project.json",
        &format!(r#"{{"schema_version":1,"title":"{name}","slug":"{name}","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":3.0}}"#),
    );
    let silence = vec![0.0f32; 3 * 48_000 * 2];
    let drums = vec![backing; 3 * 48_000 * 2];
    let vox = vec![vocal; 3 * 48_000 * 2];
    wav::write_f32(&d.join("audio.wav"), 2, 48_000, &silence).unwrap();
    std::fs::create_dir_all(d.join("stems")).unwrap();
    wav::write_f32(&d.join("stems/vocals-aa11bb.wav"), 2, 48_000, &vox).unwrap();
    wav::write_f32(&d.join("stems/instrumental-aa11bb.wav"), 2, 48_000, &drums).unwrap();
    let stems: StemsFile = serde_json::from_str(
        r#"{"schema_version":1,"generation":"aa11bb","parts":[
            {"part":"vocals","name":"보컬","file":"stems/vocals-aa11bb.wav","fix":true,"pitch_ok":true},
            {"part":"instrumental","name":"반주","file":"stems/instrumental-aa11bb.wav","fix":true,"pitch_ok":true}
        ],"source":{"provider":"local-onnx","model":"kim-melband-roformer","license_tier":"dataset_notice","sample_locked":true,"residual_rms_db":-140.0}}"#,
    )
    .unwrap();
    let split = RetakeSplit::from_stems(Some(&stems), None).unwrap();
    let meta: ProjectMeta = serde_json::from_str(&d.read("project.json")).unwrap();
    let mark: crate::model::Mark = serde_json::from_str(&mark_row("m1", 1.0, 2.0)).unwrap();
    let session = RetakeSession::open(d.path(), &meta, &mark, split).unwrap();
    (d, session)
}

#[test]
fn retake_session_import_render_and_commit_export() {
    let (d, mut session) = open_session("retake-sess", 0.1, 0.2);
    let take_wav = d.join("my-take.wav");
    wav::write_f32(&take_wav, 1, 48_000, &[0.1; 480]).unwrap();
    assert!(session.import_take_wav(&take_wav).is_err());
    assert!(session.record_stop_samples(&[0.1; 480], RETAKE_SAMPLE_RATE, 0.0).is_err());
    assert!(session.takes.is_empty());
    let mono_take = vec![0.3f32; (3.0 * RETAKE_SAMPLE_RATE) as usize];
    wav::write_f32(&take_wav, 1, 48_000, &mono_take).unwrap();
    let take_id = session.import_take_wav(&take_wav).unwrap().id.clone();
    session.update(Some(&take_id), Some(0.0), Some(0.0), Some(80.0), Some(0.15));
    let commit = session.export_commit_wav().unwrap();
    assert!(commit.is_file());
    let args = session.commit_args(&commit);
    assert_eq!(args[0], "add-candidate");
    assert!(args.contains(&"--stem-generation".into()));
    assert!(args.contains(&"aa11bb".into()));
    wav::write_f32(&session.takes[0].file, 1, 48000, &[0.1; 480]).unwrap();
    assert!(session.render_active(false).is_err());
    assert!(session.render_active(true).is_err());
    assert!(session.export_commit_wav().is_err());
    let temp_dir = session.temp_dir.clone();
    drop(session);
    assert!(!temp_dir.exists());
    assert!(commit.is_file());
    std::fs::remove_file(commit).unwrap();
}

const HEADLESS: OutputKind = OutputKind::Headless(OutputFormat { sample_rate: RETAKE_SAMPLE_RATE, channels: 2 });

/// Three seconds sung over silence: one click, at 1.8 s.
fn click_at_1_8_s() -> Vec<Packet> {
    let mut sung = vec![0.0f32; 3 * 48_000];
    sung[86_400] = 0.9;
    packets(&sung)
}

type Change = fn(usize, &mut Packet);

/// Records what this microphone delivers once the recording is under way. How long the take is, in seconds.
fn record(session: &mut RetakeSession, device: Vec<Packet>) -> Result<f64> {
    let (microphone, delivered) = mpsc::channel();
    session.record_from(AudioInput::scripted(delivered), HEADLESS, 0.0).unwrap();
    for packet in device { microphone.send(packet).unwrap(); }
    drop(microphone);
    session.record_stop().map(|take| take.duration_s)
}

fn assert_lost<T: std::fmt::Debug>(result: Result<T>, what: &str) {
    match result {
        Err(CoreError::InvalidAudio { message }) => assert_eq!(message, "input samples were lost", "{what}"),
        other => panic!("{what}: {other:?}"),
    }
}

fn soon(what: &str, is: impl Fn() -> bool) {
    let late = Instant::now() + Duration::from_secs(20);
    while !is() {
        assert!(Instant::now() < late, "{what}");
        std::thread::sleep(Duration::from_millis(1));
    }
}

#[test]
fn a_take_that_lost_nothing_keeps_its_place_in_the_song() {
    const OFF: u64 = 100_000_000;
    let cases: [(&str, Change); 6] = [
        ("200 xruns, 0.01 % slow, and up to 5 ms late", |i, p| {
            p.xrun = i < 200;
            p.at += i as u64 * 1_000 + jitter(i, 5_000_000);
            p.called += i as u64 * 1_000;
        }),
        ("the first capture time 100 ms early", |i, p| if i == 0 { p.at -= OFF }),
        ("the last capture time 100 ms late", |i, p| if i == 299 { p.at += OFF }),
        ("the capture time of packet 17 80 ms early", |i, p| if i == 17 { p.at -= 80_000_000 }),
        ("four callbacks 100 ms late", |i, p| if (1..5).contains(&i) { p.called += OFF }),
        ("four callbacks 100 ms late, and the first capture time as early", |i, p| {
            if i == 0 { p.at -= OFF }
            if (1..5).contains(&i) { p.called += OFF }
        }),
    ];
    for (what, change) in cases {
        let (_d, mut session) = open_session("retake-whole", 0.0, 0.0);
        let mut device = click_at_1_8_s();
        for (i, packet) in device.iter_mut().enumerate() { change(i, packet); }
        assert_eq!(record(&mut session, device).unwrap(), 3.0, "{what}");
        assert!(session.state_json()["capture_error"].is_null(), "{what}");
        let out = session.render_active(false).unwrap();
        let heard: Vec<usize> = out.chunks(2).enumerate().filter(|(_, frame)| frame[0] != 0.0).map(|(i, _)| i).collect();
        assert_eq!((out.len(), heard), (3 * 48_000 * 2, vec![86_400]), "{what}: the click is at 1.8 s, and only there");
    }
}

#[test]
fn a_take_that_lost_samples_is_refused_and_not_saved_early() {
    // Saved, all that was sung behind the loss would be heard that much early.
    type Lost = fn(usize) -> bool;
    let first_100_ms: Lost = |i| (1..11).contains(&i);
    // which packets are lost, what else is odd (by their number before that), and how many are left
    let cases: [(&str, Lost, Change, usize); 13] = [
        ("100 ms right behind the first packet", first_100_ms, |_, _| (), 290),
        ("the same, the capture time of packet 17 80 ms early", first_100_ms, |i, p| if i == 17 { p.at -= 80_000_000 }, 290),
        ("the same, the capture time of packet 30 80 ms early", first_100_ms, |i, p| if i == 30 { p.at -= 80_000_000 }, 290),
        ("the same, the callback of packet 17 80 ms early", first_100_ms, |i, p| if i == 17 { p.called -= 80_000_000 }, 290),
        ("60 ms right behind the first packet, the next capture time 26 ms early", |i| (1..7).contains(&i), |i, p| if i == 7 { p.at -= 26_000_000 }, 294),
        ("700 ms right behind the first packet", |i| (1..71).contains(&i), |_, _| (), 230),
        ("the same, the capture time of packet 77 from before the start", |i| (1..71).contains(&i), |i, p| if i == 77 { p.at = 1 }, 230),
        ("100 ms right behind the second", |i| (2..12).contains(&i), |_, _| (), 290),
        ("100 ms at 0.5 s", |i| (50..60).contains(&i), |_, _| (), 290),
        ("100 ms at 0.5 s, in the midst of packets without a time", |i| (50..60).contains(&i), |i, p| if (40..80).contains(&i) { p.at = 0 }, 290),
        ("100 ms at 0.5 s, only the first packet before it with a time", |i| (50..60).contains(&i), |i, p| if (1..80).contains(&i) { p.at = 0 }, 290),
        ("100 ms near the end", |i| (288..298).contains(&i), |_, _| (), 290),
        ("ten times 10 ms", |i| i % 30 == 20, |_, _| (), 290),
    ];
    for (what, lost, change, left) in cases {
        for xrun in [true, false] {
            let what = format!("{what}, xrun {xrun}");
            let (_d, mut session) = open_session("retake-gap", 0.0, 0.0);
            let mut device = click_at_1_8_s();
            for (i, packet) in device.iter_mut().enumerate() {
                packet.xrun = xrun && i > 0 && lost(i - 1);
                change(i, packet);
            }
            let device = lose(device, lost);
            assert_eq!((device.len(), device.iter().any(|p| p.xrun)), (left, xrun), "{what}");
            assert_lost(record(&mut session, device), &what);
            let state = session.state_json();
            assert_eq!(state["capture_error"], "input samples were lost", "{what}");
            assert_eq!(state["recording"], false, "{what}");
            assert!(session.takes.is_empty() && session.render_active(false).is_err(), "{what}");

            // the next take is not held against the last
            assert_eq!(record(&mut session, click_at_1_8_s()).unwrap(), 3.0, "{what}");
        }
    }
}

#[test]
fn a_recording_that_is_over_as_it_starts_leaves_the_next_one_free() {
    let (_d, mut session) = open_session("retake-over", 0.0, 0.0);
    record(&mut session, click_at_1_8_s()).unwrap();
    let kept = |session: &RetakeSession, takes: usize| {
        assert_eq!((session.takes.len(), session.active_take_id.as_deref()), (takes, Some(format!("t{takes}").as_str())));
        assert!(session.takes.iter().all(|t| t.file.is_file()) && session.render_active(false).is_ok());
    };
    let lossy = || lose(click_at_1_8_s(), |i| (2..12).contains(&i));

    // The microphone is over before the output is open: the start itself fails, and nothing is left running.
    let input = AudioInput::scripted(lossy());
    soon("the gap is found", || input.status().error().is_some());
    assert_lost(session.record_from(input, HEADLESS, 0.0), "over before the start");
    let state = session.state_json();
    assert!(!session.is_recording());
    assert_eq!((&state["recording"], &state["playing"]), (&false.into(), &false.into()));
    assert_eq!(state["capture_error"], "input samples were lost");
    kept(&session, 1);
    assert_eq!(record(&mut session, click_at_1_8_s()).unwrap(), 3.0);
    assert!(session.state_json()["capture_error"].is_null());
    kept(&session, 2);

    // It is over between the start and the state that answers it: that one stop lets go of it.
    let (microphone, delivered) = mpsc::channel();
    session.record_from(AudioInput::scripted(delivered), HEADLESS, 0.0).unwrap();
    assert_eq!(session.state_json()["recording"], true);
    for packet in lossy() { microphone.send(packet).unwrap(); }
    soon("the gap is found", || !session.state_json()["capture_error"].is_null());
    assert_eq!(session.state_json()["recording"], false);
    assert!(session.is_recording(), "the device is still held");
    drop(microphone);
    assert_lost(session.record_stop(), "over after the start");
    assert!(!session.is_recording());
    kept(&session, 2);
    assert_eq!(record(&mut session, click_at_1_8_s()).unwrap(), 3.0);
    kept(&session, 3);
}

#[test]
fn retake_selects_the_committed_candidate_even_when_another_arrived_later() {
    let project = make_project("retake-result");
    write_marks(&project, &[mark_row("m1", 0.2, 0.8)]);
    let mut model = Model::new();
    model.open(&project);
    write_fixes(&project, &[("ours", None, Some("m1")), ("other", None, Some("m1"))]);
    model.app.retake_finished("m1", true, "progress\n{\"id\":\"ours\"}\n", &mut model.deck);
    model.pump();
    assert_eq!(model.app.last_candidate_id(), Some("ours"));
    model.app.retake_finished("m1", true, r#"{"id":"unknown"}"#, &mut model.deck);
    model.pump();
    assert_ne!(model.app.last_candidate_id(), Some("other"));
}

#[test]
fn record_stop_trims_preroll_samples_captured_before_playback_starts() {
    for (rate, packet_len, preroll_packets) in [(48_000u32, 480usize, 10usize), (44_100, 441, 10), (96_000, 960, 10)] {
        let (_d, mut session) = open_session("retake-preroll", 0.0, 0.0);
        let preroll_frames = packet_len * preroll_packets; // 100 ms already buffered before player.play()
        let click_at = (rate as usize * 18) / 10; // exactly 1.8 s after playback frame 0
        let mut signal = vec![0.25f32; preroll_frames];
        let mut body = vec![0.0f32; 3 * rate as usize];
        body[click_at] = 0.9;
        signal.extend_from_slice(&body);
        // Split ONE continuous packet stream so capture timestamps stay monotonic across pre-roll and body.
        let stream: Vec<Packet> = signal.chunks(packet_len).enumerate().map(|(i, data)| {
            let at = 3_600_000_000_000 + i as u64 * 10_000_000;
            Packet { xrun: false, at, called: at + 10_000_000, data: data.to_vec() }
        }).collect();
        let (preroll_slice, body_slice) = stream.split_at(preroll_packets);
        let (microphone, delivered) = mpsc::channel();
        let input = AudioInput::scripted_at(rate, delivered);
        for packet in preroll_slice.iter().cloned() {
            microphone.send(packet).unwrap();
        }
        soon("preroll buffered", || input.recorded_samples() >= preroll_frames);
        session.record_from(input, HEADLESS, 0.0).unwrap();
        for packet in body_slice.iter().cloned() {
            microphone.send(packet).unwrap();
        }
        drop(microphone);
        assert_eq!(session.record_stop().unwrap().duration_s, 3.0, "{rate} Hz");
        let out = session.render_active(false).unwrap();
        let (peak_idx, peak_val) = out.chunks(2).enumerate()
            .map(|(i, frame)| (i, frame[0].abs()))
            .max_by(|a, b| a.1.total_cmp(&b.1)).unwrap();
        // Downsampling a 1-sample impulse from 96 kHz -> 48 kHz spreads energy across the sinc kernel (~0.42 peak).
        assert!(peak_val > 0.3 && peak_idx.abs_diff(86_400) <= 2, "{rate} Hz: peak {peak_val} at {peak_idx}");
    }
}
