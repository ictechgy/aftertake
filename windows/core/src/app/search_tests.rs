//! Ports `ModelStateTests.swift` search/donor/harmonics tests (`suggestions.json`, `donors.json`,
//! `SetCardReference`, `SetHarmonics`, `ListenAt`, `partialsAvailable`).

use std::collections::BTreeSet;

use super::marks::{cards_for, CardChange};
use super::test_support::*;
use super::EngineRequest;
use crate::model::{AppSettingsFile, CardKind, Donor, MarkAmount, Suggestion};

#[test]
fn visible_suggestions_filter_pad_limit_and_time_order() {
    let list = vec![
        Suggestion { id: "a".into(), start: 2.0, end: 2.0, score: 0.5, extra: Default::default() },
        Suggestion { id: "b".into(), start: 1.0, end: 1.0, score: 0.9, extra: Default::default() },
        Suggestion { id: "c".into(), start: 3.03, end: 3.03, score: 0.8, extra: Default::default() },
        Suggestion { id: "d".into(), start: 4.0, end: 4.0, score: 0.6, extra: Default::default() },
    ];
    let mut m: crate::model::Mark = serde_json::from_str(&mark_row("m", 3.0, 3.0)).unwrap();
    let dismissed: BTreeSet<String> = ["d".into()].into_iter().collect();
    let shown = super::search::visible_suggestions(&list, &[m.clone()], &dismissed, 0.05);
    let ids: Vec<&str> = shown.iter().map(|s| s.id.as_str()).collect();
    assert_eq!(ids, ["b", "a"]);

    m.start = 9.0;
    m.end = 9.0;
    let shown = super::search::visible_suggestions(&list, &[m], &BTreeSet::new(), 0.05);
    let ids: Vec<&str> = shown.iter().map(|s| s.id.as_str()).collect();
    assert_eq!(ids, ["b", "a", "c", "d"]);

    let many: Vec<Suggestion> = (0..16)
        .map(|i| Suggestion {
            id: format!("s{i}"),
            start: (16 - i) as f64,
            end: (16 - i) as f64,
            score: i as f64,
            extra: Default::default(),
        })
        .collect();
    let top = super::search::visible_suggestions(&many, &[], &BTreeSet::new(), 0.05);
    assert_eq!(top.len(), 12);
    assert_eq!(top.first().unwrap().id, "s15");
    assert_eq!(top.last().unwrap().id, "s4");
}

#[test]
fn find_accept_dismiss_and_undo_all() {
    let d = make_project("sim");
    let mut m = Model::new();
    m.open(&d);
    m.app.seek(0.2, &mut m.deck);
    m.app.add_mark(&mut m.deck);
    let src_id = m.app.marks()[0].id.clone();

    let search = format!(
        r#"{{"schema_version":1,"searches":[{{"mark_id":"{src_id}","template":[0.2,0.21],"suggestions":[{{"id":"{src_id}@500","start":0.5,"end":0.5,"score":0.9}},{{"id":"{src_id}@700","start":0.7,"end":0.7,"score":0.8}},{{"id":"{src_id}@900","start":0.9,"end":0.9,"score":0.7}}]}}]}}"#
    );
    d.write("suggestions.json", &search);
    m.open(&d);
    m.app.set_note(&src_id, "칙");
    m.app.set_amount(&src_id, MarkAmount::Hard);

    let starts: Vec<f64> = m.app.suggestions_for(&src_id).iter().map(|s| s.start).collect();
    assert_eq!(starts, [0.5, 0.7, 0.9]);

    let first_id = m.app.suggestions_for(&src_id)[0].id.clone();
    let made_id = m.app.accept_suggestion(&first_id, &src_id).unwrap();
    let made = m.app.mark(&made_id).unwrap();
    assert_eq!(made.start, 0.5);
    assert_eq!(made.note, "칙");
    assert_eq!(made.amount, MarkAmount::Hard);
    assert!(made.requested.is_none());

    let second_id = m.app.suggestions_for(&src_id)[0].id.clone();
    assert!(m.app.dismiss_suggestion(&second_id, &mut m.deck));
    let remaining: Vec<f64> = m.app.suggestions_for(&src_id).iter().map(|s| s.start).collect();
    assert_eq!(remaining, [0.9]);

    let settings: AppSettingsFile = serde_json::from_str(&d.read("app.json")).unwrap();
    assert_eq!(settings.dismissed_suggestions.unwrap_or_default(), vec![format!("{src_id}@700")]);

    let all_made = m.app.accept_all_suggestions(&src_id);
    assert_eq!(all_made.len(), 1);
    assert_eq!(m.app.marks().len(), 3);
    assert!(m.app.suggestions_for(&src_id).is_empty());

    assert!(m.app.undo_accept_all(&mut m.deck));
    let starts: Vec<f64> = m.app.marks().iter().map(|mk| mk.start).collect();
    assert_eq!(starts, [0.2, 0.5]);

    m.select(Some(&src_id));
    m.app.listen_at(0.9, 0.9, 0.2, &mut m.deck);
    assert!(!m.app.mark_focused());
    assert!(m.app.is_hearing(0.9, 0.9));

    m.app.listen(None, Some(&src_id), None, true, &mut m.deck);
    assert!(m.app.selection().is_none());
    assert!(!m.app.is_hearing(0.9, 0.9));
    m.app.stop(&mut m.deck);

    m.app.delete_mark(&src_id, &mut m.deck);
    assert!(m.app.all_suggestions().is_empty());
}

#[test]
fn reference_card_keeps_repetition_and_clears_when_near() {
    let d = make_project("ref");
    let mut m = Model::new();
    m.open(&d);
    m.app.seek(0.3, &mut m.deck);
    m.app.add_mark(&mut m.deck);
    let mid = m.app.marks()[0].id.clone();
    assert!(!cards_for(&m.app.marks()[0]).iter().find(|c| c.kind == "attenuate").unwrap().on);

    m.app.set_card(&mid, CardKind::Attenuate, &CardChange { on: Some(true), ..Default::default() }, false);
    let donor = Donor {
        id: format!("{mid}@L3"),
        line: Some(3),
        section: Some("후렴".into()),
        text: Some("x".into()),
        start: 62.6,
        end: 62.6,
        offset: 62.3,
        score: None,
        clean_db: None,
        context_db: None,
        flags: None,
        extra: Default::default(),
    };
    m.app.use_donor(&mid, &donor);
    let att = m.app.marks()[0].chain.as_ref().unwrap().iter().find(|c| c.kind == "attenuate").unwrap();
    assert_eq!(att.reference.as_deref(), Some("repeat"));
    assert_eq!(att.offset, Some(62.3));

    m.app.set_card(&mid, CardKind::Attenuate, &CardChange { amount: Some(0.7), ..Default::default() }, false);
    let att = m.app.marks()[0].chain.as_ref().unwrap().iter().find(|c| c.kind == "attenuate").unwrap();
    assert_eq!(att.offset, Some(62.3));
    assert_eq!(att.amount, 0.7);
    assert_eq!(m.app.donor_offset_for(&m.app.marks()[0]), Some(62.3));

    m.app.set_card_reference(&mid, "near");
    let att = m.app.marks()[0].chain.as_ref().unwrap().iter().find(|c| c.kind == "attenuate").unwrap();
    assert_eq!(att.reference.as_deref(), Some("near"));
    assert!(att.offset.is_none());
    m.app.flush(&m.deck);
    let saved = d.read("marks.json");
    assert!(saved.contains(r#""ref":"near""#) || saved.contains(r#""ref": "near""#), "{saved}");
    assert!(!saved.contains(r#""offset""#), "{saved}");
}

#[test]
fn donor_searches_are_read_and_go_stale() {
    let d = make_project("donors");
    let mut m = Model::new();
    m.open(&d);
    m.app.seek(0.3, &mut m.deck);
    m.app.add_mark(&mut m.deck);
    let mid = m.app.marks()[0].id.clone();
    let json = format!(
        r#"{{"schema_version":1,"searches":[{{"mark_id":"{mid}","mark":[0.3,0.3],"band":null,"lyrics_offset":0,"algorithm":"lyrics-env-v1","donors":[{{"id":"{mid}@L2","line":2,"section":"후렴","text":"x","start":0.8,"end":0.8,"offset":0.5,"score":0.74,"clean_db":5.1,"context_db":2.3,"flags":[]}},{{"id":"{mid}@L3","line":3,"start":0.9,"end":0.9,"offset":0.6,"score":0.4,"flags":["key"]}}]}}]}}"#
    );
    d.write("donors.json", &json);
    m.open(&d);

    let s = m.app.donor_search_for(&m.app.marks()[0]).unwrap();
    let offsets: Vec<f64> = s.donors.iter().map(|x| x.offset).collect();
    assert_eq!(offsets, [0.5, 0.6]);
    assert!(!s.donors[0].is_flagged());
    assert!(s.donors[1].is_flagged());

    m.app.update_mark(&mid, |mk| {
        mk.start = 0.4;
        mk.end = 0.4;
    });
    assert!(m.app.donor_search_for(&m.app.marks()[0]).is_none());

    m.app.update_mark(&mid, |mk| {
        mk.start = 0.3;
        mk.end = 0.3;
        mk.fmin = Some(3000.0);
        mk.fmax = Some(6000.0);
    });
    assert!(m.app.donor_search_for(&m.app.marks()[0]).is_none());

    m.app.update_mark(&mid, |mk| {
        mk.fmin = None;
        mk.fmax = None;
    });
    assert!(m.app.donor_search_for(&m.app.marks()[0]).is_some());
    m.app.nudge_lyrics(0.05);
    assert!(m.app.donor_search_for(&m.app.marks()[0]).is_none());

    let other = make_project("donors2");
    m.open(&other);
    assert!(m.app.donor_searches().is_empty());
}

#[test]
fn accepted_suggestions_carry_fix_tone_band_stem_and_vocal_harmonics() {
    let d = make_project("carry");
    std::fs::create_dir_all(d.join("stems")).unwrap();
    std::fs::copy(d.join("audio.wav"), d.join("stems/vocals.wav")).unwrap();
    d.write(
        "stems.json",
        r#"{"schema_version":1,"parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"mag_r":0.74,"gain":1.0,"take":1}],"leftover_db":-30}"#,
    );
    let mut m = Model::new();
    m.open(&d);
    m.app.seek(0.2, &mut m.deck);
    m.app.add_mark(&mut m.deck);
    let src_id = m.app.marks()[0].id.clone();

    m.app.set_card(&src_id, CardKind::Tonal, &CardChange { on: Some(true), ..Default::default() }, false);
    m.app.set_card(&src_id, CardKind::Declick, &CardChange { on: Some(false), ..Default::default() }, false);
    m.app.set_card(&src_id, CardKind::Pitch, &CardChange { on: Some(true), cents: Some(35.0), shift_ms: Some(12.0), ..Default::default() }, false);
    m.app.use_donor(
        &src_id,
        &Donor {
            id: "x".into(),
            line: None,
            section: None,
            text: None,
            start: 0.9,
            end: 0.9,
            offset: 0.7,
            score: None,
            clean_db: None,
            context_db: None,
            flags: None,
            extra: Default::default(),
        },
    );
    m.cancel_renders();
    m.app.update_mark(&src_id, |mk| mk.stem = Some("vocals".into()));
    m.app.set_harmonics(&src_id, Some("gaps"));
    m.cancel_renders();

    let s1 = format!(
        r#"{{"schema_version":1,"searches":[{{"mark_id":"{src_id}","algorithm":"tone-v1","tone_hz":5214.8,"template":[0.2,0.2],"suggestions":[{{"id":"{src_id}~5215@500","start":0.5,"end":0.6,"score":17.0}},{{"id":"{src_id}~5215@800","start":0.8,"end":0.85,"score":16.0}}]}}]}}"#
    );
    d.write("suggestions.json", &s1);
    m.open(&d);
    assert!(m.app.search_for(&src_id).unwrap().is_tone());

    let made_ids = m.app.accept_all_suggestions(&src_id);
    assert_eq!(made_ids.len(), 2);
    assert!(m.no_render());
    for id in &made_ids {
        let mk = m.app.mark(id).unwrap();
        assert_eq!((mk.fmin, mk.fmax), (Some(5195.0), Some(5235.0)));
        assert_eq!(mk.harmonics.as_deref(), Some("gaps"));
        assert_eq!(mk.stem.as_deref(), Some("vocals"));
        assert!(mk.pitch.is_none());
        let ch = mk.chain.as_ref().unwrap();
        let att = ch.iter().find(|c| c.kind == "attenuate").unwrap();
        assert_eq!(att.reference.as_deref(), Some("near"));
        assert!(att.offset.is_none());
        assert!(ch.iter().find(|c| c.kind == "tonal").unwrap().on);
        let pitch = ch.iter().find(|c| c.kind == "pitch").unwrap();
        assert_eq!((pitch.cents, pitch.shift_ms), (Some(0.0), Some(0.0)));
    }

    // plain source without cards passes no chain
    m.app.seek(0.95, &mut m.deck);
    m.app.add_mark(&mut m.deck);
    let plain_id = m.app.marks().iter().find(|mk| (mk.start - 0.95).abs() < 1e-4).unwrap().id.clone();
    let s2 = format!(
        r#"{{"schema_version":1,"searches":[{{"mark_id":"{plain_id}","template":[0.95,0.95],"suggestions":[{{"id":"{plain_id}@300","start":0.3,"end":0.3,"score":0.9}}]}}]}}"#
    );
    d.write("suggestions.json", &s2);
    m.open(&d);
    let plain_made = m.app.accept_all_suggestions(&plain_id);
    assert_eq!(plain_made.len(), 1);
    assert!(m.app.mark(&plain_made[0]).unwrap().chain.is_none());

    // non-vocal picked note does not copy harmonics
    m.app.update_mark(&src_id, |mk| {
        mk.pitch = Some(70);
        mk.pitch_part = Some("keyboard".into());
    });
    let s3 = format!(
        r#"{{"schema_version":1,"searches":[{{"mark_id":"{src_id}","algorithm":"tone-v1","tone_hz":5214.8,"template":[0.2,0.2],"suggestions":[{{"id":"{src_id}~5215@700","start":0.7,"end":0.72,"score":15.0}}]}}]}}"#
    );
    d.write("suggestions.json", &s3);
    m.open(&d);
    let single_id = m.app.accept_suggestion(&format!("{src_id}~5215@700"), &src_id).unwrap();
    let single = m.app.mark(&single_id).unwrap();
    assert!(single.harmonics.is_none());
    assert!(m.app.scheduled_renders.iter().any(|id| id == &single_id));
}

#[test]
fn harmonics_need_pitch_or_voiced_contour_for_partials() {
    let d = make_project("harm");
    let melody = r#"{"schema_version":1,"hop":0.01,"tracks":[{"part":"vocals","name":"보컬","source":"pitch","notes":[{"s":0.2,"e":0.6,"pitch":64}],"contour":[null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0]}]}"#;
    d.write("melody.json", melody);
    let mut m = Model::new();
    m.open(&d);
    m.app.set_selection(Some((0.25, 0.4)), &mut m.deck);
    m.app.add_mark(&mut m.deck);
    let sung_id = m.app.marks()[0].id.clone();

    m.app.set_selection(Some((0.7, 0.9)), &mut m.deck);
    m.app.add_mark(&mut m.deck);
    let quiet_id = m.app.marks().iter().find(|mk| (mk.start - 0.7).abs() < 1e-4).unwrap().id.clone();

    assert!(m.app.partials_available(m.app.mark(&sung_id).unwrap()));
    assert!(!m.app.partials_available(m.app.mark(&quiet_id).unwrap()));

    for (s, e, want) in [(0.0, 0.15, false), (0.04, 0.24, false), (0.1, 0.3, true)] {
        let mut copy = m.app.mark(&sung_id).unwrap().clone();
        copy.start = s;
        copy.end = e;
        assert_eq!(m.app.partials_available(&copy), want, "{s}..{e}");
    }

    let mut picked = m.app.mark(&quiet_id).unwrap().clone();
    picked.pitch = Some(70);
    picked.pitch_part = Some("keyboard".into());
    assert!(m.app.partials_available(&picked));

    m.app.set_harmonics(&sung_id, Some("partials"));
    assert_eq!(m.app.mark(&sung_id).unwrap().harmonics.as_deref(), Some("partials"));
}

#[test]
fn find_similar_length_cap_and_engine_request_lifecycle() {
    let d = make_project("cap");
    d.write("project.json", r#"{"schema_version":1,"title":"cap","slug":"cap","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":4.0}"#);
    let mut m = Model::new();
    m.open(&d);
    m.app.set_selection(Some((0.2, 1.5)), &mut m.deck);
    m.app.add_mark(&mut m.deck);
    let mid = m.app.marks()[0].id.clone();

    // > 1.0s refused unless tonal is on
    assert!(!m.app.find_similar(&mid));
    assert_eq!(m.app.status().unwrap().korean(), "1초보다 긴 마커는 비슷한 곳 찾기를 할 수 없어요");

    m.app.set_card(&mid, CardKind::Tonal, &CardChange { on: Some(true), ..Default::default() }, false);
    m.cancel_renders();
    assert!(m.app.find_similar(&mid));
    assert_eq!(m.app.searching_mark_id(), Some(mid.as_str()));
    assert!(!m.app.find_similar(&mid));

    let reqs = m.app.take_engine_requests();
    assert_eq!(reqs.len(), 1);
    match &reqs[0] {
        EngineRequest::Similar { mark_id, args } => {
            assert_eq!(mark_id, &mid);
            assert_eq!(args[0], "similar");
            assert_eq!(args[2], mid);
        }
        other => panic!("unexpected request: {other:?}"),
    }

    d.write(
        "suggestions.json",
        &format!(r#"{{"schema_version":1,"searches":[{{"mark_id":"{mid}","suggestions":[{{"id":"{mid}@2000","start":2.0,"end":2.5,"score":0.9}}]}}]}}"#),
    );
    m.app.similar_finished(&mid, true, false, "");
    assert!(m.app.searching_mark_id().is_none());
    assert_eq!(m.app.suggestions_for(&mid).len(), 1);
    assert!(m.app.status().unwrap().korean().contains("1개"));

    assert!(m.app.find_donors(&mid));
    assert_eq!(m.app.searching_donors_mark_id(), Some(mid.as_str()));
    let dreqs = m.app.take_engine_requests();
    assert_eq!(dreqs.len(), 1);
    match &dreqs[0] {
        EngineRequest::Donors { mark_id, args } => {
            assert_eq!(mark_id, &mid);
            assert_eq!(args[0], "donors");
        }
        other => panic!("unexpected request: {other:?}"),
    }
    m.app.donors_finished(&mid, false, true, "");
    assert!(m.app.searching_donors_mark_id().is_none());
    assert_eq!(m.app.status().unwrap().korean(), "다른 반복 찾기를 취소했어요");
}
