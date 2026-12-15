//! `ReleaseChecklistTests.swift`, test for test, plus the Windows AAC caution and the sheet's rows.
//!
//! Left out: the reference player of 유사 구간 후보 비교 (`ReferenceAudio`, an AVAudioPlayer of the Mac's sheet)
//! and its job (`ReleaseComparisonJobTests`, which runs the engine); only the state the comparison gives the
//! checklist is ported. The legacy beat hash belongs to the beat screen, not ported yet.

use serde_json::json;

use super::checklist::{codec_encoder_note, CheckState, ReleaseChecklist, WINDOWS_AAC_NOTE};
use super::test_support::*;
use crate::model::{Candidate, CheckupFile, CodecFile, MasterFile};

fn master() -> MasterFile {
    serde_json::from_value(json!({
        "file": "master.wav", "created": "", "duration": 8, "inputs": {"fixes": [], "settings": {}}, "changed": [],
        "loudness": {"on": true, "target": -14, "ceiling": -1, "before": {"i": -14, "tp": -1.2}, "gain_db": 0,
                     "after": {"i": -14, "tp": -1.2}, "stopped_by_peak": false},
        "warnings": []
    }))
    .unwrap()
}

fn codec() -> CodecFile {
    let versions: Vec<_> = [("apple", "AAC", 256), ("youtube", "Opus", 128), ("spotify", "Vorbis", 96)]
        .iter()
        .map(|(id, name, rate)| json!({"preset": id, "service": id, "codec": name, "kbps": rate, "file": format!("{id}.f32"), "tp": -0.4, "overs": {"samples": 0, "count": 0, "places": []}}))
        .collect();
    serde_json::from_value(json!({"recipe": CodecFile::CURRENT_RECIPE, "created": "", "master_file": "master.wav", "sample_rate": 48000, "channels": 2, "versions": versions})).unwrap()
}

fn candidate(v: serde_json::Value) -> Candidate {
    serde_json::from_value(v).unwrap()
}

/// `summary(_:_:fix:stale:comparison:)`: a checkup with nothing found when there is a 완성본.
fn summary(m: Option<&MasterFile>, c: Option<&CodecFile>, fix: Option<&Candidate>, stale: bool, comparison: Option<usize>) -> ReleaseChecklist {
    let checkup: CheckupFile = serde_json::from_value(json!({"checks": [], "findings": []})).unwrap();
    ReleaseChecklist::new(m.map(|_| &checkup), 0, &[fix], false, m, stale, c, comparison)
}

#[test]
fn clean_master_and_fix() {
    let fix = candidate(json!({"id": "a", "label": "", "file": "a.wav", "melody": {"kept": true}, "seams": []}));
    let (m, c) = (master(), codec());
    let s = summary(Some(&m), Some(&c), Some(&fix), false, None);
    assert_eq!(s.checkup, CheckState::Checked);
    assert_eq!(s.quality, CheckState::Checked);
    assert_eq!(s.loudness, CheckState::Checked);
    assert_eq!(s.codec, CheckState::Checked);
    assert_eq!(s.license, CheckState::Checked);
    assert_eq!(s.comparison, CheckState::Pending);
}

#[test]
fn missing_or_outdated_evidence() {
    let s = ReleaseChecklist::new(None, 0, &[], false, None, false, None, None);
    assert_eq!([s.checkup, s.quality, s.loudness, s.codec, s.license, s.comparison], [CheckState::Pending; 6]);
    let (m, c) = (master(), codec());
    let fix = candidate(json!({"id": "old", "label": "", "file": "old.wav"}));
    let old = summary(Some(&m), Some(&c), Some(&fix), true, None);
    assert_eq!(old.quality, CheckState::Pending);
    assert_eq!(old.loudness, CheckState::Pending);
    assert_eq!(old.codec, CheckState::Pending);
    assert_eq!(old.license, CheckState::Pending);
    let mut partial = codec();
    partial.versions.pop();
    assert_eq!(summary(Some(&m), Some(&partial), None, false, None).codec, CheckState::Pending);
    let mut partial = codec();
    partial.master_file = "previous.wav".into();
    assert_eq!(summary(Some(&m), Some(&partial), None, false, None).codec, CheckState::Pending);
}

#[test]
fn research_weights_and_fix_warnings() {
    let mut m = master();
    m.stem_provenance = Some(serde_json::from_value(json!({"provider": "mlx", "model": "htdemucs", "weights_license": "research only (#327)", "commercial_safe": false, "used_stems": ["drums"]})).unwrap());
    let loaded: MasterFile = serde_json::from_str(&serde_json::to_string(&m).unwrap()).unwrap();
    let fix = candidate(json!({"id": "a", "label": "fix", "file": "fix.wav", "melody": {"kept": false}, "seams": [{"at": 1, "kind": "drop", "db": 3}]}));
    let c = codec();
    let s = summary(Some(&loaded), Some(&c), Some(&fix), false, None);
    assert_eq!(s.license, CheckState::Review);
    assert_eq!(s.quality, CheckState::Review);
    assert_eq!(s.seam_warnings, 1);
    assert_eq!(s.melody_warnings, 1);
    if let Some(p) = m.stem_provenance.as_mut() {
        p.commercial_safe = None;
    }
    assert_eq!(summary(Some(&m), Some(&c), None, false, None).license, CheckState::Review);
    // Wave B: the hybrid 4-stem split's SCNet-large (MIT weights, trained on MUSDB18-HQ) is named by its licence
    // alone, even when the record says nothing of commercial use
    if let Some(p) = m.stem_provenance.as_mut() {
        p.model = Some("kim-melband-roformer+scnet-large".into());
        p.weights_license = Some("MIT (KimberleyJSN) + MIT/MUSDB18-HQ (SCNet)".into());
    }
    assert_eq!(summary(Some(&m), Some(&c), None, false, None).license, CheckState::Review);
    if let Some(p) = m.stem_provenance.as_mut() {
        p.model = Some("kim-melband-roformer".into());
        p.weights_license = Some("MIT (KimberleyJSN)".into());
        p.commercial_safe = Some(true);
    }
    let kim = summary(Some(&m), Some(&c), None, false, None);
    assert_eq!(kim.license, CheckState::Review);
    assert_eq!(kim.license_tier, Some(crate::model::stems::LicenseTier::DatasetNotice));

    if let Some(p) = m.stem_provenance.as_mut() {
        p.provider = Some("external".into());
        p.model = None;
        p.weights_license = None;
        p.license_tier = Some("cleared".into());
        p.commercial_safe = Some(true);
    }
    assert_eq!(summary(Some(&m), Some(&c), None, false, None).license, CheckState::Checked);
    if let Some(p) = m.stem_provenance.as_mut() {
        p.license_tier = Some("unverified".into());
        p.commercial_safe = Some(false);
    }
    assert_eq!(summary(Some(&m), Some(&c), None, false, None).license, CheckState::Pending);
}

#[test]
fn codec_over_and_missed_ceiling() {
    let (mut c, mut m) = (codec(), master());
    m.loudness.after.tp = Some(-0.1);
    c.versions[0].overs.samples = 1;
    assert_eq!(summary(Some(&m), Some(&c), None, false, None).loudness, CheckState::Review);
    assert_eq!(summary(Some(&m), Some(&c), None, false, None).codec, CheckState::Review);
    c.versions[0].overs.samples = 0;
    c.versions[2].tp = Some(0.3);
    assert_eq!(summary(Some(&master()), Some(&c), None, false, None).codec, CheckState::Review);
}

/// `testDecodeListeningSpansAndRejectReplacedReference`: a comparison that found a passage asks for a listen.
#[test]
fn a_comparison_with_passages_asks_for_a_listen() {
    let (m, c) = (master(), codec());
    assert_eq!(summary(Some(&m), Some(&c), None, false, Some(1)).comparison, CheckState::Review);
    assert_eq!(summary(Some(&m), Some(&c), None, false, Some(0)).comparison, CheckState::Pending);
}

/// Windows: the Apple Music preview with no Apple encoder tried (always so on Windows) says it is an
/// approximation; on a Mac's codec.json the Mac's own words stay.
#[test]
fn the_apple_preview_made_by_ffmpeg_says_so() {
    let mut c = codec();
    let apple = &mut c.versions[0];
    apple.encoder = Some("aac".into());
    apple.tried = Some(vec![]);
    assert_eq!(codec_encoder_note(apple).unwrap().korean(), WINDOWS_AAC_NOTE);
    apple.tried = None;
    assert_eq!(codec_encoder_note(apple).unwrap().korean(), WINDOWS_AAC_NOTE);
    apple.tried = Some(vec![serde_json::from_value(json!({"encoder": "afconvert", "why": "failed"})).unwrap()]);
    assert!(codec_encoder_note(apple).unwrap().korean().contains("압축하지 못해"));
    apple.tried = Some(vec![serde_json::from_value(json!({"encoder": "afconvert", "why": "short"})).unwrap()]);
    assert!(codec_encoder_note(apple).unwrap().korean().contains("쓸 수 없어"));
    apple.encoder = Some("aac_at".into());
    assert_eq!(codec_encoder_note(apple).unwrap().korean(), "Apple Music처럼 Apple의 AAC 인코더로 256kbps 압축했어요");
    assert!(codec_encoder_note(&c.versions[1]).is_none());
}

/// The sheet on an open song: six rows, the codec row's caution with FFmpeg's AAC.
#[test]
fn the_sheet_has_six_rows_and_the_codec_caution() {
    let d = make_project("checklist");
    let mut model = Model::new();
    model.open(&d);
    let rows = model.app.release_checklist_rows(None);
    let ids: Vec<&str> = rows.iter().map(|r| r.id).collect();
    assert_eq!(ids, ["checkup", "quality", "loudness", "codec", "license", "comparison"]);
    assert!(rows.iter().all(|r| r.state == CheckState::Pending));
    assert!(rows.iter().all(|r| r.caution.is_none()));
    // a 완성본 and its previews, made on Windows
    d.write("master.wav", "");
    for preset in ["apple", "youtube", "spotify"] {
        d.write(&format!("{preset}.f32"), "");
    }
    d.write("master.json", &serde_json::to_string(&master()).unwrap());
    let mut c = codec();
    c.versions[0].encoder = Some("aac".into());
    d.write("codec.json", &serde_json::to_string(&c).unwrap());
    model.poll();
    let rows = model.app.release_checklist_rows(None);
    let codec_row = rows.iter().find(|r| r.id == "codec").unwrap();
    assert_eq!(codec_row.caution.as_ref().map(|t| t.korean()).as_deref(), Some(WINDOWS_AAC_NOTE));
}
