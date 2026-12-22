//! The engine bridge against a real process: `helpers/fake_engine.py`, a few lines of Python that print,
//! fail, read and wait the way the engine does. Needs a Python 3 on PATH (or `AFTERTAKE_TEST_PYTHON`).

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use serde_json::Value;

use aftertake_core::engine::{CancelHandle, Engine, EngineCommand, EngineJob};
use aftertake_core::CoreError;

fn python() -> PathBuf {
    if let Some(named) = std::env::var_os("AFTERTAKE_TEST_PYTHON").filter(|p| !p.is_empty()) {
        return named.into();
    }
    // Windows has `python` (and a `python3` that only opens the Store); elsewhere `python3` is the sure one
    let names: [&str; 2] = if cfg!(windows) { ["python", "python3"] } else { ["python3", "python"] };
    for name in names {
        let runs = Command::new(name).args(["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"]).output();
        if runs.is_ok_and(|out| out.status.success()) {
            return name.into();
        }
    }
    panic!("these tests run a Python helper: put Python 3.9+ on PATH or name one in AFTERTAKE_TEST_PYTHON");
}

fn engine(lang: &str) -> Engine {
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("helpers").join("fake_engine.py");
    Engine::new(EngineCommand::Other { program: python(), args: vec![script.to_string_lossy().into_owned()] }, lang)
}

/// Tests run at the same time, and two can start within one tick of the clock (a microsecond on macOS): the count keeps
/// their files apart, so none removes another's when it ends.
static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

fn temp_file(label: &str) -> PathBuf {
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
    let count = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    std::env::temp_dir().join(format!("aftertake-core-{label}-{}-{stamp}-{count}", std::process::id()))
}

#[test]
fn a_command_runs_and_its_lines_arrive_as_progress() {
    let mut seen = Vec::new();
    let out = engine("ko").run(&EngineJob::new(["progress"]), &CancelHandle::new(), &mut |line| seen.push(line.to_string())).unwrap();
    // the two path lines and the empty line are not shown; a rewritten line is two
    assert_eq!(seen, ["스템 나누는 중 1/2", "스템 나누는 중 2/2", "음정 재는 중 50%", "음정 재는 중 100%", "다 됐어요 ✓ 日本語 中文"]);
    assert!(out.stdout.contains("프로젝트: /p/가상의-노래") && out.stdout.contains("내보냄: /p/가상의-노래/master.wav"));
    assert_eq!(out.stderr, "");
    assert_eq!(out.text, out.stdout);
}

#[test]
fn a_failure_carries_what_the_engine_said() {
    let mut seen = Vec::new();
    let e = engine("ko").run(&EngineJob::new(["fail"]), &CancelHandle::new(), &mut |line| seen.push(line.to_string())).unwrap_err();
    match &e {
        CoreError::EngineFailed { code, output } => {
            assert_eq!(*code, Some(2));
            assert_eq!(output, "✗ 곡을 찾지 못했어요: 없는-곡");
        }
        other => panic!("{other}"),
    }
    assert_eq!(e.code(), "engine_failed");
    // the reason is shown as the last progress line too, without its mark
    seen.sort();
    assert_eq!(seen, ["가져오는 중", "곡을 찾지 못했어요: 없는-곡"]);
    let unknown = engine("ko").run(&EngineJob::new(["nothing-like-this"]), &CancelHandle::new(), &mut |_| {}).unwrap_err();
    assert!(matches!(unknown, CoreError::EngineFailed { code: Some(64), .. }), "{unknown}");
}

#[test]
fn the_engine_is_started_in_utf8_with_the_apps_language() {
    let mut engine = engine("ja");
    engine.projects = Some(PathBuf::from("/p/곡들"));
    let mut progress = 0;
    let job = EngineJob::new(["env", "--json", "가상의-노래"]).env("FAKE_EXTRA", "한글 값");
    let out = engine.run(&job, &CancelHandle::new(), &mut |_| progress += 1).unwrap();
    assert_eq!(progress, 0, "a --json command's output is its result, not progress");
    let told: Value = out.json().unwrap();
    assert_eq!(told["env"]["AFTERTAKE_LANG"], "ja");
    assert_eq!(told["env"]["AFTERTAKE_PROJECTS"], "/p/곡들");
    assert_eq!(told["env"]["PYTHONUTF8"], "1");
    assert_eq!(told["env"]["PYTHONIOENCODING"], "utf-8");
    assert_eq!(told["env"]["PYTHONUNBUFFERED"], "1");
    assert_eq!(told["env"]["FAKE_EXTRA"], "한글 값");
    assert_eq!(told["utf8_mode"], 1);
    assert_eq!((told["stdout"].as_str(), told["stdin"].as_str()), (Some("utf-8"), Some("utf-8")));
    assert_eq!(told["title"], "가상의 노래");                    // Korean out of the pipe, whatever the code page
    assert_eq!(told["argv"][2], "가상의-노래");                  // and Korean into the command line
    // the same through run_json
    let again: Value = engine.run_json(&job, &CancelHandle::new()).unwrap();
    assert_eq!(again, told);
}

#[test]
fn korean_goes_in_through_standard_input() {
    let text = "{\"note\": \"후렴 '사' 치찰음 — 살짝만\", \"marks\": [1, 2.5], \"emoji\": \"🎵\"}";
    let job = EngineJob::new(["stdin", "--json"]).stdin(text);
    let out = engine("ko").run(&job, &CancelHandle::new(), &mut |_| {}).unwrap();
    let got: Value = out.json().unwrap();
    assert_eq!(got["text"], text);
    assert_eq!(got["chars"], text.chars().count());
    assert_eq!(got["parsed"]["note"], "후렴 '사' 치찰음 — 살짝만");
    assert_eq!(out.stderr.trim(), "읽는 중");                     // stderr is kept apart from the JSON
    assert!(out.text.contains("읽는 중") && out.text.contains("치찰음"));
}

#[test]
fn a_lot_of_output_on_both_pipes_is_all_read() {
    let mut lines = 0usize;
    let out = engine("ko").run(&EngineJob::new(["flood"]), &CancelHandle::new(), &mut |_| lines += 1).unwrap();
    assert!(out.stdout.len() >= 1 << 20 && out.stderr.len() >= 1 << 20, "{} / {}", out.stdout.len(), out.stderr.len());
    assert_eq!(out.stdout, out.stderr);
    assert_eq!(out.text.len(), out.stdout.len() * 2);
    assert_eq!(lines, out.stdout.lines().count() * 2);
    assert!(out.stdout.lines().all(|l| l == "가나다라마바사아자차카타파하 0123456789"));
}

/// Both pipes pour multi-byte text at once, in pieces that end inside characters: the joined text keeps every
/// character of both whole (no U+FFFD), and nothing is lost or added. Before each stream was decoded on its
/// own, a stderr chunk landing inside a stdout "가" made the text 3 bytes longer per cut (2097255 vs 2097252).
#[test]
fn multibyte_text_on_both_pipes_at_once_stays_whole() {
    const LINE: &str = "가나다 é ü 日本語 🎵🎸 한글-ㅅㅆ 끝\n"; // fake_engine.py FLOOD_UTF8_LINE
    const LINES: usize = 6000; // FLOOD_UTF8_LINES
    let expected = LINE.repeat(LINES);
    for round in 0..3 {
        let mut progress = 0usize;
        let out = engine("ko").run(&EngineJob::new(["flood_utf8"]), &CancelHandle::new(), &mut |_| progress += 1).unwrap();
        // each stream byte for byte
        assert_eq!(out.stdout.len(), expected.len(), "round {round}");
        assert!(out.stdout == expected, "round {round}: stdout differs");
        assert!(out.stderr == expected, "round {round}: stderr differs");
        // the joined text: no replacement character, every byte and character of both
        let bad = out.text.matches('\u{fffd}').count();
        assert_eq!(bad, 0, "round {round}: {bad} characters were cut");
        assert_eq!(out.text.len(), out.stdout.len() + out.stderr.len(), "round {round}");
        assert_eq!(out.text.chars().count(), 2 * expected.chars().count(), "round {round}");
        for ch in ['가', 'é', '日', '🎵', 'ㅆ', '끝'] {
            assert_eq!(out.text.matches(ch).count(), 2 * expected.matches(ch).count(), "round {round}: {ch}");
        }
        // and every line arrived as progress, from both pipes
        assert_eq!(progress, 2 * LINES, "round {round}");
    }
}

/// The number the helper's helper last wrote, once it has written one.
fn heartbeat(path: &Path) -> Option<u64> {
    std::fs::read_to_string(path).ok()?.trim().parse().ok()
}

fn wait_for(what: &str, limit: Duration, mut done: impl FnMut() -> bool) {
    let started = Instant::now();
    while !done() {
        assert!(started.elapsed() < limit, "waited {limit:?} for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// After a stop, nothing the command started is left running: the helper's helper stops writing.
fn assert_stopped(beat: &Path) {
    std::thread::sleep(Duration::from_millis(300));
    let then = heartbeat(beat);
    std::thread::sleep(Duration::from_millis(500));
    assert_eq!(heartbeat(beat), then, "the process the command started is still running");
    let _ = std::fs::remove_file(beat);
}

#[test]
fn a_stop_ends_the_command_and_what_it_started() {
    let beat = temp_file("cancel");
    let cancel = CancelHandle::new();
    let (tx, rx) = mpsc::channel();
    let (job, handle, engine) = (EngineJob::new(["sleep".to_string(), beat.to_string_lossy().into_owned()]), cancel.clone(), engine("ko"));
    let runner = std::thread::spawn(move || {
        engine.run(&job, &handle, &mut |line| {
            let _ = tx.send(line.to_string());
        })
    });
    assert_eq!(rx.recv_timeout(Duration::from_secs(60)).unwrap(), "시작");
    wait_for("the helper's helper to start", Duration::from_secs(60), || heartbeat(&beat).is_some_and(|n| n >= 2));

    let stopped_at = Instant::now();
    cancel.cancel();
    let result = runner.join().unwrap();
    assert!(matches!(result, Err(CoreError::EngineCancelled)), "{result:?}");
    assert!(stopped_at.elapsed() < Duration::from_secs(10), "{:?}", stopped_at.elapsed());
    assert_stopped(&beat);
}

#[test]
fn a_command_past_its_time_is_stopped() {
    let beat = temp_file("timeout");
    let job = EngineJob::new(["sleep".to_string(), beat.to_string_lossy().into_owned()]).timeout(Duration::from_millis(1500));
    let started = Instant::now();
    let mut seen = Vec::new();
    let e = engine("ko").run(&job, &CancelHandle::new(), &mut |line| seen.push(line.to_string())).unwrap_err();
    match e {
        CoreError::EngineTimedOut { seconds } => assert_eq!(seconds, 1.5),
        other => panic!("{other}"),
    }
    assert!(started.elapsed() >= Duration::from_millis(1500) && started.elapsed() < Duration::from_secs(15), "{:?}", started.elapsed());
    assert_stopped(&beat);
}

#[test]
fn a_command_that_ends_in_time_is_not_stopped() {
    let job = EngineJob::new(["progress"]).timeout(Duration::from_secs(120));
    assert!(engine("ko").run(&job, &CancelHandle::new(), &mut |_| {}).is_ok());
}
