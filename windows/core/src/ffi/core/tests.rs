use std::sync::Arc;

use serde_json::json;

use crate::analysis::Peaks;
use crate::app::test_support::make_project;
use crate::ffi::song::SongCommand;

use super::events::EVENT_LIMIT;
use super::link_host::link_print;
use super::{Command, Core};

#[test]
fn progress_coalesces_per_job_and_never_evicts_completions_or_state() {
    let core = Core::new(r#"{"output":"headless"}"#).unwrap();
    let queue = &core.shared;
    queue.push(json!({"type":"engine_done","job":1,"ok":true}));
    queue.push(json!({"type":"files_changed","files":["marks.json"]}));
    for n in 0..EVENT_LIMIT * 2 {
        queue.push(json!({"type":"engine_progress","job":2 + n % 2,"line":n}));
    }
    let events = core.poll_events();
    assert_eq!(events.len(), 4);
    assert_eq!(events[0]["job"], 1);
    assert_eq!(events[1]["type"], "files_changed");
    assert_eq!(events[2]["line"], EVENT_LIMIT * 2 - 2);
    assert_eq!(events[3]["line"], EVENT_LIMIT * 2 - 1);
    for n in 0..=EVENT_LIMIT { queue.push(json!({"type":"engine_done","job":n})); }
    queue.push(json!({"type":"engine_progress","job":99}));
    let events = core.poll_events();
    assert_eq!(events.len(), EVENT_LIMIT + 1);
    assert!(events.iter().enumerate().all(|(n, e)| e["job"] == n && e["type"] == "engine_done"));
}

#[test]
fn stale_load_cannot_publish_audio_or_analysis_after_close_and_reopen() {
    let project = make_project("stale-load");
    let core = Core::new(r#"{"output":"headless"}"#).unwrap();
    core.open_project(project.path()).unwrap();
    let (generation, pcm) = core.begin_load(|s| s.slot(0)).unwrap();
    let peaks = Arc::new(Peaks::compute(pcm.samples(), pcm.channels(), 128).unwrap());
    core.close_project(false).unwrap();
    assert!(core.with_current(generation, |_| Ok(())).is_err());
    core.open_project(project.path()).unwrap();
    assert!(core.with_current(generation, |s| {
        s.player().set_source(1, Some(pcm.clone()));
        s.peaks.insert(0, (pcm, peaks));
        Ok(())
    }).is_err());
    assert!(core.peaks(0).is_err());
    assert!(core.with_session(|s| s.slot(1)).is_err());
    let reopened = core.lock().session_gen;
    core.open_project(project.path()).unwrap();
    assert!(core.with_current(reopened, |_| Ok(())).is_err());
}

#[test]
fn idle_link_polls_skip_fingerprints_but_marker_changes_are_detected() {
    let project = make_project("revision");
    let core = Core::new(r#"{"output":"headless","poll_ms":0}"#).unwrap();
    core.open_project(project.path()).unwrap();
    core.run(Command::StartLink {
        bind_host: Some("127.0.0.1".into()), allow_lan: None, port: Some(0),
        token_store_path: Some(project.join("link.json").to_string_lossy().into_owned()),
        cache_dir: Some(project.join("cache").to_string_lossy().into_owned()),
        server_name: None, pairing_seconds: Some(0.0), keepalive_seconds: None, transcoder: None,
    }).unwrap();
    let revision = core.with_session(|s| {
        s.link_print = 0;
        Ok(s.link_revision)
    }).unwrap();
    core.poll_events();
    core.with_session(|s| {
        assert_eq!(s.link_revision, revision);
        assert_eq!(s.link_print, 0, "idle polling recomputed the fingerprint");
        Ok(())
    }).unwrap();
    core.run(Command::Song(SongCommand::AddMark)).unwrap();
    core.with_session(|s| {
        assert_ne!(s.link_revision, revision);
        assert_eq!(s.link_print, link_print(&s.app));
        Ok(())
    }).unwrap();
}

#[test]
fn the_recovery_copy_holds_the_edits_a_stopped_marks_file_cannot_take() {
    let project = make_project("recovery-copy");
    let core = Core::new(r#"{"output":"headless"}"#).unwrap();
    core.open_project(project.path()).unwrap();
    core.run(Command::Song(SongCommand::AddMark)).unwrap();
    let marks = project.join("marks.json");
    std::fs::remove_file(&marks).unwrap();
    std::fs::create_dir(&marks).unwrap(); // nothing can be written over it
    core.run(Command::Seek { time: 0.7 }).unwrap();
    core.run(Command::Song(SongCommand::AddMark)).unwrap();
    assert!(core.close_project(false).is_err());

    let answer = core.command(r#"{"type":"MarksRecovery"}"#);
    let file: crate::model::MarksFile = serde_json::from_value(answer["file"].clone()).unwrap();
    assert_eq!(file.marks.len(), 2);
    assert_eq!(file.schema_version, crate::model::SCHEMA_VERSION);
    assert_eq!(std::fs::read_dir(&marks).unwrap().count(), 0, "the copy is the caller's to write");
    assert_eq!(core.command(r#"{"type":"GetAppState"}"#)["master_settings"]["target"], json!(-14.0));
    core.close_project(true).unwrap();
}

#[test]
fn drop_revokes_undispatched_link_master_and_render_triggers() {
    for kind in ["master", "render"] {
        let project = make_project(&format!("drop-revoke-{kind}"));
        let dir = project.path().to_path_buf();
        let slug = crate::link::project::slug_of(&dir);
        let op_id = format!("trig-{kind}");
        let op = if kind == "master" {
            json!({"op_id": op_id, "type": "trigger_master"})
        } else {
            json!({"op_id": op_id, "type": "trigger_render", "mark_id": "m1"})
        };
        let req: crate::model::link::LinkOpBatchRequest =
            serde_json::from_value(json!({"client_id": "phone", "ops": [op]})).unwrap();
        {
            let core = Core::new(r#"{"output":"headless","poll_ms":0}"#).unwrap();
            core.open_project(&dir).unwrap();
            if kind == "render" {
                let marks = crate::model::MarksFile::new(vec![crate::app::marks::blank_mark("m1", 0.1, 0.2, crate::model::MarkKind::Noise)]);
                let mut m = marks;
                m.marks[0].chain = Some(vec![crate::model::ChainCard::new("denoise", true, 0.5)]);
                crate::files::ProjectFiles::new(&dir).write("marks.json", &m).unwrap();
                core.with_session(|s| {
                    s.app.poll_files(&mut s.transport);
                    Ok(())
                }).unwrap();
            }
            let host = core.build_link_host(&crate::files::Host::current());
            let resp = host.apply_ops(&slug, &req).unwrap().unwrap();
            assert_eq!(resp.receipts[0].status, "applied", "{kind}: {resp:?}");
            // Drop Core WITHOUT calling poll_events so neither trigger is dispatched.
        }
        let core2 = Core::new(r#"{"output":"headless","poll_ms":0}"#).unwrap();
        core2.open_project(&dir).unwrap();
        let host2 = core2.build_link_host(&crate::files::Host::current());
        let retry = host2.apply_ops(&slug, &req).unwrap().unwrap();
        assert_eq!(retry.receipts[0].status, "applied", "{kind}: drop must revoke undispatched receipt");
    }
}

#[test]
fn finish_engine_jobs_reserves_follow_up_render_before_returning() {
    let project = make_project("reserve-follow-up");
    let core = Core::new(r#"{"output":"headless","poll_ms":0}"#).unwrap();
    core.open_project(project.path()).unwrap();
    let a = core.command(r#"{"type":"MarkRange","start":0.1,"end":0.2}"#)["mark_id"].as_str().unwrap().to_string();
    let b = core.command(r#"{"type":"MarkRange","start":0.5,"end":0.6}"#)["mark_id"].as_str().unwrap().to_string();
    let (job_a, mut events) = core.with_session(|s| {
        s.app.set_card(&a, crate::model::CardKind::Denoise, &crate::app::marks::CardChange { on: Some(true), amount: Some(0.5), ..Default::default() }, true);
        s.app.set_card(&b, crate::model::CardKind::Denoise, &crate::app::marks::CardChange { on: Some(true), amount: Some(0.8), ..Default::default() }, true);
        let reserved = Core::reserve_engine_requests(s, || core.next_job());
        assert_eq!(reserved.len(), 1, "only render A should launch first");
        let job_a = reserved[0].0;
        let events = vec![json!({"type":"engine_done","job":job_a,"ok":true,"stdout":"ok","stderr":""})];
        Ok((job_a, events))
    }).unwrap();

    // Immediately after finish_engine_jobs (before drain_loads or spawn_reserved),
    // follow-up render B must already occupy s.app_jobs so CloseProject and commands see it.
    let (_gen, reserved) = core.finish_engine_jobs(&mut events).expect("follow-up render B must be reserved inside lock");
    assert_eq!(reserved.len(), 1);
    let job_b = reserved[0].0;
    assert_ne!(job_a, job_b);
    core.with_session(|s| {
        assert!(matches!(s.app_jobs.get(&job_b), Some(super::jobs::AppJob::Render { mark_id, .. }) if mark_id == &b));
        assert!(s.app.engine_requests.is_empty());
        Ok(())
    }).unwrap();

    // Closing preserves reserved job_b in detached_renders.
    core.close_project(false).unwrap();
    let detached_match = core.lock().detached_renders.iter().any(|q| q.active_job == Some(job_b) && q.active_mark_id.as_deref() == Some(b.as_str()));
    assert!(detached_match, "closing right after completion must keep reserved follow-up job {job_b}");
}

#[test]
fn link_queued_render_does_not_steal_or_hide_checkup_job_id() {
    let py = std::process::Command::new("python3")
        .arg("--version")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|_| "python3")
        .or_else(|| {
            std::process::Command::new("python")
                .arg("--version")
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|_| "python")
        });
    let Some(py) = py else { return };
    let project = make_project("r8-p2-04-checkup-job-id");
    let fake = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let cfg = json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","120"],"poll_ms":0});
    let core = Core::new(&cfg.to_string()).unwrap();
    core.open_project(project.path()).unwrap();
    let a = core.command(r#"{"type":"MarkRange","start":0.1,"end":0.2}"#)["mark_id"].as_str().unwrap().to_string();

    // Queue a Link-style render without draining, then run manual checkup.
    core.with_session(|s| {
        s.app.set_card(&a, crate::model::CardKind::Denoise, &crate::app::marks::CardChange { on: Some(true), amount: Some(0.5), ..Default::default() }, true);
        Ok(())
    }).unwrap();
    let reply = core.run(Command::Song(SongCommand::RunCheckup)).unwrap();
    let checkup_id = reply["job"].as_u64().expect("manual checkup must keep its own job id");
    let all_jobs: Vec<u64> = reply["jobs"].as_array().expect("jobs array when render also launched").iter().map(|v| v.as_u64().unwrap()).collect();
    assert_eq!(all_jobs.len(), 2);
    assert!(all_jobs.contains(&checkup_id));
    core.with_session(|s| {
        assert!(matches!(s.app_jobs.get(&checkup_id), Some(super::jobs::AppJob::Checkup)));
        Ok(())
    }).unwrap();

    // Queue another render while checkup is already running (after A finishes rendering), then call RunCheckup again: must NOT return render as "job".
    let b = core.command(r#"{"type":"MarkRange","start":0.5,"end":0.6}"#)["mark_id"].as_str().unwrap().to_string();
    core.with_session(|s| {
        s.app.render_finished(&a, true, "ok", &mut s.transport);
        s.app.set_card(&b, crate::model::CardKind::Denoise, &crate::app::marks::CardChange { on: Some(true), amount: Some(0.6), ..Default::default() }, true);
        Ok(())
    }).unwrap();
    let dup = core.run(Command::Song(SongCommand::RunCheckup)).unwrap();
    assert!(dup.get("job").is_none(), "duplicate checkup must never bind unrelated render as job: {dup}");
    assert_eq!(dup["jobs"].as_array().map(Vec::len), Some(1));
    core.close_project(true).unwrap();
}

#[test]
fn analyze_beats_distinguishes_launch_failure_duplicate_and_post_launch_failure() {
    // 1. Launch failure (engine not found): started=false, no job, launch_error=engine_not_found, analyzing_beats=false.
    let project = make_project("beats-launch-outcomes");
    let core_missing = Core::new(r#"{"output":"headless","poll_ms":0}"#).unwrap();
    core_missing.force_engine_not_found.store(true, std::sync::atomic::Ordering::SeqCst);
    core_missing.open_project(project.path()).unwrap();
    let failed = core_missing.run(Command::Song(SongCommand::AnalyzeBeats { force: false })).unwrap();
    assert_eq!(failed["started"], json!(false), "launch failure reply: {failed}");
    assert!(failed.get("job").is_none(), "launch failure must not emit a job id: {failed}");
    assert_eq!(failed["launch_error"]["code"], json!("engine_not_found"));
    assert_eq!(core_missing.run(Command::Song(SongCommand::GetAppState)).unwrap()["analyzing_beats"], json!(false));
    assert!(core_missing.poll_events().is_empty());
    core_missing.close_project(true).unwrap();

    // 2. Duplicate refusal while running and post-launch failure emit distinct replies/events.
    let py = std::process::Command::new("python3")
        .arg("--version")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|_| "python3")
        .or_else(|| {
            std::process::Command::new("python")
                .arg("--version")
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|_| "python")
        });
    let Some(py) = py else { return };

    let sleep_cfg = json!({
        "output": "headless",
        "engine_program": py,
        "engine_args": ["-c", "import time; time.sleep(0.15)"],
        "poll_ms": 0
    });
    let core_dup = Core::new(&sleep_cfg.to_string()).unwrap();
    core_dup.open_project(project.path()).unwrap();
    let first = core_dup.run(Command::Song(SongCommand::AnalyzeBeats { force: false })).unwrap();
    assert_eq!(first["started"], json!(true));
    assert!(first["job"].as_u64().is_some());
    assert!(first.get("launch_error").is_none());
    let dup = core_dup.run(Command::Song(SongCommand::AnalyzeBeats { force: true })).unwrap();
    assert_eq!(dup["started"], json!(false));
    assert!(dup.get("job").is_none());
    assert!(dup.get("launch_error").is_none());
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    let mut saw_done = false;
    while std::time::Instant::now() < deadline && !saw_done {
        for ev in core_dup.poll_events() {
            if ev["type"] == "engine_done" && ev["app"] == "beats" {
                saw_done = true;
            }
        }
        if !saw_done {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
    }
    assert!(saw_done);
    assert_eq!(core_dup.run(Command::Song(SongCommand::GetAppState)).unwrap()["analyzing_beats"], json!(false));
    core_dup.close_project(true).unwrap();

    let fail_cfg = json!({
        "output": "headless",
        "engine_program": py,
        "engine_args": ["-c", "import sys; sys.exit(2)"],
        "poll_ms": 0
    });
    let core_post = Core::new(&fail_cfg.to_string()).unwrap();
    core_post.open_project(project.path()).unwrap();
    let post = core_post.run(Command::Song(SongCommand::AnalyzeBeats { force: false })).unwrap();
    assert_eq!(post["started"], json!(true));
    assert!(post["job"].as_u64().is_some());
    assert!(post.get("launch_error").is_none());
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    let mut done_ev = None;
    while std::time::Instant::now() < deadline && done_ev.is_none() {
        done_ev = core_post.poll_events().into_iter().find(|ev| ev["type"] == "engine_done" && ev["app"] == "beats");
        if done_ev.is_none() {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
    }
    let done_ev = done_ev.expect("post-launch failure must emit engine_done");
    assert_eq!(done_ev["ok"], json!(false));
    assert_eq!(core_post.run(Command::Song(SongCommand::GetAppState)).unwrap()["analyzing_beats"], json!(false));
    core_post.close_project(true).unwrap();
}
