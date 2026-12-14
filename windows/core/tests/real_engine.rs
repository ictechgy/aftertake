//! The bridge against the real engine: found the way the app finds it, started the way the app starts it.
//!
//! Needs the repo's `engine/` and uv (a development machine, or a CI job that installs them). Without them
//! the test says so and passes; set `AFTERTAKE_REQUIRE_ENGINE=1` to make that a failure.
//!
//! The engine works in a projects folder of this test's own (a temp folder with Korean in its name): no
//! real project is listed or opened.

use std::path::PathBuf;
use std::time::Duration;

use aftertake_core::engine::{CancelHandle, Engine, EngineCommand, EngineJob};
use aftertake_core::files::{list_projects, Host, ProjectFiles};
use aftertake_core::model::{BeatProjectMeta, ProjectKind, ProjectMeta};
use aftertake_core::CoreError;

struct TempProjects(PathBuf);

impl Drop for TempProjects {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn located() -> Option<Engine> {
    let here = std::env::current_exe().unwrap();
    match EngineCommand::locate(here.parent().unwrap(), &Host::current()) {
        Ok(command) => Some(Engine::new(command, "en")),
        Err(e) => {
            assert!(std::env::var_os("AFTERTAKE_REQUIRE_ENGINE").is_none(), "AFTERTAKE_REQUIRE_ENGINE is set, but: {e}");
            println!("skipped: {e}");
            None
        }
    }
}

#[test]
fn the_real_engine_runs_in_a_folder_with_korean_in_its_name() {
    let Some(mut engine) = located() else { return };
    println!("engine: {:?}", engine.command);
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
    let projects = TempProjects(std::env::temp_dir().join(format!("aftertake-core-곡들-{}-{stamp}", std::process::id())));
    std::fs::create_dir_all(&projects.0).unwrap();
    engine.projects = Some(projects.0.clone());
    let cancel = CancelHandle::new();
    // the first run on a machine may have uv set the environment up: allow it time
    let job = |args: &[&str]| EngineJob::new(args.iter().copied()).timeout(Duration::from_secs(600));

    // where the engine says the projects are is where we told it
    let out = engine.run(&job(&["root"]), &cancel, &mut |_| {}).unwrap();
    let said = PathBuf::from(out.stdout.trim());
    assert_eq!(std::fs::canonicalize(&said).unwrap(), std::fs::canonicalize(&projects.0).unwrap(), "{:?}", out.stdout);

    // it makes a beat project there; its path line is not progress, and nothing else is printed
    let mut seen = Vec::new();
    let out = engine.run(&job(&["new-beat", "가상 비트"]), &cancel, &mut |line| seen.push(line.to_string())).unwrap();
    assert!(seen.is_empty(), "{seen:?}");
    assert!(out.stdout.trim_start().starts_with("프로젝트: "), "{:?}", out.stdout);

    // the files module finds it and the model reads it
    let found = list_projects(&projects.0);
    assert_eq!(found.len(), 1, "{found:?}");
    let files = ProjectFiles::new(&found[0]);
    assert!(files.read::<ProjectKind>("project.json").unwrap().is_beat());
    let meta: BeatProjectMeta = files.read_checked("project.json").unwrap().unwrap();
    assert_eq!((meta.title.as_str(), meta.kind.as_str(), meta.sample_rate, meta.channels), ("가상 비트", "beat", 48000, 2));
    assert!(files.read::<ProjectMeta>("project.json").is_none(), "a beat's project.json is not a song's");
    assert!(aftertake_core::files::portable_name(&meta.slug), "{}", meta.slug);

    // a failure comes back as the engine's own words, in the language it was asked for
    let e = engine.run(&job(&["checkup", "없는-곡"]), &cancel, &mut |_| {}).unwrap_err();
    match e {
        CoreError::EngineFailed { code, output } => {
            assert_ne!(code, Some(0));
            assert!(output.starts_with("✗ "), "{output:?}");
            println!("the engine said: {output}");
        }
        other => panic!("{other}"),
    }
}
