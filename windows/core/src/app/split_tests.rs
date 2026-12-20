//! 로컬 스템 분리 and 이전 스템 되돌리기 on the song screen (`AppModel.separateLocalStems` /
//! `restorePreviousStems` on the Mac): the engine request each makes, the research-weights consent, one stem
//! job at a time, the stems and notes read again when it ends, and the state's "stems".

use super::split::{StemJob, StemRefusal};
use super::test_support::*;
use super::EngineRequest;
use crate::app::SongApp;
use crate::model::text::Text;

const HYBRID: &str = r#"{"schema_version":1,"generation":"hybrid1","at":"2026-12-14T10:00:00Z","parts":[{"part":"drums","name":"드럼","file":"stems/drums.wav","fix":true,"pitch_ok":true}],
"source":{"provider":"local-onnx","mode":"4stems","model":"kim-melband-roformer+scnet-large","weights_license":"MIT (KimberleyJSN #18) / MUSDB18+MoisesDB (#3) + MIT/MUSDB18-HQ (SCNet#35)","license_tier":"dataset_notice","commercial_safe":false,"sample_locked":true,"quality":"precise"},
"backup":{"provider":"suno","mode":"two","part_count":2,"at":"2026-12-01T00:00:00Z"}}"#;

fn requests(m: &mut Model) -> Vec<EngineRequest> {
    m.app.take_engine_requests()
}

#[test]
fn a_split_asks_the_engine_once_with_its_mode_quality_and_consent() {
    let p = make_project("stems-ask");
    let mut m = Model::new();
    m.open(&p);
    assert_eq!(m.app.separate_local_stems("vocals", "fast", true), Ok(()));
    assert_eq!(m.app.stem_job(), Some(StemJob::Split));
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("로컬에서 스템 나누는 중… (처음엔 모델을 내려받아요)"));
    let root = p.path().to_string_lossy().into_owned();
    assert_eq!(requests(&mut m), [EngineRequest::Stems { args: vec!["stems-local".into(), root.clone(), "--mode".into(), "vocals".into(), "--quality".into(), "fast".into(), "--accept-research-weights".into()] }]);
    // one stem job at a time
    assert_eq!(m.app.separate_local_stems("4stems", "precise", true), Err(StemRefusal::Busy));
    assert_eq!(m.app.restore_stems_backup(), Err(StemRefusal::Busy));
    assert!(requests(&mut m).is_empty());
    m.app.stems_finished(true, false, "", &mut m.deck);
    assert_eq!(m.app.stem_job(), None);
    assert_eq!(m.app.separate_local_stems("4stems", "precise", true), Ok(()));
    assert_eq!(
        requests(&mut m),
        [EngineRequest::Stems { args: vec!["stems-local".into(), root, "--mode".into(), "4stems".into(), "--quality".into(), "precise".into(), "--accept-research-weights".into()] }]
    );
}

#[test]
fn four_and_six_stems_wait_for_the_research_notice_and_bad_arguments_start_nothing() {
    let p = make_project("stems-consent");
    let mut m = Model::new();
    m.open(&p);
    for mode in ["vocals", "4stems", "6stems"] {
        assert_eq!(m.app.separate_local_stems(mode, "fast", false), Err(StemRefusal::Consent));
        assert_eq!(m.app.status.as_ref().map(Text::keys), Some(vec!["로컬 스템 분리 안내에 동의해야 분리할 수 있어요"]));
    }
    assert_eq!(m.app.separate_local_stems("2stems", "fast", true), Err(StemRefusal::Mode));
    assert_eq!(m.app.separate_local_stems("vocals", "best", false), Err(StemRefusal::Quality));
    assert_eq!(m.app.separate_local_stems_with_model("vocals", "fast", Some("subroformer"), true), Err(StemRefusal::Model));
    assert_eq!(m.app.separate_local_stems_with_model("4stems", "fast", Some("unknown"), true), Err(StemRefusal::Model));
    assert_eq!(m.app.restore_stems_backup(), Err(StemRefusal::NoBackup));
    assert_eq!(m.app.stem_job(), None);
    assert!(requests(&mut m).is_empty());
    assert_eq!(m.app.separate_local_stems_with_model("4stems", "precise", Some("subroformer"), true), Ok(()));
    assert_eq!(
        requests(&mut m),
        [EngineRequest::Stems { args: vec!["stems-local".into(), p.path().to_string_lossy().into_owned(), "--mode".into(), "4stems".into(), "--quality".into(), "precise".into(), "--model".into(), "subroformer".into(), "--accept-research-weights".into()] }]
    );
    m.app.stems_finished(true, false, "", &mut m.deck);
    assert_eq!(m.app.separate_local_stems_with_model("4stems", "fast", Some("scnet"), true), Ok(()));
    assert_eq!(
        requests(&mut m),
        [EngineRequest::Stems { args: vec!["stems-local".into(), p.path().to_string_lossy().into_owned(), "--mode".into(), "4stems".into(), "--quality".into(), "fast".into(), "--model".into(), "scnet".into(), "--accept-research-weights".into()] }]
    );
}

#[test]
fn its_end_reads_the_stems_and_notes_again_and_says_how_it_went() {
    let p = make_project("stems-end");
    let mut m = Model::new();
    m.open(&p);
    m.app.separate_local_stems("4stems", "precise", true).unwrap();
    p.write("stems.json", HYBRID);
    p.write("melody.json", r#"{"hop":0.01,"tracks":[{"part":"vocals","name":"보컬","source":"pitch","notes":[{"s":0.1,"e":0.4,"pitch":69}]}]}"#);
    m.app.stems_finished(true, false, "로컬 스템 4개", &mut m.deck);
    assert!(m.app.has_notes() && m.app.stems.is_some());
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("스템 1개가 왼쪽 줄에 생겼어요"));
    let s = m.app.stems_state();
    assert_eq!((s["is_local_split"].as_bool(), s["is_research_weights"].as_bool()), (Some(true), Some(true)), "MUSDB18-HQ: research weights");
    assert_eq!((s["license_tier"].as_str(), s["generation"].as_str()), (Some("dataset_notice"), Some("hybrid1")));
    assert_eq!((s["quality"].as_str(), s["model"].as_str(), s["running"].as_str()), (Some("precise"), Some("kim-melband-roformer+scnet-large"), None));
    assert_eq!((s["can_restore_backup"].as_bool(), s["backup"]["provider"].as_str(), s["backup"]["part_count"].as_i64()), (Some(true), Some("suno"), Some(2)));
    assert_eq!(s["backup"]["is_research_weights"], false);

    // cancelled, failed: said so
    m.app.separate_local_stems("vocals", "fast", true).unwrap();
    m.app.stems_finished(false, true, "", &mut m.deck);
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("스템 분리를 취소했어요"));
    m.app.separate_local_stems("vocals", "fast", true).unwrap();
    m.app.stems_finished(false, false, "로그\n✗ 로컬 스템 분리에 실패했어요: 메모리 부족\n", &mut m.deck);
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("스템을 나누지 못했어요: ✗ 로컬 스템 분리에 실패했어요: 메모리 부족"));
    m.app.separate_local_stems("vocals", "fast", true).unwrap();
    m.app.stems_finished(false, false, "", &mut m.deck);
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("로컬 스템을 나누지 못했어요"));
    assert_eq!(m.app.stem_job(), None);
}

#[test]
fn the_kept_set_comes_back_through_the_engine() {
    let p = make_project("stems-restore");
    p.write("stems.json", HYBRID);
    let mut m = Model::new();
    m.open(&p);
    assert!(m.app.has_stems_backup());
    assert_eq!(m.app.restore_stems_backup(), Ok(()));
    assert_eq!(m.app.stems_state()["running"], "restore");
    assert_eq!(m.app.stems_state()["can_restore_backup"], false);
    let root = p.path().to_string_lossy().into_owned();
    assert_eq!(requests(&mut m), [EngineRequest::StemsRestore { args: vec!["stems-restore".into(), root, "--json".into()] }]);
    assert_eq!(m.app.separate_local_stems("vocals", "fast", true), Err(StemRefusal::Busy));
    p.write("stems.json", r#"{"schema_version":1,"parts":[],"source":{"provider":"suno","mode":"two"}}"#);
    m.app.stems_restore_finished(true, "{}", &mut m.deck);
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("이전 스템을 되돌렸어요"));
    let s = m.app.stems_state();
    assert_eq!((s["provider"].as_str(), s["is_local_split"].as_bool(), s["can_restore_backup"].as_bool()), (Some("suno"), Some(false), Some(false)));
    m.app.stems_restore_finished(false, "✗ 되돌릴 이전 스템이 없어요.", &mut m.deck);
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("이전 스템을 되돌리지 못했어요: ✗ 되돌릴 이전 스템이 없어요."));
}

#[test]
fn closing_the_song_forgets_the_running_job() {
    let p = make_project("stems-close");
    let mut m = Model::new();
    m.open(&p);
    m.app.separate_local_stems("vocals", "fast", true).unwrap();
    m.app.close_project(&mut m.deck, false).unwrap();
    assert_eq!(m.app.stem_job(), None);
}

#[test]
fn external_stems_import_builds_flags_guards_busy_and_reads_provenance() {
    let p = make_project("stems-import");
    let mut m = Model::new();
    m.open(&p);

    // Empty or blank paths are refused before setting stem_job or queuing engine work
    assert_eq!(m.app.import_external_stems(&[], None, None, None, false, false), Err(StemRefusal::EmptyPaths));
    assert_eq!(m.app.import_external_stems(&["   ".into()], None, None, None, false, false), Err(StemRefusal::EmptyPaths));
    assert_eq!(m.app.stem_job(), None);
    assert!(requests(&mut m).is_empty());

    // Sample-locked without explicit provider defaults --provider external, trims inputs, and puts `--` before paths
    let paths = vec!["C:\\stems\\-vocals.wav".into(), "C:\\stems\\instrumental.wav".into()];
    assert_eq!(
        m.app.import_external_stems(
            &paths,
            Some("  "),
            Some(" Logic Pro "),
            Some(" https://example.com/terms "),
            true,
            true,
        ),
        Ok(())
    );
    assert_eq!(m.app.stem_job(), Some(StemJob::Import));
    assert_eq!(m.app.stems_state()["running"], "import");
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("외부 스템 가져오는 중…"));
    let root = p.path().to_string_lossy().into_owned();
    assert_eq!(
        requests(&mut m),
        [EngineRequest::StemsImport {
            args: vec![
                "import".into(),
                "--json".into(),
                "--attach-to".into(),
                root.clone(),
                "--stems-only".into(),
                "--provider".into(),
                "external".into(),
                "--tool".into(),
                "Logic Pro".into(),
                "--terms-url".into(),
                "https://example.com/terms".into(),
                "--commercial-cleared".into(),
                "--sample-locked".into(),
                "--".into(),
                "C:\\stems\\-vocals.wav".into(),
                "C:\\stems\\instrumental.wav".into(),
            ]
        }]
    );

    // Busy lock blocks concurrent split / restore / import
    assert_eq!(m.app.separate_local_stems("vocals", "fast", true), Err(StemRefusal::Busy));
    assert_eq!(m.app.import_external_stems(&paths, None, None, None, false, false), Err(StemRefusal::Busy));

    // Completion reloads stems.json + melody.json and exposes external provenance in stems_state()
    p.write(
        "stems.json",
        r#"{"schema_version":1,"generation":"ext01","at":"2026-12-16T05:00:00Z","parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"pitch_ok":true}],"source":{"provider":"external","tool":"Logic Pro","terms_url":"https://example.com/terms","license_tier":"cleared","commercial_safe":true,"sample_locked":true}}"#,
    );
    p.write(
        "melody.json",
        r#"{"hop":0.01,"tracks":[{"part":"vocals","name":"보컬","source":"pitch","notes":[{"s":0.1,"e":0.4,"pitch":69}]}]}"#,
    );
    m.app.stems_import_finished(true, false, "", &mut m.deck);
    assert_eq!(m.app.stem_job(), None);
    assert!(m.app.has_notes() && m.app.stems.is_some());
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("외부 스템을 가져왔어요"));
    let s = m.app.stems_state();
    assert_eq!(
        (
            s["provider"].as_str(),
            s["tool"].as_str(),
            s["terms_url"].as_str(),
            s["license_tier"].as_str(),
            s["is_external_split"].as_bool(),
            s["is_local_split"].as_bool(),
            s["sample_locked"].as_bool(),
            s["generation"].as_str(),
        ),
        (
            Some("external"),
            Some("Logic Pro"),
            Some("https://example.com/terms"),
            Some("cleared"),
            Some(true),
            Some(false),
            Some(true),
            Some("ext01"),
        )
    );

    // Cancel and error paths report status cleanly
    m.app.import_external_stems(&["vocals.wav".into()], Some("suno"), None, None, false, false).unwrap();
    m.app.stems_import_finished(false, true, "", &mut m.deck);
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("외부 스템 가져오기를 취소했어요"));
    m.app.import_external_stems(&["vocals.wav".into()], None, None, None, false, false).unwrap();
    m.app.stems_import_finished(false, false, "✗ 합산 오차 초과\n", &mut m.deck);
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("외부 스템을 가져오지 못했어요: ✗ 합산 오차 초과"));
    m.app.import_external_stems(&["vocals.wav".into()], None, None, None, false, false).unwrap();
    m.app.stems_import_finished(false, false, "", &mut m.deck);
    assert_eq!(m.app.status.as_ref().map(Text::korean).as_deref(), Some("외부 스템을 가져오지 못했어요"));
    let _ = requests(&mut m);

    // Custom runner invocation validation + completion reload
    assert_eq!(m.app.run_custom_stem_runner("../bad", None), Err(StemRefusal::Runner));
    assert_eq!(m.app.run_custom_stem_runner("my-sep", Some("bogus")), Err(StemRefusal::SampleLock));
    assert_eq!(m.app.run_custom_stem_runner("My-Sep", Some("require")), Ok(()));
    assert_eq!(m.app.stem_job(), Some(StemJob::Import));
    assert_eq!(
        requests(&mut m),
        [EngineRequest::StemsImport {
            args: vec![
                "stems-custom".into(),
                root,
                "--runner".into(),
                "my-sep".into(),
                "--sample-locked".into(),
                "require".into(),
            ]
        }]
    );
    p.write(
        "stems.json",
        r#"{"schema_version":1,"generation":"cust01","at":"2026-12-17T01:00:00Z","parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"pitch_ok":true}],"source":{"provider":"external","tool":"Custom CLI","runner_id":"my-sep","license_tier":"unverified","commercial_safe":false,"sample_locked":true}}"#,
    );
    m.app.stems_import_finished(true, false, "", &mut m.deck);
    assert_eq!(m.app.stems_state()["runner_id"].as_str(), Some("my-sep"));

    // Closed project reports NoProject rather than Busy
    let mut closed = SongApp::default();
    assert_eq!(closed.separate_local_stems("vocals", "fast", true), Err(StemRefusal::NoProject));
    assert_eq!(closed.restore_stems_backup(), Err(StemRefusal::NoProject));
    assert_eq!(closed.import_external_stems(&["vocals.wav".into()], None, None, None, false, false), Err(StemRefusal::NoProject));
    assert_eq!(closed.run_custom_stem_runner("my-sep", None), Err(StemRefusal::NoProject));
}
