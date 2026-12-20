//! `ProjectTestCase.swift` for the Rust tests: throwaway song folders (one silent second, 48 kHz, stereo),
//! marks, fixes and AI marks written as the app and the engine write them, and a [`Model`] that stands where
//! the Mac tests' `AppModel` stands: the song screen ([`SongApp`]) over a transport with no output device.
//!
//! The Mac tests wait on the run loop for files to be noticed and audio to be read; here [`Model::poll`]
//! looks at the files and [`Model::pump`] reads every slot asked for, at once.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use super::SongApp;
use crate::audio::transport::Transport;
use crate::audio::{OutputFormat, OutputKind, Pcm, Player};
use crate::files::atomic::testdir::TestDir;
use crate::model::{MarksFile, SessionFile};

/// A song folder that goes when the test ends.
pub(crate) struct Project {
    dir: TestDir,
}

impl Project {
    pub fn path(&self) -> &Path {
        self.dir.path()
    }

    pub fn join(&self, name: &str) -> PathBuf {
        name.split('/').fold(self.path().to_path_buf(), |p, part| p.join(part))
    }

    /// Writes a file of the project as another process would: a temp file, then a rename.
    pub fn write(&self, name: &str, text: &str) {
        let path = self.join(name);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        let tmp = path.with_extension(format!("tmp-{}", crate::files::atomic::token()));
        std::fs::write(&tmp, text).unwrap();
        // tried again while Windows holds the target (a scanner opening the file), as the engine's rename is
        crate::files::atomic::replace(&tmp, &path).unwrap();
    }

    pub fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.join(name)).unwrap()
    }
}

/// `makeProject`: a one-second silent song with an empty marks.json.
pub(crate) fn make_project(name: &str) -> Project {
    let dir = TestDir::new(&format!("app-{name}"));
    let p = Project { dir };
    crate::audio::pcm::wav::write_f32(&p.join("audio.wav"), 2, 48000, &vec![0.0; 96000]).unwrap();
    p.write("project.json", &format!(r#"{{"schema_version":1,"title":"{name}","slug":"{name}","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":1.0}}"#));
    p.write("marks.json", r#"{"schema_version":1,"marks":[]}"#);
    p
}

/// One mark as marks.json holds it.
pub(crate) fn mark_row(id: &str, start: f64, end: f64) -> String {
    mark_row_with(id, start, end, "")
}

pub(crate) fn mark_row_with(id: &str, start: f64, end: f64, extra: &str) -> String {
    format!(
        r#"{{"id":"{id}","start":{start},"end":{end},"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"open","created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:00.000+09:00"{extra}}}"#
    )
}

pub(crate) fn write_marks(p: &Project, rows: &[String]) {
    p.write("marks.json", &format!(r#"{{"schema_version":1,"marks":[{}]}}"#, rows.join(",")));
}

/// A fix: (id, fix number or none, mark id or none).
pub(crate) type Fix<'a> = (&'a str, Option<i64>, Option<&'a str>);

/// Fixes copied from the song's audio, as the engine writes them.
pub(crate) fn write_fixes(p: &Project, items: &[Fix]) {
    std::fs::create_dir_all(p.join("candidates")).unwrap();
    let rows: Vec<String> = items
        .iter()
        .map(|(id, number, mark)| {
            let file = p.join(&format!("candidates/{id}.wav"));
            if !file.exists() {
                std::fs::copy(p.join("audio.wav"), &file).unwrap();
            }
            let number = number.map(|n| format!(r#","number":{n}"#)).unwrap_or_default();
            let mark = mark.map(|m| format!("\"{m}\"")).unwrap_or_else(|| "null".into());
            format!(r#"{{"id":"{id}"{number},"label":"{id}","file":"candidates/{id}.wav","mark_id":{mark},"created":"2026-11-23T10:00:00.000+09:00"}}"#)
        })
        .collect();
    p.write("candidates.json", &format!(r#"{{"schema_version":1,"candidates":[{}]}}"#, rows.join(",")));
}

/// One AI mark as the engine's add_marks writes it into ai_marks.json.
pub(crate) fn ai_row(id: &str, start: &str, end: f64, kind: &str, extra: &str) -> String {
    format!(
        r#"{{"id":"{id}","start":{start},"end":{end},"kind":"{kind}","note":"AI가 들은 칙 소리","amount":"normal","keep":["melody","timing"],"created":"2026-11-23T10:00:00.000+09:00"{extra}}}"#
    )
}

pub(crate) fn write_ai_marks(p: &Project, rows: &[String]) {
    p.write("ai_marks.json", &format!(r#"{{"schema_version":1,"marks":[{}]}}"#, rows.join(",")));
}

pub(crate) fn saved_marks(p: &Project) -> MarksFile {
    serde_json::from_str(&p.read("marks.json")).unwrap()
}

pub(crate) fn session(p: &Project) -> SessionFile {
    serde_json::from_str(&p.read("session.json")).unwrap()
}

/// A transport over a player with no device, the song's second of silence in slot 0.
pub(crate) fn deck() -> Transport {
    let player = Arc::new(Player::with_output(48000.0, 2, OutputKind::Headless(OutputFormat { sample_rate: 48000.0, channels: 2 })));
    player.set_source(0, Some(Pcm::from_samples(2, 48000.0, vec![0.0; 96000]).unwrap()));
    Transport::new(player, 1.0)
}

/// The song screen and its transport, as the Mac tests' `AppModel`.
pub(crate) struct Model {
    pub app: SongApp,
    pub deck: Transport,
}

impl Model {
    pub fn new() -> Model {
        Model { app: SongApp::new(), deck: deck() }
    }

    /// `AppModel().open(d)`, its audio read.
    pub fn open(&mut self, p: &Project) {
        self.app.open(p.path(), &mut self.deck).unwrap();
        self.pump();
    }

    /// Opened on the easy side.
    pub fn easy(p: &Project) -> Model {
        let mut m = Model::new();
        m.open(p);
        m.app.set_song_easy(true, &mut m.deck);
        m
    }

    /// Reads every slot asked for, as the FFI does: a WAV decoded, an engine raw float32 file mapped; one that
    /// does not read is reported so.
    pub fn pump(&mut self) {
        for _ in 0..8 {
            let loads = self.app.take_loads();
            if loads.is_empty() {
                return;
            }
            for l in loads {
                if !self.app.wants_load(l.slot, &l.file) {
                    continue;
                }
                let root = self.app.root().unwrap().to_path_buf();
                let path = l.file.split('/').fold(root.clone(), |p, part| p.join(part));
                let pcm = match l.raw {
                    Some((channels, rate)) => Pcm::map(&path, channels, rate),
                    None => Pcm::load(&path, &crate::files::cache::cache_dir(&root)),
                };
                match pcm {
                    Ok(pcm) => {
                        self.deck.player().set_source(l.slot, Some(pcm));
                        self.app.slot_loaded(l.slot, &l.file, &mut self.deck);
                    }
                    Err(_) => self.app.slot_failed(l.slot, &l.file, &mut self.deck),
                }
            }
        }
    }

    /// The files another process changed, taken in, and the audio they asked for read.
    pub fn poll(&mut self) -> Vec<&'static str> {
        let changed = self.app.poll_files(&mut self.deck);
        self.pump();
        changed
    }

    /// `renderWork.values.forEach { $0.cancel() }`: no engine run in a test.
    pub fn cancel_renders(&mut self) {
        self.app.scheduled_renders.clear();
        self.app.engine_requests.clear();
        self.app.rendering_mark_id = None;
    }

    /// `renderWork.isEmpty`.
    pub fn no_render(&self) -> bool {
        self.app.scheduled_renders.is_empty() && self.app.rendering_mark_id.is_none()
    }

    pub fn looping(&self) -> bool {
        self.deck.looping()
    }

    pub fn select(&mut self, id: Option<&str>) {
        self.app.select_mark(id, &mut self.deck);
        self.pump();
    }
}

/// Approximately equal (XCTAssertEqual with accuracy).
#[track_caller]
pub(crate) fn close(a: f64, b: f64, accuracy: f64) {
    assert!((a - b).abs() <= accuracy, "{a} is not within {accuracy} of {b}");
}
