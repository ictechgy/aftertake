//! Unit tests for Vocal Retake split eligibility, splice DSP, and take session handling.

use super::retake::{render_splice, RetakeSession, RetakeSplice, RetakeSplit, RetakeWindow, RETAKE_SAMPLE_RATE};
use super::test_support::*;
use crate::audio::pcm::wav;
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

#[test]
fn retake_session_import_render_and_commit_export() {
    let d = make_project("retake-sess");
    d.write(
        "project.json",
        r#"{"schema_version":1,"title":"retake-sess","slug":"retake-sess","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":3.0}"#,
    );
    let silence = vec![0.0f32; 3 * 48_000 * 2];
    let drums = vec![0.1f32; 3 * 48_000 * 2];
    let vox = vec![0.2f32; 3 * 48_000 * 2];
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

    let mut session = RetakeSession::open(d.path(), &meta, &mark, split).unwrap();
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
