//! The C ABI, called the way the WinUI app calls it: through the `extern "C"` functions, with C strings and
//! raw pointers, on a made-up project. No audio device is needed (the handle is made with a headless
//! output, which the test drives a buffer at a time), so this runs on a CI machine.
//!
//! One walk through a session: make a handle, open a project, load a fix, play, seek, switch, loop, read the
//! snapshot as a UI does at 60 Hz, copy peaks and spectrogram tiles (RGBA and BGRA), see the error codes,
//! get file and engine events, close.
//!
//! And once more across a real library boundary: the built `libaftertake_core` is opened with `dlopen` and
//! the same functions are found by name and called (Unix; on Windows the export table is checked by
//! `scripts/check-core-exports.py` in CI).

use std::ffi::{c_char, CStr, CString};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use aftertake_core::audio::pcm::wav;
use aftertake_core::ffi::*;

struct TempDir(PathBuf);

/// Tests run at the same time, and two can start within one tick of the clock (a microsecond on macOS): the count keeps
/// their folders apart, so none removes another's when it ends.
static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

impl TempDir {
    fn new(label: &str) -> TempDir {
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let count = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("aftertake-ffi-{label}-{}-{stamp}-{count}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        TempDir(dir)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A string the library returned, copied and given back.
fn owned(text: *mut c_char) -> Option<String> {
    if text.is_null() {
        return None;
    }
    // SAFETY: a NUL-terminated string this library just returned; freed once, here
    let copy = unsafe { CStr::from_ptr(text) }.to_str().expect("UTF-8").to_string();
    unsafe { aftertake_core_free_string(text) };
    Some(copy)
}

fn command(handle: *mut AfterTakeCoreHandle, cmd: Value) -> Value {
    let text = CString::new(cmd.to_string()).unwrap();
    // SAFETY: a live handle and a NUL-terminated string
    let reply = owned(unsafe { aftertake_core_command(handle, text.as_ptr()) }).expect("a reply");
    serde_json::from_str(&reply).expect("the reply is JSON")
}

/// A command that must go well.
fn ok(handle: *mut AfterTakeCoreHandle, cmd: Value) -> Value {
    let reply = command(handle, cmd.clone());
    assert_eq!(reply["ok"], true, "{cmd} -> {reply}");
    reply
}

/// A command that must be refused, with this code.
fn refused(handle: *mut AfterTakeCoreHandle, cmd: Value, code: &str) {
    let reply = command(handle, cmd.clone());
    assert_eq!(reply["ok"], false, "{cmd} -> {reply}");
    assert_eq!(reply["error"]["code"], code, "{cmd} -> {reply}");
    assert!(!reply["error"]["message"].as_str().unwrap().is_empty());
}

fn snapshot(handle: *mut AfterTakeCoreHandle) -> AfterTakeTransportSnapshot {
    let mut s = AfterTakeTransportSnapshot::default();
    // SAFETY: a live handle and a writable struct
    assert_eq!(unsafe { aftertake_core_transport_snapshot(handle, &mut s) }, 0);
    s
}

fn events(handle: *mut AfterTakeCoreHandle) -> Vec<Value> {
    // SAFETY: a live handle
    let text = owned(unsafe { aftertake_core_poll_events(handle) }).expect("an array");
    serde_json::from_str(&text).expect("the events are JSON")
}

fn last_error_code() -> Option<String> {
    owned(aftertake_core_last_error()).map(|text| serde_json::from_str::<Value>(&text).unwrap()["code"].as_str().unwrap().to_string())
}

fn python() -> Option<PathBuf> {
    if let Some(named) = std::env::var_os("AFTERTAKE_TEST_PYTHON").filter(|p| !p.is_empty()) {
        return Some(named.into());
    }
    let names: [&str; 2] = if cfg!(windows) { ["python", "python3"] } else { ["python3", "python"] };
    names.into_iter().find(|name| Command::new(name).args(["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"]).output().is_ok_and(|out| out.status.success())).map(PathBuf::from)
}

fn engine_python() -> Option<PathBuf> {
    let rel = if cfg!(windows) {
        "../../engine/.venv/Scripts/python.exe"
    } else {
        "../../engine/.venv/bin/python"
    };
    let venv_py = Path::new(env!("CARGO_MANIFEST_DIR")).join(rel);
    venv_py.is_file().then_some(venv_py)
}

/// A project as the engine's `import` leaves it: project.json, the song, and one fixed version.
/// The song is two seconds of a 440 Hz tone at 0.5; the fix is the same tone at half the level.
fn make_project(root: &Path) {
    let tone: Vec<f32> = (0..96000).flat_map(|i| [0.5 * (i as f32 * 2.0 * std::f32::consts::PI * 440.0 / 48000.0).sin(); 2]).collect();
    std::fs::create_dir_all(root.join("candidates")).unwrap();
    wav::write_i16(&root.join("audio.wav"), 2, 48000, &tone).unwrap();
    wav::write_f32(&root.join("candidates").join("c1.wav"), 2, 48000, &tone.iter().map(|v| v * 0.5).collect::<Vec<_>>()).unwrap();
    let meta = json!({"schema_version": 1, "title": "가상의 노래", "slug": "가상의-노래", "audio": "audio.wav", "sample_rate": 48000, "channels": 2, "duration": 2.0});
    std::fs::write(root.join("project.json"), serde_json::to_vec(&meta).unwrap()).unwrap();
    std::fs::write(root.join("marks.json"), br#"{"schema_version":1,"marks":[]}"#).unwrap();
}

#[test]
fn master_guards_and_completion_through_the_c_abi() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("master");
    // Deliberately different from the slug: a bare slug cannot find this project.
    let root = dir.0.join("different directory");
    make_project(&root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: a valid config string and one destroy at the end of this test.
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    let master = json!({"type":"StartMaster"});
    refused(handle, master.clone(), "no_project");
    ok(handle, json!({"type":"OpenProject","dir":root}));
    let mark = ok(handle, json!({"type":"MarkRange","start":0.1,"end":0.6}));
    ok(handle, json!({"type":"EasyFix","mark":mark["mark_id"],"sound":"hiss"}));
    refused(handle, master.clone(), "invalid_argument");
    assert!(until_done(handle, 30).iter().any(|e| e["app"] == "render"));
    for _ in 0..2 {
        let started = ok(handle, master.clone());
        refused(handle, master.clone(), "invalid_argument");
        let seen = until_done(handle, 30);
        assert!(seen.iter().any(|e| e["app"] == "master" && e["job"] == started["job"] && e["ok"] == true), "{seen:?}");
        assert!(root.join("master-fake.wav").is_file());
    }
    std::fs::write(root.join("marks.json"), "{").unwrap();
    refused(handle, master, "invalid_argument");
    assert_eq!(std::fs::read_to_string(root.join("marks.json")).unwrap(), "{");
    unsafe { aftertake_core_destroy(handle) };
}

#[test]
fn write_json_denies_engine_files_and_both_search_files_are_watched() {
    let dir = TempDir::new("write-json");
    make_project(&dir.0);
    let config = CString::new(r#"{"output":"headless","poll_ms":1}"#).unwrap();
    // SAFETY: a valid config string and one destroy at the end of this test.
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(handle, json!({"type":"OpenProject","dir":dir.0}));
    for name in ["project.json", "stems.json", "candidates.json", "sub/app.json", "../marks.json", "audio.wav"] {
        refused(handle, json!({"type":"WriteJson","name":name,"value":{}}), "invalid_argument");
    }
    for name in ["suggestions.json", "donors.json"] {
        std::fs::write(dir.0.join(name), "{}").unwrap();
    }
    let seen = wait_for(handle, 5, |e| e["type"] == "files_changed");
    assert_eq!(seen[0]["files"], json!(["suggestions.json", "donors.json"]));
    unsafe { aftertake_core_destroy(handle) };
}

#[test]
fn a_session_through_the_c_abi() {
    assert_eq!(aftertake_core_abi_version(), ABI_VERSION);
    assert_eq!(aftertake_core_transport_snapshot_size() as usize, std::mem::size_of::<AfterTakeTransportSnapshot>());

    // a handle that cannot be made says why
    let mut why: *mut c_char = std::ptr::null_mut();
    let bad = CString::new(r#"{"output":"speakers"}"#).unwrap();
    // SAFETY: a NUL-terminated string and a writable pointer
    let none = unsafe { aftertake_core_create(bad.as_ptr(), &mut why) };
    assert!(none.is_null());
    let said: Value = serde_json::from_str(&owned(why).expect("an error")).unwrap();
    assert_eq!(said["code"], "invalid_argument");
    assert_eq!(last_error_code().as_deref(), Some("invalid_argument"));

    let dir = TempDir::new("session");
    let root = dir.0.join("가상의-노래"); // a path that is not ASCII, as a Korean user's is
    make_project(&root);
    let py = python();
    let mut config = json!({"output": "headless", "poll_ms": 1, "lang": "ko"});
    if let Some(py) = &py {
        config["engine_program"] = json!(py.to_string_lossy());
        config["engine_args"] = json!([Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("helpers").join("fake_engine.py").to_string_lossy()]);
    }
    let config = CString::new(config.to_string()).unwrap();
    let mut why: *mut c_char = std::ptr::null_mut();
    // SAFETY: as above
    let handle = unsafe { aftertake_core_create(config.as_ptr(), &mut why) };
    assert!(!handle.is_null() && why.is_null());

    // before a project is open
    refused(handle, json!({"type": "Play"}), "no_project");
    let s = snapshot(handle);
    assert_eq!((s.project_open, s.playing, s.duration), (0, 0, 0.0));
    assert_eq!(ok(handle, json!({"type": "GetState"}))["project"], Value::Null);

    // what is not a command
    let garbage = CString::new("{not json").unwrap();
    // SAFETY: a live handle and a NUL-terminated string
    let reply: Value = serde_json::from_str(&owned(unsafe { aftertake_core_command(handle, garbage.as_ptr()) }).unwrap()).unwrap();
    assert_eq!(reply["error"]["code"], "invalid_argument");
    refused(handle, json!({"type": "Fly"}), "invalid_argument");
    refused(handle, json!({"type": "Seek"}), "invalid_argument");
    // SAFETY: null arguments are answered, not followed
    let reply: Value = serde_json::from_str(&owned(unsafe { aftertake_core_command(handle, std::ptr::null()) }).unwrap()).unwrap();
    assert_eq!(reply["error"]["code"], "invalid_argument");
    let reply: Value = serde_json::from_str(&owned(unsafe { aftertake_core_command(std::ptr::null_mut(), garbage.as_ptr()) }).unwrap()).unwrap();
    assert_eq!(reply["error"]["code"], "invalid_argument");
    assert_eq!(unsafe { aftertake_core_transport_snapshot(handle, std::ptr::null_mut()) }, -1);
    assert_eq!(last_error_code().as_deref(), Some("invalid_argument"));

    // a folder that is not a project
    refused(handle, json!({"type": "OpenProject", "dir": dir.0.join("nowhere").to_string_lossy()}), "io");

    // the project
    let opened = ok(handle, json!({"type": "OpenProject", "dir": root.to_string_lossy()}));
    assert_eq!(opened["frames"], 96000);
    assert_eq!(opened["project"]["title"], "가상의 노래");
    assert_eq!(opened["project"]["sample_rate"], 48000);
    let s = snapshot(handle);
    assert_eq!((s.project_open, s.playing, s.loaded_slots_mask, s.sample_rate, s.active_slot), (1, 0, 0b1, 48000, 0));
    assert_eq!((s.time, s.duration, s.speed), (0.0, 2.0, 1.0));
    assert!(root.join(".cache").is_dir(), "the song was copied before it was mapped");

    // a fixed version into slot 1; what cannot be loaded says so
    let loaded = ok(handle, json!({"type": "LoadAudioSlot", "slot": 1, "path": "candidates/c1.wav"}));
    assert_eq!((loaded["frames"].as_u64(), loaded["channels"].as_u64()), (Some(96000), Some(2)));
    refused(handle, json!({"type": "LoadAudioSlot", "slot": 99, "path": "candidates/c1.wav"}), "invalid_argument");
    refused(handle, json!({"type": "LoadAudioSlot", "slot": 2, "path": "../outside.wav"}), "invalid_name");
    refused(handle, json!({"type": "LoadAudioSlot", "slot": 2, "path": "candidates/missing.wav"}), "io");
    // a file that is not audio: ffmpeg says so, or there is no ffmpeg to ask; `invalid_audio` either way
    refused(handle, json!({"type": "LoadAudioSlot", "slot": 2, "path": "project.json"}), "invalid_audio");
    assert_eq!(snapshot(handle).loaded_slots_mask, 0b11);
    // loudness match is on: the half-level fix is brought up to the original (+6 dB)
    let gains = ok(handle, json!({"type": "SetLoudnessMatch", "on": true}));
    assert!((gains["gains"][1].as_f64().unwrap() - 2.0).abs() < 0.01, "{gains}");

    // play, and read the transport as a UI does: 60 times a second, 800 frames of audio between two reads
    let played = ok(handle, json!({"type": "Play"}));
    assert_eq!((played["playing"].as_bool(), &played["output_error"]), (Some(true), &Value::Null));
    let mut last = snapshot(handle);
    assert_eq!(last.playing, 1);
    let mut loudest = 0.0f64;
    for frame in 1..=30 {
        let pumped = ok(handle, json!({"type": "Pump", "frames": 800}));
        assert!(pumped["peak"].as_f64().unwrap() <= 0.51);
        let now = snapshot(handle);
        assert_eq!(now.snapshot_seq, last.snapshot_seq + 1);
        assert!((now.time - frame as f64 * 800.0 / 48000.0).abs() < 1e-9, "frame {frame}: {}", now.time);
        assert_eq!((now.playing, now.project_open, now.active_slot, now.hearing_removed), (1, 1, 0, 0));
        loudest = loudest.max(now.level_l.max(now.level_r));
        last = now;
    }
    // the meter: a 0.5 tone is -6 dBFS, 42 of 48 dB up the scale
    assert!((loudest - 42.0 / 48.0).abs() < 0.01, "{loudest}");
    assert_eq!(last.output_latency, 0.0);

    // seek, then switch to the fix and to what it took out
    let sought = ok(handle, json!({"type": "Seek", "time": 1.0}));
    assert_eq!(sought["time"], 1.0);
    ok(handle, json!({"type": "Pump", "frames": 480}));
    assert!((snapshot(handle).time - 1.01).abs() < 1e-9);
    let switched = ok(handle, json!({"type": "SetActive", "slot": 1}));
    assert_eq!((switched["switched"].as_bool(), switched["active_slot"].as_u64()), (Some(true), Some(1)));
    let heard = ok(handle, json!({"type": "Pump", "frames": 4800}));
    assert!((heard["peak"].as_f64().unwrap() - 0.5).abs() < 0.01, "the fix at the original's level: {heard}");
    let difference = ok(handle, json!({"type": "SetActive", "slot": 1, "difference": true}));
    assert_eq!(difference["hearing_removed"], true);
    ok(handle, json!({"type": "Pump", "frames": 2400}));
    let heard = ok(handle, json!({"type": "Pump", "frames": 2400}));
    assert!((heard["peak"].as_f64().unwrap() - 0.25).abs() < 0.01, "original minus fix, at its natural level: {heard}");
    let s = snapshot(handle);
    assert_eq!((s.active_slot, s.hearing_removed), (1, 1));
    assert!((s.level_l - (48.0 + 20.0 * 0.25f64.log10()) / 48.0).abs() < 0.01, "the meter reads the difference: {}", s.level_l);
    let none = ok(handle, json!({"type": "SetActive", "slot": 5}));
    assert_eq!(none["switched"], false);
    refused(handle, json!({"type": "SetActive", "slot": 40}), "invalid_argument");
    ok(handle, json!({"type": "SetActive", "slot": 0}));

    // a loop: playback goes there and stays inside it
    let looped = ok(handle, json!({"type": "SetLoop", "range": [0.5, 0.75]}));
    assert_eq!((looped["looping"].as_bool(), &looped["loop"]), (Some(true), &json!([0.5, 0.75])));
    for _ in 0..40 {
        ok(handle, json!({"type": "Pump", "frames": 1200}));
        let s = snapshot(handle);
        assert!(s.looping == 1 && s.time >= 0.5 && s.time < 0.75, "{}", s.time);
        assert_eq!((s.loop_start, s.loop_end), (0.5, 0.75));
    }
    // a move outside it ends it, as in the Mac app
    let moved = ok(handle, json!({"type": "Seek", "time": 1.5}));
    assert_eq!(moved["looping"], false);
    assert_eq!(snapshot(handle).looping, 0);
    refused(handle, json!({"type": "SetLoop", "range": [2.0, 1.0]}), "invalid_argument");

    // speed, a band alone, stems, the meter by hand, the playhead offset
    assert_eq!(ok(handle, json!({"type": "SetSpeed", "rate": 0.5}))["speed"], 0.5);
    assert_eq!(snapshot(handle).speed, 0.5);
    assert_eq!(ok(handle, json!({"type": "SetSpeed", "rate": 9.0}))["speed"], 1.0);
    let band = ok(handle, json!({"type": "SetBandSolo", "band": [2000.0, 4000.0]}));
    assert!((band["band"][0].as_f64().unwrap() - 2000.0).abs() < 0.5);
    ok(handle, json!({"type": "Pump", "frames": 9600}));
    let filtered = ok(handle, json!({"type": "Pump", "frames": 2400}));
    assert!(filtered["peak"].as_f64().unwrap() < 0.02, "440 Hz is outside 2 to 4 kHz: {filtered}");
    assert_eq!(ok(handle, json!({"type": "SetBandSolo"}))["band"], Value::Null);
    refused(handle, json!({"type": "SetBandSolo", "band": [0.0, 100.0]}), "invalid_argument");
    ok(handle, json!({"type": "SetStemMix", "solo": [], "mute": []}));
    refused(handle, json!({"type": "SetStemMix", "solo": [14]}), "invalid_argument");
    let levels = ok(handle, json!({"type": "LevelsAt", "time": 0.25}));
    assert!((levels["levels"][0].as_f64().unwrap() - 42.0 / 48.0).abs() < 0.01);
    assert_eq!(ok(handle, json!({"type": "SetPlayheadOffset", "ms": 120}))["playhead_offset_ms"], 120);
    assert!((snapshot(handle).output_latency - 0.12).abs() < 1e-9);
    ok(handle, json!({"type": "SetPlayheadOffset", "ms": 0}));

    // the device goes away and another takes its place: playing goes on at the new rate
    let changed = ok(handle, json!({"type": "SimulateDeviceChange", "sample_rate": 44100.0, "channels": 2}));
    assert_eq!(changed["device_changes"], 1);
    assert_eq!(snapshot(handle).device_changes, 1);
    assert!(ok(handle, json!({"type": "Pump", "frames": 4410}))["peak"].as_f64().unwrap() > 0.4);

    // pause, and the song's own end
    let paused = ok(handle, json!({"type": "Pause"}));
    assert_eq!(paused["playing"], false);
    assert_eq!(snapshot(handle).playing, 0);
    ok(handle, json!({"type": "Seek", "time": 1.99}));
    ok(handle, json!({"type": "Play"}));
    let _ = events(handle);
    ok(handle, json!({"type": "Pump", "frames": 4410}));
    assert_eq!(snapshot(handle).playing, 0, "it stopped at the end");
    let said = events(handle);
    assert!(said.iter().any(|e| e["type"] == "playing_changed" && e["playing"] == false), "{said:?}");
    assert_eq!(ok(handle, json!({"type": "GoToStart"}))["time"], 0.0);

    // peaks
    // SAFETY (the copies below): a live handle, and buffers as long as the counts say
    let mut mins = vec![9.0f32; 100];
    let mut maxs = vec![9.0f32; 100];
    assert_eq!(unsafe { aftertake_core_copy_peaks(handle, 0, 0, 100, mins.as_mut_ptr(), maxs.as_mut_ptr()) }, -1, "not computed yet");
    assert_eq!(last_error_code().as_deref(), Some("invalid_argument"));
    let peaks = ok(handle, json!({"type": "ComputePeaks", "slot": 0}));
    assert_eq!((peaks["blocks"].as_u64(), peaks["block_size"].as_u64(), peaks["frames"].as_u64()), (Some(1500), Some(64), Some(96000)));
    assert_eq!(unsafe { aftertake_core_copy_peaks(handle, 0, 0, 100, mins.as_mut_ptr(), maxs.as_mut_ptr()) }, 100);
    assert_eq!(last_error_code(), None, "a call that went well leaves no error");
    // a block is 64 frames (63 steps) of a 109-frame period: at worst it sits around a trough, and still
    // reaches 0.5·cos(76°) = 0.12 on the other side
    assert!(maxs.iter().all(|v| *v > 0.1 && *v <= 0.5001) && mins.iter().all(|v| *v < -0.1 && *v >= -0.5001), "a 440 Hz tone at 0.5: {:?} {:?}", &mins[..4], &maxs[..4]);
    assert!(maxs.iter().any(|v| *v > 0.49) && mins.iter().any(|v| *v < -0.49));
    assert_eq!(unsafe { aftertake_core_copy_peaks(handle, 0, 1450, 100, mins.as_mut_ptr(), maxs.as_mut_ptr()) }, 50, "fewer at the end");
    assert_eq!(unsafe { aftertake_core_copy_peaks(handle, 0, 5000, 100, std::ptr::null_mut(), std::ptr::null_mut()) }, 0);
    refused(handle, json!({"type": "ComputePeaks", "slot": 7}), "invalid_argument");

    // the spectrogram, as RGBA and as BGRA (what a Win2D CanvasBitmap takes)
    let (mut width, mut height) = (0u32, 0u32);
    assert_eq!(unsafe { aftertake_core_copy_spectrogram_tile(handle, 0, 0, PIXEL_BGRA8, 1, std::ptr::null_mut(), 0, &mut width, &mut height) }, -1, "not computed yet");
    let sp = ok(handle, json!({"type": "ComputeSpectrogram", "slot": 0}));
    // 2048-frame windows every 256 frames, none hanging over the end: (96000 - 2048) / 256 + 1 columns
    assert_eq!((sp["tiles"].as_u64(), sp["rows"].as_u64(), sp["columns"].as_u64()), (Some(1), Some(256), Some(368)));
    let bytes = unsafe { aftertake_core_copy_spectrogram_tile(handle, 0, 0, PIXEL_BGRA8, 1, std::ptr::null_mut(), 0, &mut width, &mut height) };
    assert_eq!((width, height, bytes), (368, 256, 368 * 256 * 4));
    let mut bgra = vec![0u8; bytes as usize];
    let mut rgba = vec![0u8; bytes as usize];
    assert_eq!(unsafe { aftertake_core_copy_spectrogram_tile(handle, 0, 0, PIXEL_BGRA8, 1, bgra.as_mut_ptr(), bgra.len(), &mut width, &mut height) }, bytes);
    assert_eq!(unsafe { aftertake_core_copy_spectrogram_tile(handle, 0, 0, PIXEL_RGBA8, 1, rgba.as_mut_ptr(), rgba.len(), std::ptr::null_mut(), std::ptr::null_mut()) }, bytes);
    assert!(bgra.chunks(4).zip(rgba.chunks(4)).all(|(b, r)| b[0] == r[2] && b[1] == r[1] && b[2] == r[0] && b[3] == 255 && r[3] == 255), "the same picture with red and blue changed over, opaque");
    assert!(bgra.chunks(4).any(|p| p[0] != p[2]), "and it has colour in it");
    // a buffer too short is left alone
    let mut short = vec![7u8; 16];
    assert_eq!(unsafe { aftertake_core_copy_spectrogram_tile(handle, 0, 0, PIXEL_BGRA8, 0, short.as_mut_ptr(), short.len(), &mut width, &mut height) }, bytes);
    assert!(short.iter().all(|b| *b == 7));
    // the light ramp is another picture; a tile or a format that does not exist is an error
    let mut light = vec![0u8; bytes as usize];
    assert_eq!(unsafe { aftertake_core_copy_spectrogram_tile(handle, 0, 0, PIXEL_BGRA8, 0, light.as_mut_ptr(), light.len(), &mut width, &mut height) }, bytes);
    assert_ne!(light, bgra);
    assert_eq!(unsafe { aftertake_core_copy_spectrogram_tile(handle, 0, 3, PIXEL_BGRA8, 1, std::ptr::null_mut(), 0, &mut width, &mut height) }, -1);
    assert_eq!(unsafe { aftertake_core_copy_spectrogram_tile(handle, 0, 0, 5, 1, std::ptr::null_mut(), 0, &mut width, &mut height) }, -1);
    assert_eq!(last_error_code().as_deref(), Some("invalid_argument"));
    // new audio in the slot: what was computed for the old audio is not handed out for it
    ok(handle, json!({"type": "LoadAudioSlot", "slot": 0, "path": "candidates/c1.wav"}));
    assert_eq!(unsafe { aftertake_core_copy_peaks(handle, 0, 0, 100, mins.as_mut_ptr(), maxs.as_mut_ptr()) }, -1);

    // project files: read, write (not reported back to the writer), and a change by someone else (reported)
    let marks = ok(handle, json!({"type": "ReadJson", "name": "marks.json"}));
    assert_eq!(marks["value"]["schema_version"], 1);
    assert_eq!(ok(handle, json!({"type": "ReadJson", "name": "lyrics.json"}))["value"], Value::Null);
    refused(handle, json!({"type": "ReadJson", "name": "../secret.json"}), "invalid_name");
    let _ = events(handle);
    ok(handle, json!({"type": "WriteJson", "name": "app.json", "value": {"schema_version": 1, "archived": []}}));
    assert!(root.join("app.json").is_file());
    std::thread::sleep(Duration::from_millis(20));
    assert!(!events(handle).iter().any(|e| e["type"] == "files_changed"), "its own write is not news to it");
    std::fs::write(root.join("candidates.json"), br#"{"schema_version":1,"candidates":[]}"#).unwrap(); // the engine
    let began = Instant::now();
    let mut seen = Vec::new();
    while seen.is_empty() && began.elapsed() < Duration::from_secs(5) {
        std::thread::sleep(Duration::from_millis(10));
        seen = events(handle).into_iter().filter(|e| e["type"] == "files_changed").collect();
    }
    assert_eq!(seen.len(), 1, "{seen:?}");
    assert_eq!(seen[0]["files"], json!(["candidates.json"]));
    // a file written by a newer app is not written over
    std::fs::write(root.join("session.json"), br#"{"schema_version":99}"#).unwrap();
    refused(handle, json!({"type": "WriteJson", "name": "session.json", "value": {"schema_version": 1}}), "unsupported_schema_version");

    // the engine: lines as they come, then the end; a failure with what it said
    if py.is_some() {
        let job = ok(handle, json!({"type": "RunEngine", "args": ["progress"]}))["job"].as_u64().unwrap();
        let failing = ok(handle, json!({"type": "RunEngine", "args": ["fail"]}))["job"].as_u64().unwrap();
        assert_ne!(job, failing);
        let began = Instant::now();
        let (mut lines, mut done) = (Vec::new(), Vec::new());
        while done.len() < 2 && began.elapsed() < Duration::from_secs(60) {
            std::thread::sleep(Duration::from_millis(10));
            for e in events(handle) {
                match e["type"].as_str() {
                    Some("engine_progress") if e["job"] == job => lines.push(e["line"].as_str().unwrap().to_string()),
                    Some("engine_done") => done.push(e),
                    _ => {}
                }
            }
        }
        assert_eq!(lines.last().map(String::as_str), Some("다 됐어요 ✓ 日本語 中文"));
        let finished = done.iter().find(|e| e["job"] == job).expect("the job's end");
        assert_eq!(finished["ok"], true);
        assert!(finished["stdout"].as_str().unwrap().contains("내보냄: /p/가상의-노래/master.wav"));
        let failed = done.iter().find(|e| e["job"] == failing).expect("the failing job's end");
        assert_eq!((failed["ok"].as_bool(), failed["error"]["code"].as_str()), (Some(false), Some("engine_failed")));
        assert!(failed["error"]["message"].as_str().unwrap().contains("곡을 찾지 못했어요"));
        assert_eq!(ok(handle, json!({"type": "CancelEngine", "job": 999}))["cancelled"], false);
        refused(handle, json!({"type": "RunEngine", "args": []}), "invalid_argument");
    } else {
        eprintln!("no Python 3.9+ on PATH: the engine part of the C ABI walk was not run");
        assert!(std::env::var_os("AFTERTAKE_REQUIRE_ENGINE").is_none(), "AFTERTAKE_REQUIRE_ENGINE is set, and there is no Python to stand in for the engine");
    }

    // the end
    ok(handle, json!({"type": "CloseProject"}));
    assert_eq!(snapshot(handle).project_open, 0);
    refused(handle, json!({"type": "Seek", "time": 0.5}), "no_project");
    // SAFETY: the handle is ended once; null is fine for both
    unsafe {
        aftertake_core_destroy(handle);
        aftertake_core_destroy(std::ptr::null_mut());
        aftertake_core_free_string(std::ptr::null_mut());
    }
}

#[test]
fn an_engine_command_still_running_is_stopped_when_the_handle_ends() {
    let Some(py) = python() else {
        eprintln!("no Python 3.9+ on PATH: not run");
        return;
    };
    let dir = TempDir::new("stop");
    let mark = dir.0.join("alive.txt");
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("helpers").join("fake_engine.py");
    let config = CString::new(json!({"output": "headless", "engine_program": py.to_string_lossy(), "engine_args": [script.to_string_lossy()]}).to_string()).unwrap();
    // SAFETY: a NUL-terminated string; no error wanted
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    assert!(!handle.is_null());
    // the fake engine starts a helper of its own that keeps writing to the file, then waits for ever
    let job = ok(handle, json!({"type": "RunEngine", "args": ["sleep", mark.to_string_lossy()]}))["job"].as_u64().unwrap();
    let began = Instant::now();
    while !mark.exists() && began.elapsed() < Duration::from_secs(30) {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(mark.exists(), "the engine's own helper is running");
    assert_eq!(ok(handle, json!({"type": "CancelEngine", "job": job}))["cancelled"], true);
    let began = Instant::now();
    let mut end = None;
    while end.is_none() && began.elapsed() < Duration::from_secs(30) {
        std::thread::sleep(Duration::from_millis(20));
        end = events(handle).into_iter().find(|e| e["type"] == "engine_done");
    }
    let end = end.expect("the job ended");
    assert_eq!((end["ok"].as_bool(), end["error"]["code"].as_str()), (Some(false), Some("engine_cancelled")));
    // and another, left running: ending the handle stops it and waits for it
    let second = dir.0.join("alive-2.txt");
    ok(handle, json!({"type": "RunEngine", "args": ["sleep", second.to_string_lossy()]}));
    let began = Instant::now();
    while !second.exists() && began.elapsed() < Duration::from_secs(30) {
        std::thread::sleep(Duration::from_millis(20));
    }
    // SAFETY: ended once
    unsafe { aftertake_core_destroy(handle) };
    // nothing of the tree writes any more
    std::thread::sleep(Duration::from_millis(600));
    let size = |p: &Path| std::fs::metadata(p).map(|m| m.len()).unwrap_or(0);
    let (a, b) = (size(&mark), size(&second));
    std::thread::sleep(Duration::from_millis(600));
    assert_eq!((size(&mark), size(&second)), (a, b), "the engine's helpers were stopped with it");
}

/// Waits for the events that `pick` keeps, polling as a UI does.
fn wait_for(handle: *mut AfterTakeCoreHandle, seconds: u64, pick: impl Fn(&Value) -> bool) -> Vec<Value> {
    let began = Instant::now();
    let mut seen = Vec::new();
    while seen.is_empty() && began.elapsed() < Duration::from_secs(seconds) {
        std::thread::sleep(Duration::from_millis(10));
        seen = events(handle).into_iter().filter(|e| pick(e)).collect();
    }
    seen
}

/// The song screen's commands (`ffi::song`) on the same handle: a marker opened reads its fix before the
/// reply, the number keys and ` switch what is heard, a marker dragged and taken back, the folds, the
/// release checklist; its own writes are no events, another process's files are taken in, and the engine's
/// 곡 점검 comes back into the screen.
#[test]
fn the_song_screen_through_the_c_abi() {
    let dir = TempDir::new("song");
    let root = dir.0.join("가상의-노래");
    make_project(&root);
    std::fs::write(root.join("marks.json"), r#"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.4,"kind":"noise","note":"칙","amount":"normal","keep":["melody","timing"],"status":"open","created":"","updated":""}]}"#).unwrap();
    let fix = |id: &str, mark: &str| format!(r#"{{"id":"{id}","slot":1,"label":"칙 줄임","file":"candidates/c1.wav","mark_id":"{mark}","created":"2026-12-14T10:00:00.000+09:00"}}"#);
    std::fs::write(root.join("candidates.json"), format!(r#"{{"schema_version":1,"candidates":[{}]}}"#, fix("c1", "m1"))).unwrap();
    let py = python();
    let mut config = json!({"output": "headless", "poll_ms": 1, "lang": "ko"});
    if let Some(py) = &py {
        config["engine_program"] = json!(py.to_string_lossy());
        config["engine_args"] = json!([Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("helpers").join("fake_engine.py").to_string_lossy()]);
    }
    let config = CString::new(config.to_string()).unwrap();
    // SAFETY: a NUL-terminated string; no error wanted
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    assert!(!handle.is_null());
    refused(handle, json!({"type": "GetAppState"}), "no_project");
    refused(handle, json!({"type": "SelectMark", "mark": "m1"}), "invalid_argument"); // its field is `id`
    refused(handle, json!({"type": "Choose", "candidate": 3}), "invalid_argument");
    ok(handle, json!({"type": "OpenProject", "dir": root.to_string_lossy()}));

    let state = ok(handle, json!({"type": "GetAppState"}));
    assert_eq!(state["open"], true);
    assert_eq!(state["marks"].as_array().unwrap().len(), 1);
    assert_eq!(state["status"]["key"], "%@ 열림");
    assert!(state["note_keys"].as_array().unwrap().len() > 10);

    // opening a marker reads its fix into key 1 before the reply
    assert_eq!(ok(handle, json!({"type": "SelectMark", "id": "m1"}))["mark_id"], "m1");
    assert_ne!(snapshot(handle).loaded_slots_mask & (1 << 1), 0);
    assert_eq!(ok(handle, json!({"type": "PressDigit", "digit": 1}))["active_slot"], 1);
    assert_eq!(snapshot(handle).active_slot, 1);
    assert_eq!(ok(handle, json!({"type": "ToggleAB"}))["active_slot"], 0);
    refused(handle, json!({"type": "PressDigit", "digit": 12}), "invalid_argument");
    let state = ok(handle, json!({"type": "GetAppState"}));
    assert_eq!(state["open_mark"]["id"], "m1");
    assert_eq!(state["audio"]["fixed_slot"], 1);

    // the easy side: a stretch dragged becomes a marker; deleted, Ctrl+Z brings it back (as on the Mac,
    // adding one is no undo step)
    ok(handle, json!({"type": "SetSongEasy", "on": true}));
    let added = ok(handle, json!({"type": "MarkRange", "start": 1.0, "end": 1.3}))["mark_id"].as_str().unwrap().to_string();
    let marks = |h| ok(h, json!({"type": "GetAppState"}))["marks"].as_array().unwrap().iter().map(|m| m["id"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert_eq!(marks(handle), ["m1".to_string(), added.clone()]);
    assert_eq!(ok(handle, json!({"type": "DeleteMark", "id": added}))["deleted"]["number"], 2);
    assert_eq!(marks(handle), ["m1"]);
    assert_eq!(ok(handle, json!({"type": "Undo"}))["done"], true);
    assert_eq!(marks(handle), ["m1".to_string(), added.clone()]);
    ok(handle, json!({"type": "Redo"}));
    assert_eq!(marks(handle), ["m1"]);
    ok(handle, json!({"type": "Undo"}));
    ok(handle, json!({"type": "SetEasyLevel", "mark": added, "level": "hard"}));
    let state = ok(handle, json!({"type": "GetAppState"}));
    assert_eq!(state["marks"][1]["amount"], "hard");
    // a new strength makes the fixed version again: a render, which the stand-in fails. Its end is waited for
    // here: on Windows a Python process starts slower than the steps below take, and the render's
    // engine_done would come after 곡 점검 has started and be read as the checkup's.
    if py.is_some() {
        let done = wait_for(handle, 60, |e| e["type"] == "engine_done");
        assert_eq!(done.len(), 1, "{done:?}");
        assert_eq!((done[0]["ok"].as_bool(), done[0]["app"].as_str(), done[0]["mark_id"].as_str()), (Some(false), Some("render"), Some(added.as_str())));
        assert_eq!(ok(handle, json!({"type": "GetAppState"}))["rendering_mark"], Value::Null);
    }

    // the folds: one fix, nothing to fold
    ok(handle, json!({"type": "SelectMark", "id": "m1"}));
    ok(handle, json!({"type": "ToggleTakesFold"}));
    let folds = &ok(handle, json!({"type": "GetAppState"}))["folds"];
    assert_eq!((folds["can_fold_takes"].as_bool(), folds["takes_folded"].as_bool()), (Some(false), Some(false)));

    // the release checklist: six rows, each with its catalogue key
    let sheet = ok(handle, json!({"type": "ReleaseChecklist"}));
    refused(handle, json!({"type":"ReleaseChecklist", "slot":11}), "invalid_argument");
    let compared = ok(handle, json!({"type":"ReleaseChecklist", "similar_matches":32}));
    assert_ne!(sheet["rows"][5]["state"], compared["rows"][5]["state"]);
    let rows = sheet["rows"].as_array().unwrap();
    assert_eq!(rows.len(), 6);
    assert!(rows.iter().all(|r| r["title"]["key"].is_string() && r["state"].is_string()));

    // the screen's own writes (marks.json, session.json) are not news
    std::thread::sleep(Duration::from_millis(20));
    let own: Vec<Value> = events(handle).into_iter().filter(|e| e["type"] == "files_changed").collect();
    assert!(own.is_empty(), "{own:?}");
    // a fix another process made for the new marker comes into the screen with its event
    std::fs::write(root.join("candidates.json"), format!(r#"{{"schema_version":1,"candidates":[{},{}]}}"#, fix("c1", "m1"), fix("c2", &added))).unwrap();
    let seen = wait_for(handle, 5, |e| e["type"] == "files_changed");
    assert_eq!(seen.len(), 1, "{seen:?}");
    assert_eq!(seen[0]["files"], json!(["candidates.json"]));
    let state = ok(handle, json!({"type": "GetAppState"}));
    let m2 = state["marks"].as_array().unwrap().iter().find(|m| m["id"] == added.as_str()).unwrap().clone();
    assert_eq!((m2["state"].as_str(), m2["fixes"].as_u64()), (Some("fixes"), Some(1)), "{m2}");

    // 곡 점검 runs in the engine and its end comes back into the screen
    if py.is_some() {
        ok(handle, json!({"type": "RunCheckup"}));
        assert_eq!(ok(handle, json!({"type": "GetAppState"}))["checkup"]["running"], true);
        let done = wait_for(handle, 60, |e| e["type"] == "engine_done");
        assert_eq!(done.len(), 1, "{done:?}");
        assert_eq!((done[0]["ok"].as_bool(), done[0]["app"].as_str()), (Some(true), Some("checkup")));
        let checkup = &ok(handle, json!({"type": "GetAppState"}))["checkup"];
        assert_eq!((checkup["running"].as_bool(), checkup["found"].as_u64()), (Some(false), Some(1)));
        assert_eq!(checkup["findings"][0]["id"], "sibilance-0.5");
        let id = ok(handle, json!({"type": "AcceptFinding", "id": "sibilance-0.5"}))["mark_id"].as_str().unwrap().to_string();
        // its cards go to the engine's render (the stand-in does not know it: the render fails, and says so)
        let done = wait_for(handle, 60, |e| e["type"] == "engine_done");
        assert_eq!((done[0]["app"].as_str(), done[0]["mark_id"].as_str()), (Some("render"), Some(id.as_str())));
        assert_eq!(ok(handle, json!({"type": "GetAppState"}))["rendering_mark"], Value::Null);
    } else {
        assert!(std::env::var_os("AFTERTAKE_REQUIRE_ENGINE").is_none(), "AFTERTAKE_REQUIRE_ENGINE is set, and there is no Python to stand in for the engine");
    }

    // the same song opened again keeps its undo; closing saves it
    ok(handle, json!({"type": "SetKind", "id": "m1", "kind": "beat"}));
    ok(handle, json!({"type": "OpenProject", "dir": root.to_string_lossy()}));
    assert_eq!(ok(handle, json!({"type": "GetAppState"}))["undo"]["undo_name"], "마커 유형 변경");
    ok(handle, json!({"type": "CloseProject"}));
    let saved: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    assert!(saved["marks"].as_array().unwrap().iter().any(|m| m["id"] == added.as_str() && m["amount"] == "hard"));
    refused(handle, json!({"type": "Undo"}), "no_project");
    // SAFETY: ended once
    unsafe { aftertake_core_destroy(handle) };
}

/// Every event until the first engine_done (and it), polling as a UI does.
fn until_done(handle: *mut AfterTakeCoreHandle, seconds: u64) -> Vec<Value> {
    let began = Instant::now();
    let mut seen = Vec::new();
    while !seen.iter().any(|e: &Value| e["type"] == "engine_done") && began.elapsed() < Duration::from_secs(seconds) {
        std::thread::sleep(Duration::from_millis(10));
        seen.extend(events(handle));
    }
    seen
}

/// 로컬 스템 분리 and 이전 스템 되돌리기 through the song screen: the commands check their arguments and the
/// research-weights consent, one stem job runs at a time, its progress streams, its end comes back into the
/// screen with "app" (the stems and the notes read again), and the kept Suno set comes back.
#[test]
fn local_stems_through_the_c_abi() {
    let dir = TempDir::new("stems");
    let root = dir.0.join("가상의-노래");
    make_project(&root);
    std::fs::write(root.join("stems.json"), r#"{"schema_version":1,"at":"2026-12-01T00:00:00Z","parts":[],"source":{"provider":"suno","mode":"two"}}"#).unwrap();
    let Some(py) = python() else {
        assert!(std::env::var_os("AFTERTAKE_REQUIRE_ENGINE").is_none(), "AFTERTAKE_REQUIRE_ENGINE is set, and there is no Python to stand in for the engine");
        return;
    };
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("helpers").join("fake_engine.py");
    let runners_path = dir.0.join("stem_runners.json");
    let config = json!({"output": "headless", "poll_ms": 1, "lang": "ko", "engine_program": py.to_string_lossy(), "engine_args": [fake.to_string_lossy()], "stem_runners_path": runners_path.to_string_lossy()});
    let config = CString::new(config.to_string()).unwrap();
    // SAFETY: a NUL-terminated string; no error wanted
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    assert!(!handle.is_null());
    refused(handle, json!({"type": "SeparateLocalStems"}), "no_project");
    ok(handle, json!({"type": "OpenProject", "dir": root.to_string_lossy()}));
    let stems = |h| ok(h, json!({"type": "GetAppState"}))["stems"].clone();
    let before = stems(handle);
    assert_eq!((before["provider"].as_str(), before["is_local_split"].as_bool(), before["can_restore_backup"].as_bool()), (Some("suno"), Some(false), Some(false)));
    assert_eq!(before["running"], Value::Null);

    // the arguments, and the license/dataset-notice consent for all local split modes
    refused(handle, json!({"type": "SeparateLocalStems", "mode": "7stems"}), "invalid_argument");
    refused(handle, json!({"type": "SeparateLocalStems", "quality": "best"}), "invalid_argument");
    refused(handle, json!({"type": "SeparateLocalStems", "mode": "vocals", "model": "subroformer", "accept_research_weights": true}), "invalid_argument");
    refused(handle, json!({"type": "SeparateLocalStems", "mode": "4stems", "model": "bogus", "accept_research_weights": true}), "invalid_argument");
    refused(handle, json!({"type": "SeparateLocalStems", "mode": "vocals"}), "invalid_argument");
    assert_eq!(ok(handle, json!({"type": "GetAppState"}))["status"]["key"], "로컬 스템 분리 안내에 동의해야 분리할 수 있어요");
    refused(handle, json!({"type": "SeparateLocalStems", "mode": "4stems", "accept_research_weights": "yes"}), "invalid_argument");
    refused(handle, json!({"type": "SeparateLocalStems", "mode": "4stems"}), "invalid_argument");
    assert_eq!(ok(handle, json!({"type": "GetAppState"}))["status"]["key"], "로컬 스템 분리 안내에 동의해야 분리할 수 있어요");
    refused(handle, json!({"type": "RestoreStemsBackup"}), "invalid_argument"); // nothing kept yet
    assert_eq!(stems(handle)["running"], Value::Null);

    // 4 stems, consented: one job at a time, its progress streamed, its end back in the screen
    assert_eq!(ok(handle, json!({"type": "SeparateLocalStems", "mode": "4stems", "quality": "precise", "accept_research_weights": true}))["started"], true);
    assert_eq!(stems(handle)["running"], "split");
    refused(handle, json!({"type": "SeparateLocalStems"}), "invalid_argument");
    refused(handle, json!({"type": "RestoreStemsBackup"}), "invalid_argument");
    let seen = until_done(handle, 60);
    let lines: Vec<&str> = seen.iter().filter(|e| e["type"] == "engine_progress").filter_map(|e| e["line"].as_str()).collect();
    assert_eq!(lines.last(), Some(&"로컬 스템 4개, 합친 것과 원본의 차이 -160.0dB"), "{lines:?}");
    let done: Vec<&Value> = seen.iter().filter(|e| e["type"] == "engine_done").collect();
    assert_eq!((done.len(), done[0]["ok"].as_bool(), done[0]["app"].as_str()), (1, Some(true), Some("stems")), "{seen:?}");
    let stdout = done[0]["stdout"].as_str().unwrap();
    assert!(stdout.contains("보컬 분리 중… 50% (1/1)") && stdout.contains("드럼·베이스 분리 중… 100% (1/1)"));
    let args: Vec<String> = serde_json::from_slice(&std::fs::read(root.join("stems-local-args.json")).unwrap()).unwrap();
    assert_eq!(args[0], "stems-local");
    assert_eq!(Path::new(&args[1]).file_name(), root.file_name());
    assert_eq!(&args[2..], ["--mode", "4stems", "--quality", "precise", "--accept-research-weights"]);
    let state = ok(handle, json!({"type": "GetAppState"}));
    let after = &state["stems"];
    assert_eq!(after["running"], Value::Null);
    assert_eq!((after["is_local_split"].as_bool(), after["is_research_weights"].as_bool()), (Some(true), Some(true)), "{after}");
    assert_eq!((after["license_tier"].as_str(), after["generation"].as_str()), (Some("dataset_notice"), Some("fake01")), "{after}");
    assert_eq!((after["model"].as_str(), after["quality"].as_str()), (Some("kim-melband-roformer+scnet-large"), Some("precise")));
    assert_eq!((after["can_restore_backup"].as_bool(), after["backup"]["provider"].as_str()), (Some(true), Some("suno")));
    assert_eq!((state["folds"]["has_stems"].as_bool(), state["folds"]["has_notes"].as_bool()), (Some(true), Some(true)));
    assert_eq!(state["status"]["key"], "스템 %lld개가 왼쪽 줄에 생겼어요");

    // the kept Suno set comes back
    assert_eq!(ok(handle, json!({"type": "RestoreStemsBackup"}))["started"], true);
    assert_eq!(stems(handle)["running"], "restore");
    let seen = until_done(handle, 60);
    let done: Vec<&Value> = seen.iter().filter(|e| e["type"] == "engine_done").collect();
    assert_eq!((done[0]["ok"].as_bool(), done[0]["app"].as_str()), (Some(true), Some("stems_restore")), "{seen:?}");
    let back = stems(handle);
    assert_eq!((back["provider"].as_str(), back["is_local_split"].as_bool(), back["can_restore_backup"].as_bool()), (Some("suno"), Some(false), Some(false)));
    assert_eq!(ok(handle, json!({"type": "GetAppState"}))["status"]["key"], "이전 스템을 되돌렸어요");

    // 4 stems with explicit model override (`subroformer`), then restore back to suno
    assert_eq!(ok(handle, json!({"type": "SeparateLocalStems", "mode": "4stems", "quality": "fast", "model": "subroformer", "accept_research_weights": true}))["started"], true);
    let seen = until_done(handle, 60);
    let done: Vec<&Value> = seen.iter().filter(|e| e["type"] == "engine_done").collect();
    assert_eq!((done.len(), done[0]["ok"].as_bool()), (1, Some(true)), "{seen:?}");
    let sub_args: Vec<String> = serde_json::from_slice(&std::fs::read(root.join("stems-local-args.json")).unwrap()).unwrap();
    assert_eq!(&sub_args[2..], ["--mode", "4stems", "--quality", "fast", "--model", "subroformer", "--accept-research-weights"]);
    assert_eq!(stems(handle)["model"].as_str(), Some("subroformer"));
    assert_eq!(ok(handle, json!({"type": "RestoreStemsBackup"}))["started"], true);
    let _ = until_done(handle, 60);

    // a split the engine refuses (6 stems on ONNX Runtime) says why and leaves the stems as they were
    ok(handle, json!({"type": "SeparateLocalStems", "mode": "6stems", "accept_research_weights": true}));
    let seen = until_done(handle, 60);
    let done: Vec<&Value> = seen.iter().filter(|e| e["type"] == "engine_done").collect();
    assert_eq!((done[0]["ok"].as_bool(), done[0]["app"].as_str()), (Some(false), Some("stems")), "{seen:?}");
    let state = ok(handle, json!({"type": "GetAppState"}));
    assert_eq!(state["stems"]["running"], Value::Null);
    assert_eq!(state["stems"]["provider"], "suno");
    let said = &state["status"];
    assert_eq!(said["parts"][0]["key"], "스템을 나누지 못했어요: ", "{said}");
    assert!(said["ko"].as_str().unwrap().contains("6stems"), "{said}");

    // external sample-locked WAV import: empty paths refused, then valid import sets provenance and reloads stems
    refused(handle, json!({"type": "ImportStems", "paths": []}), "invalid_argument");
    let imp = ok(handle, json!({"type": "ImportStems", "paths": ["vocals.wav", "instrumental.wav"], "tool": "Logic Pro", "terms_url": "https://example.com/terms", "commercial_cleared": true, "sample_locked": true}));
    assert_eq!(imp["started"], true);
    assert!(imp["job"].as_u64().is_some(), "{imp}");
    assert_eq!(stems(handle)["running"], "import");
    refused(handle, json!({"type": "SeparateLocalStems", "accept_research_weights": true}), "invalid_argument");
    let seen = until_done(handle, 60);
    let done: Vec<&Value> = seen.iter().filter(|e| e["type"] == "engine_done").collect();
    assert_eq!((done.len(), done[0]["ok"].as_bool(), done[0]["app"].as_str()), (1, Some(true), Some("stems_import")), "{seen:?}");
    let import_args: Vec<String> = serde_json::from_slice(&std::fs::read(root.join("stems-import-args.json")).unwrap()).unwrap();
    assert!(import_args.contains(&"--sample-locked".to_string()) && import_args.contains(&"--commercial-cleared".to_string()) && import_args.contains(&"--provider".to_string()));
    let imported = stems(handle);
    assert_eq!(
        (imported["provider"].as_str(), imported["tool"].as_str(), imported["terms_url"].as_str(), imported["is_external_split"].as_bool(), imported["sample_locked"].as_bool(), imported["license_tier"].as_str()),
        (Some("external"), Some("Logic Pro"), Some("https://example.com/terms"), Some(true), Some(true), Some("cleared")),
        "{imported}"
    );
    assert_eq!(ok(handle, json!({"type": "GetAppState"}))["status"]["key"], "외부 스템을 가져왔어요");

    // custom stem runners: list, save (validation + upsert), run via stems-custom, delete
    assert_eq!(ok(handle, json!({"type": "ListStemRunners"}))["runners"].as_array().unwrap().len(), 0);
    refused(handle, json!({"type": "SaveStemRunner", "runner": {"name": "bad", "executable": "tool", "args": ["{input}"]}}), "invalid_argument");
    let saved = ok(handle, json!({
        "type": "SaveStemRunner",
        "runner": {
            "name": "My CLI Separator",
            "executable": "audio-separator",
            "args": ["--output_dir", "{output_dir}", "{input}"],
            "sample_locked": "auto"
        }
    }))["runner"].clone();
    assert_eq!(saved["id"].as_str(), Some("my-cli-separator"));
    assert_eq!(ok(handle, json!({"type": "ListStemRunners"}))["runners"].as_array().unwrap().len(), 1);
    refused(handle, json!({"type": "RunCustomStemRunner", "runner_id": "../bad"}), "invalid_argument");
    refused(handle, json!({"type": "RunCustomStemRunner", "runner_id": "my-cli-separator", "sample_locked": "bogus"}), "invalid_argument");
    let custom = ok(handle, json!({"type": "RunCustomStemRunner", "runner_id": "my-cli-separator", "sample_locked": "require"}));
    assert_eq!(custom["started"], true);
    assert!(custom["job"].as_u64().is_some(), "{custom}");
    let seen = until_done(handle, 60);
    let done: Vec<&Value> = seen.iter().filter(|e| e["type"] == "engine_done").collect();
    assert_eq!((done.len(), done[0]["ok"].as_bool(), done[0]["app"].as_str()), (1, Some(true), Some("stems_import")), "{seen:?}");
    let custom_args: Vec<String> = serde_json::from_slice(&std::fs::read(root.join("stems-custom-args.json")).unwrap()).unwrap();
    assert_eq!(&custom_args[2..], ["--runner", "my-cli-separator", "--sample-locked", "require"]);
    assert_eq!(stems(handle)["runner_id"].as_str(), Some("my-cli-separator"));
    assert_eq!(ok(handle, json!({"type": "DeleteStemRunner", "id": "my-cli-separator"}))["removed"], true);
    assert_eq!(ok(handle, json!({"type": "ListStemRunners"}))["runners"].as_array().unwrap().len(), 0);

    // SAFETY: ended once
    unsafe { aftertake_core_destroy(handle) };
}

/// Similar-place search, suggestion accept/dismiss/undo-all, donor search, card reference, harmonics, and ListenAt through the C ABI.
#[test]
fn similar_and_donor_search_through_the_c_abi() {
    let dir = TempDir::new("search");
    let root = dir.0.join("가상의-노래");
    make_project(&root);
    let Some(py) = python() else {
        assert!(std::env::var_os("AFTERTAKE_REQUIRE_ENGINE").is_none(), "AFTERTAKE_REQUIRE_ENGINE is set, and there is no Python to stand in for the engine");
        return;
    };
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("helpers").join("fake_engine.py");
    let runners_path = dir.0.join("stem_runners.json");
    let config = json!({"output": "headless", "poll_ms": 1, "lang": "ko", "engine_program": py.to_string_lossy(), "engine_args": [fake.to_string_lossy()], "stem_runners_path": runners_path.to_string_lossy()});
    let config = CString::new(config.to_string()).unwrap();
    // SAFETY: a NUL-terminated string; no error wanted
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    assert!(!handle.is_null());
    ok(handle, json!({"type": "OpenProject", "dir": root.to_string_lossy()}));

    let mark_id = ok(handle, json!({"type": "MarkRange", "start": 0.2, "end": 0.3}))["mark_id"].as_str().unwrap().to_string();
    refused(handle, json!({"type": "SetCardReference", "mark": &mark_id, "ref": "bogus"}), "invalid_argument");
    refused(handle, json!({"type": "SetHarmonics", "mark": &mark_id, "mode": "bogus"}), "invalid_argument");
    refused(handle, json!({"type": "ListenAt", "start": 0.8, "end": 0.4}), "invalid_argument");
    refused(handle, json!({"type": "DismissSuggestion", "id": " "}), "invalid_argument");

    assert_eq!(ok(handle, json!({"type": "FindSimilar", "mark": &mark_id}))["started"], true);
    let seen = until_done(handle, 60);
    assert!(seen.iter().any(|e| e["type"] == "engine_done" && e["ok"] == true && e["app"] == "similar"), "{seen:?}");

    let state = ok(handle, json!({"type": "GetAppState"}));
    let sugs = state["open_mark"]["similar_search"]["suggestions"].as_array().unwrap().clone();
    assert_eq!(sugs.len(), 2, "{state}");
    assert_eq!(state["shown_suggestions"].as_array().unwrap().len(), 2);

    let first_id = sugs[0]["id"].as_str().unwrap().to_string();
    let second_id = sugs[1]["id"].as_str().unwrap().to_string();
    let s_start = sugs[0]["start"].as_f64().unwrap();
    let s_end = sugs[0]["end"].as_f64().unwrap();
    ok(handle, json!({"type": "ListenAt", "start": s_start, "end": s_end}));
    assert_eq!(ok(handle, json!({"type": "GetAppState"}))["open_mark"]["similar_search"]["suggestions"][0]["hearing"], true);

    assert_eq!(ok(handle, json!({"type": "DismissSuggestion", "id": second_id}))["dismissed"], true);
    let accepted = ok(handle, json!({"type": "AcceptSuggestion", "mark": &mark_id, "id": first_id}));
    assert!(accepted["mark_id"].as_str().is_some(), "{accepted}");
    assert_eq!(ok(handle, json!({"type": "GetAppState"}))["marks"].as_array().unwrap().len(), 2);

    // Donor search + UseDonor + SetHarmonics
    ok(handle, json!({"type": "SelectMark", "id": &mark_id}));
    ok(handle, json!({"type": "SetCardReference", "mark": &mark_id, "ref": "repeat"}));
    let seen = until_done(handle, 60);
    assert!(seen.iter().any(|e| e["type"] == "engine_done" && e["ok"] == true && e["app"] == "donors"), "{seen:?}");
    let donor_id = ok(handle, json!({"type": "GetAppState"}))["open_mark"]["donors"]["donors"][0]["id"].as_str().unwrap().to_string();
    assert_eq!(ok(handle, json!({"type": "UseDonor", "mark": &mark_id, "id": donor_id}))["used"], true);
    // drain card render started by UseDonor
    let _ = until_done(handle, 60);
    ok(handle, json!({"type": "SetHarmonics", "mark": &mark_id, "mode": "gaps"}));
    let _ = until_done(handle, 60);
    let after = ok(handle, json!({"type": "GetAppState"}));
    assert_eq!(after["open_mark"]["harmonics"], "gaps");
    assert!((after["open_mark"]["donor_offset"].as_f64().unwrap() - 1.0).abs() < 1e-6);

    // SAFETY: ended once
    unsafe { aftertake_core_destroy(handle) };
}

/// Vocal Retake through the C ABI: point-mark refusal, session open, WAV take import, splice updates,
/// preview, engine commit (`add-candidate`), candidate reload on `engine_done(app="retake")`, take delete, and close.
#[test]
fn vocal_retake_through_the_c_abi() {
    exercise_retake(RetakeEnd::DeleteTake);
}

#[test]
fn retake_commit_survives_immediate_close_until_delayed_engine_done() {
    exercise_retake(RetakeEnd::CloseImmediately);
}

#[test]
fn destroying_the_core_cleans_an_unpolled_retake_after_project_close() {
    exercise_retake(RetakeEnd::Destroy);
}

enum RetakeEnd { DeleteTake, CloseImmediately, Destroy }

fn exercise_retake(end: RetakeEnd) {
    let close_immediately = !matches!(end, RetakeEnd::DeleteTake);
    let dir = TempDir::new("retake");
    let root = dir.0.join("가상의-노래");
    make_project(&root);
    std::fs::write(
        root.join("marks.json"),
        r#"{"schema_version":1,"marks":[{"id":"p1","start":0.5,"end":0.5,"kind":"noise","note":"point","amount":"normal","keep":["melody","timing"],"status":"open","created":"","updated":""}]}"#,
    )
    .unwrap();
    std::fs::create_dir_all(root.join("stems")).unwrap();
    std::fs::copy(root.join("audio.wav"), root.join("stems").join("vocals.wav")).unwrap();
    std::fs::copy(root.join("audio.wav"), root.join("stems").join("instrumental.wav")).unwrap();
    std::fs::write(
        root.join("stems.json"),
        r#"{"schema_version":1,"generation":"gen1","parts":[
            {"part":"vocals","name":"vocals","file":"stems/vocals.wav","fix":true,"pitch_ok":true},
            {"part":"instrumental","name":"instrumental","file":"stems/instrumental.wav","fix":true,"pitch_ok":true}
        ],"source":{"provider":"local-onnx","model":"kim-melband-roformer","license_tier":"dataset_notice","sample_locked":true,"residual_rms_db":-140.0}}"#,
    )
    .unwrap();
    let Some(py) = python() else {
        assert!(std::env::var_os("AFTERTAKE_REQUIRE_ENGINE").is_none(), "AFTERTAKE_REQUIRE_ENGINE is set, and there is no Python to stand in for the engine");
        return;
    };
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("helpers").join("fake_engine.py");
    let config = json!({"output": "headless", "poll_ms": 1, "lang": "ko", "engine_program": py.to_string_lossy(), "engine_args": [fake.to_string_lossy(), "--retake-delay-ms", if close_immediately { "150" } else { "0" }]});
    let config = CString::new(config.to_string()).unwrap();
    // SAFETY: a NUL-terminated string; no error wanted
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    assert!(!handle.is_null());
    ok(handle, json!({"type": "OpenProject", "dir": root.to_string_lossy()}));

    assert_eq!(ok(handle, json!({"type": "RetakeGetState"}))["active"], false);
    refused(handle, json!({"type": "StartRetakeSession", "mark": "p1"}), "invalid_argument");

    let mark_id = ok(handle, json!({"type": "MarkRange", "start": 0.2, "end": 0.8}))["mark_id"].as_str().unwrap().to_string();
    let before = ok(handle, json!({"type": "GetAppState"}));
    assert_eq!(before["stems"]["retake_eligible"], true, "{before}");
    assert_eq!(before["open_mark"]["can_retake"], true, "{before}");

    let started = ok(handle, json!({"type": "StartRetakeSession", "mark": &mark_id}));
    assert_eq!((started["active"].as_bool(), started["mark_id"].as_str(), started["license_tier"].as_str()), (Some(true), Some(mark_id.as_str()), Some("dataset_notice")), "{started}");

    let take_wav = dir.0.join("take.wav");
    std::fs::copy(root.join("audio.wav"), &take_wav).unwrap();
    let imported = ok(handle, json!({"type": "RetakeImportTake", "path": take_wav.to_string_lossy()}));
    let takes = imported["takes"].as_array().unwrap();
    assert_eq!(takes.len(), 1, "{imported}");
    let take_id = imported["active_take_id"].as_str().unwrap().to_string();

    let updated = ok(handle, json!({"type": "RetakeUpdate", "gain_db": 1.5, "latency_comp_ms": 12.0, "tail_fade_ms": 150.0, "room_blend": 0.25}));
    assert!((updated["gain_db"].as_f64().unwrap() - 1.5).abs() < 1e-6);
    assert!((updated["tail_fade_ms"].as_f64().unwrap() - 150.0).abs() < 1e-6);
    assert!((updated["room_blend"].as_f64().unwrap() - 0.25).abs() < 1e-6);
    assert!((updated["takes"][0]["latency_comp_ms"].as_f64().unwrap() - 12.0).abs() < 1e-6);

    assert_eq!(ok(handle, json!({"type": "RetakePreview", "solo": false}))["playing"], true);
    assert_eq!(ok(handle, json!({"type": "RetakeCommit"}))["started"], true);
    if close_immediately {
        assert_eq!(ok(handle, json!({"type": "RetakeClose"}))["active"], false);
    }
    if matches!(end, RetakeEnd::Destroy) {
        ok(handle, json!({"type": "CloseProject"}));
        let args = root.join("add-candidate-args.json");
        let deadline = Instant::now() + Duration::from_secs(10);
        while !args.exists() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        let commit_args: Vec<String> = serde_json::from_slice(&std::fs::read(args).unwrap()).unwrap();
        let staged = Path::new(&commit_args[2]);
        assert!(staged.is_file());
        // SAFETY: destroyed exactly once, without polling for completion.
        unsafe { aftertake_core_destroy(handle) };
        assert!(!staged.exists());
        return;
    }
    let seen = until_done(handle, 60);
    let done: Vec<&Value> = seen.iter().filter(|e| e["type"] == "engine_done").collect();
    assert_eq!((done.len(), done[0]["ok"].as_bool(), done[0]["app"].as_str()), (1, Some(true), Some("retake")), "{seen:?}");

    let commit_args: Vec<String> = serde_json::from_slice(&std::fs::read(root.join("add-candidate-args.json")).unwrap()).unwrap();
    assert!(
        commit_args.contains(&"--mark".to_string())
            && commit_args.contains(&mark_id)
            && commit_args.contains(&"--no-align".to_string())
            && commit_args.contains(&"--retake-range".to_string())
            && commit_args.contains(&"--stem-generation".to_string())
            && commit_args.contains(&"gen1".to_string()),
        "{commit_args:?}"
    );
    assert!(!Path::new(&commit_args[2]).exists(), "staged WAV survived engine_done");
    assert!(root.join("candidates/retake-fake.wav").is_file());
    let after = ok(handle, json!({"type": "GetAppState"}));
    let has_candidate = after["open_mark"]["rows"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|r| r["members"].as_array().into_iter().flatten())
        .any(|m| m["id"] == "retake-fake");
    assert!(has_candidate, "{after}");

    if !close_immediately {
        let after_del = ok(handle, json!({"type": "RetakeDeleteTake", "id": &take_id}));
        assert_eq!(after_del["takes"].as_array().unwrap().len(), 0);
        assert_eq!(ok(handle, json!({"type": "RetakeClose"}))["active"], false);
    }
    assert_eq!(ok(handle, json!({"type": "RetakeGetState"}))["active"], false);

    // SAFETY: ended once
    unsafe { aftertake_core_destroy(handle) };
}

#[cfg(unix)]
fn built_cdylib() -> PathBuf {
    let exe = std::env::current_exe().unwrap();
    // Cargo <= 1.99 places tests in target/<profile>/deps/<bin>; Cargo >= 1.100 places them in
    // target/<profile>/build/<pkg>/<hash>/out/<bin>. Walk up past "deps" or "build" to target/<profile>.
    let profile = exe
        .ancestors()
        .skip(1)
        .find(|d| d.file_name().is_some_and(|n| n == "deps" || n == "build"))
        .and_then(Path::parent)
        .unwrap_or_else(|| exe.parent().and_then(Path::parent).expect("target/<profile>"));
    let name = if cfg!(target_os = "macos") { "libaftertake_core.dylib" } else { "libaftertake_core.so" };
    for candidate in [profile.join(name), profile.join("deps").join(name)] {
        if candidate.is_file() {
            return candidate;
        }
    }
    // Cargo >= 1.100 intermediate cdylib under target/<profile>/build/aftertake-core/<hash>/out/<name>
    if let Ok(entries) = std::fs::read_dir(profile.join("build").join("aftertake-core")) {
        for entry in entries.flatten() {
            let candidate = entry.path().join("out").join(name);
            if candidate.is_file() {
                return candidate;
            }
        }
    }
    panic!("{name} was not built into {}", profile.display());
}

/// The built library, opened as the app opens the DLL: its functions found by name, and called.
#[cfg(unix)]
#[test]
fn the_built_library_exports_the_functions_and_they_answer() {
    use std::ffi::c_void;
    extern "C" {
        fn dlopen(path: *const c_char, mode: i32) -> *mut c_void;
        fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
        fn dlclose(handle: *mut c_void) -> i32;
    }
    const RTLD_NOW: i32 = 2;
    let library = built_cdylib();
    let path = CString::new(library.to_string_lossy().as_bytes()).unwrap();
    // SAFETY: a NUL-terminated path; the handle is checked before it is used and closed at the end
    let lib = unsafe { dlopen(path.as_ptr(), RTLD_NOW) };
    assert!(!lib.is_null(), "cannot open {}", library.display());
    let find = |symbol: &str| -> *mut c_void {
        let name = CString::new(symbol).unwrap();
        // SAFETY: a live library handle and a NUL-terminated name
        let at = unsafe { dlsym(lib, name.as_ptr()) };
        assert!(!at.is_null(), "{symbol} is not exported by {}", library.display());
        at
    };
    for symbol in [
        "aftertake_core_abi_version",
        "aftertake_core_transport_snapshot_size",
        "aftertake_core_create",
        "aftertake_core_destroy",
        "aftertake_core_command",
        "aftertake_core_transport_snapshot",
        "aftertake_core_poll_events",
        "aftertake_core_copy_peaks",
        "aftertake_core_copy_spectrogram_tile",
        "aftertake_core_last_error",
        "aftertake_core_free_string",
    ] {
        find(symbol);
    }
    // SAFETY: each pointer is the exported function of that name, with the signature of aftertake_core.h
    unsafe {
        let abi_version: extern "C" fn() -> u32 = std::mem::transmute(find("aftertake_core_abi_version"));
        let snapshot_size: extern "C" fn() -> u32 = std::mem::transmute(find("aftertake_core_transport_snapshot_size"));
        let create: unsafe extern "C" fn(*const c_char, *mut *mut c_char) -> *mut c_void = std::mem::transmute(find("aftertake_core_create"));
        let command: unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_char = std::mem::transmute(find("aftertake_core_command"));
        let take_snapshot: unsafe extern "C" fn(*const c_void, *mut AfterTakeTransportSnapshot) -> i32 = std::mem::transmute(find("aftertake_core_transport_snapshot"));
        let free_string: unsafe extern "C" fn(*mut c_char) = std::mem::transmute(find("aftertake_core_free_string"));
        let destroy: unsafe extern "C" fn(*mut c_void) = std::mem::transmute(find("aftertake_core_destroy"));

        assert_eq!(abi_version(), ABI_VERSION);
        assert_eq!(snapshot_size(), 96);
        let config = CString::new(r#"{"output":"headless"}"#).unwrap();
        let handle = create(config.as_ptr(), std::ptr::null_mut());
        assert!(!handle.is_null());
        let ask = CString::new(r#"{"type":"GetState"}"#).unwrap();
        let reply = command(handle, ask.as_ptr());
        let text = CStr::from_ptr(reply).to_str().unwrap().to_string();
        free_string(reply); // by the library that made it
        assert_eq!(serde_json::from_str::<Value>(&text).unwrap(), json!({"ok": true, "project": null, "live_jobs": 0}));
        let mut s = AfterTakeTransportSnapshot::default();
        assert_eq!(take_snapshot(handle, &mut s), 0);
        assert_eq!((s.snapshot_seq, s.project_open), (1, 0));
        destroy(handle);
        dlclose(lib);
    }
}

/// The header as a C compiler reads it: a C program that includes `aftertake_core.h`, built against the
/// library and run. What it prints is the snapshot as C lays the struct out, so a field at another offset
/// than Rust's shows here. The same source is also checked as C++.
#[cfg(unix)]
#[test]
fn a_c_program_built_against_the_header_runs() {
    let has = |tool: &str| Command::new(tool).arg("--version").output().is_ok_and(|o| o.status.success());
    if !has("cc") {
        eprintln!("no C compiler (cc) on PATH: the header was not compiled");
        return;
    }
    let here = Path::new(env!("CARGO_MANIFEST_DIR"));
    let library = built_cdylib();

    let dir = TempDir::new("c");
    let root = dir.0.join("가상의-노래");
    make_project(&root);
    let source = dir.0.join("walk.c");
    std::fs::write(
        &source,
        r#"#include "aftertake_core.h"
#include <stdio.h>
#include <string.h>

static void show(const AfterTakeCoreHandle *h) {
    AfterTakeTransportSnapshot s;
    memset(&s, 0xEE, sizeof s);
    if (aftertake_core_transport_snapshot(h, &s) != 0) { printf("no snapshot\n"); return; }
    printf("%llu %.3f %.3f %.2f %u %d %u%u%u%u%u %u %u\n", (unsigned long long)s.snapshot_seq, s.time, s.duration, s.speed,
           (unsigned)s.loaded_slots_mask, (int)s.active_slot, (unsigned)s.playing, (unsigned)s.hearing_removed, (unsigned)s.looping,
           (unsigned)s.loudness_match, (unsigned)s.project_open, (unsigned)s.sample_rate, (unsigned)s.device_changes);
}

int main(int argc, char **argv) {
    char command[4096];
    char *reply, *error = NULL;
    AfterTakeCoreHandle *h;
    float lo[4], hi[4];
    if (argc < 2) return 9;
    if (aftertake_core_abi_version() != AFTERTAKE_CORE_ABI_VERSION) return 1;
    if (aftertake_core_transport_snapshot_size() != sizeof(AfterTakeTransportSnapshot)) return 2;
    h = aftertake_core_create("{\"output\":\"headless\"}", &error);
    if (h == NULL || error != NULL) return 3;
    show(h);
    snprintf(command, sizeof command, "{\"type\":\"OpenProject\",\"dir\":\"%s\"}", argv[1]);
    reply = aftertake_core_command(h, command);
    if (reply == NULL || strstr(reply, "\"ok\":true") == NULL) { printf("%s\n", reply ? reply : "(null)"); return 4; }
    aftertake_core_free_string(reply);
    reply = aftertake_core_command(h, "{\"type\":\"Seek\",\"time\":1.25}");
    aftertake_core_free_string(reply);
    show(h);
    if (aftertake_core_copy_peaks(h, 0, 0, 4, lo, hi) != -1) return 5;      /* not computed yet */
    error = aftertake_core_last_error();
    if (error == NULL || strstr(error, "invalid_argument") == NULL) return 6;
    aftertake_core_free_string(error);
    reply = aftertake_core_command(h, "{\"type\":\"ComputePeaks\",\"slot\":0}");
    aftertake_core_free_string(reply);
    if (aftertake_core_copy_peaks(h, 0, 0, 4, lo, hi) != 4 || !(hi[1] > 0.1f) || !(lo[1] < -0.1f)) return 7;
    if (aftertake_core_last_error() != NULL) return 8;
    reply = aftertake_core_poll_events(h);
    printf("%s\n", reply);
    aftertake_core_free_string(reply);
    aftertake_core_destroy(h);
    return 0;
}
"#,
    )
    .unwrap();
    let program = dir.0.join("walk");
    let built = Command::new("cc").args(["-std=c11", "-Wall", "-Wextra", "-Werror", "-I"]).arg(here.join("include")).arg(&source).arg(&library).arg("-o").arg(&program).output().unwrap();
    assert!(built.status.success(), "cc: {}", String::from_utf8_lossy(&built.stderr));
    let lib_dir = library.parent().unwrap();
    let ran = Command::new(&program).arg(&root).env("DYLD_LIBRARY_PATH", lib_dir).env("LD_LIBRARY_PATH", lib_dir).output().unwrap();
    let said = String::from_utf8_lossy(&ran.stdout);
    assert!(ran.status.success(), "exit {:?}: {said} {}", ran.status.code(), String::from_utf8_lossy(&ran.stderr));
    assert_eq!(said.lines().collect::<Vec<_>>(), ["1 0.000 0.000 0.00 0 0 00000 0 0", "2 1.250 2.000 1.00 1 0 00011 48000 0", "[]"]);

    // and as C++ (the header's `extern "C"` and `static_assert` side)
    if has("c++") {
        let checked = Command::new("c++").args(["-std=c++17", "-fsyntax-only", "-Wall", "-Werror", "-Wno-deprecated", "-x", "c++", "-I"]).arg(here.join("include")).arg(&source).output().unwrap();
        assert!(checked.status.success(), "c++: {}", String::from_utf8_lossy(&checked.stderr));
    }
}

#[test]
fn close_and_open_project_preserve_unsaved_marks_until_saved_or_forced() {
    let dir = TempDir::new("p0-unsaved-close");
    let root_a = dir.0.join("song-a");
    let root_b = dir.0.join("song-b");
    make_project(&root_a);
    make_project(&root_b);
    let config = CString::new(r#"{"output":"headless","poll_ms":0}"#).unwrap();
    // SAFETY: valid headless config paired with aftertake_core_destroy below.
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    assert!(!handle.is_null());

    ok(handle, json!({"type": "OpenProject", "dir": root_a}));
    ok(handle, json!({"type": "Seek", "time": 0.4}));
    ok(handle, json!({"type": "AddMark"}));
    let first_id = ok(handle, json!({"type": "GetAppState"}))["marks"][0]["id"].as_str().unwrap().to_string();

    // Block marks.json writes cross-platform by replacing marks.json with a directory
    let marks_a = root_a.join("marks.json");
    std::fs::remove_file(&marks_a).unwrap();
    std::fs::create_dir(&marks_a).unwrap();
    ok(handle, json!({"type": "Seek", "time": 0.8}));
    ok(handle, json!({"type": "AddMark"}));
    ok(handle, json!({"type": "SetKind", "id": first_id, "kind": "ending"}));

    refused(handle, json!({"type": "CloseProject"}), "io");
    refused(handle, json!({"type": "OpenProject", "dir": root_b}), "io");

    // Session, unsaved marks, and undo stack must all remain intact
    let state = ok(handle, json!({"type": "GetAppState"}));
    assert_eq!(state["marks"].as_array().unwrap().len(), 2);
    assert_eq!(state["undo"]["can_undo"], true);

    // Restoring writability lets CloseProject flush and close cleanly
    std::fs::remove_dir(&marks_a).unwrap();
    ok(handle, json!({"type": "CloseProject"}));
    let saved: Value = serde_json::from_slice(&std::fs::read(&marks_a).unwrap()).unwrap();
    assert_eq!(saved["marks"].as_array().unwrap().len(), 2);

    // Reopen, block again, and verify force=true closes cleanly without stalling
    ok(handle, json!({"type": "OpenProject", "dir": root_a}));
    std::fs::remove_file(&marks_a).unwrap();
    std::fs::create_dir(&marks_a).unwrap();
    ok(handle, json!({"type": "Seek", "time": 1.2}));
    ok(handle, json!({"type": "AddMark"}));
    refused(handle, json!({"type": "CloseProject"}), "io");
    ok(handle, json!({"type": "CloseProject", "force": true}));
    let _ = std::fs::remove_dir(&marks_a);
    // SAFETY: handle created cleanly and never double-destroyed.
    unsafe { aftertake_core_destroy(handle); }
}

#[test]
fn beat_export_to_song_does_not_block_concurrent_snapshot_and_poll_and_hashes_audio() {
    let dir = TempDir::new("beat-export-lockfree");
    let beat_root = aftertake_core::beat::app::BeatApp::create("Lockfree Beat", Some("boombap"), None, &dir.0).unwrap();
    let config = CString::new(r#"{"output":"headless","poll_ms":20}"#).unwrap();
    // SAFETY: valid headless config paired with aftertake_core_destroy below.
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    assert!(!handle.is_null());

    ok(handle, json!({"type": "OpenProject", "dir": beat_root}));
    let target = dir.0.join("exported-song");
    let target_clone = target.clone();
    let raw_handle = handle as usize;
    let export_thread = std::thread::spawn(move || {
        let h = raw_handle as *mut AfterTakeCoreHandle;
        ok(h, json!({"type": "BeatExportToSong", "title": "Lockfree Song", "open_dir": target_clone}))
    });

    for _ in 0..20 {
        let _snap = snapshot(handle);
        let _ev = events(handle);
        std::thread::sleep(Duration::from_millis(2));
    }
    let exported = export_thread.join().unwrap();
    assert_eq!(exported["sample_locked"], true);
    let wav_bytes = std::fs::read(target.join("audio.wav")).unwrap();
    let expected_sha = aftertake_core::link::crypto::hex(&aftertake_core::link::crypto::sha256(&wav_bytes));
    let project_json: Value = serde_json::from_slice(&std::fs::read(target.join("project.json")).unwrap()).unwrap();
    assert_eq!(project_json["audio_sha256"].as_str(), Some(expected_sha.as_str()));

    ok(handle, json!({"type": "CloseProject", "force": true}));
    // SAFETY: handle created cleanly and never double-destroyed.
    unsafe { aftertake_core_destroy(handle); }
}

#[test]
fn windows_refuses_incomplete_beat_audio_without_modifying_the_document() {
    let dir = TempDir::new("mac-audio");
    let config = CString::new(r#"{"output":"headless","poll_ms":0}"#).unwrap();
    for (key, value) in [
        ("audio_clips", json!([{"track_id":"row","file":"sample.wav"}])),
        ("instruments", json!([{"id":"i1","au_instrument":{"state":"opaque"}}])),
        ("mixer", json!({"keys":{"au_inserts":[{"type":"aufx"}]}})),
        ("master", json!({"au_inserts":[{"type":"aufx"}]})),
    ] {
        let root = aftertake_core::beat::app::BeatApp::create(key, None, None, &dir.0).unwrap();
        let path = root.join("beat.json");
        let mut beat: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        beat[key] = value;
        let original = serde_json::to_vec(&beat).unwrap();
        std::fs::write(&path, &original).unwrap();
        // SAFETY: headless handle is used until destroy below.
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        assert_eq!(ok(h, json!({"type":"GetBeatState"}))["needs_mac_audio"], true);
        refused(h, json!({"type":"BeatBounce"}), "mac_beat_audio");
        refused(h, json!({"type":"BeatBounceWav"}), "mac_beat_audio");
        refused(h, json!({"type":"BeatExportToSong"}), "mac_beat_audio");
        unsafe { aftertake_core_destroy(h) };
        assert_eq!(std::fs::read(path).unwrap(), original);
        assert!(!root.join("bases").exists());
    }
}

#[test]
fn stale_consent_is_explicit_and_never_overrides_missing_audio() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("stale-consent");
    let root = &dir.0;
    make_project(root);
    let marks = json!({"schema_version":1,"marks":[{"id":"m1","start":0.4,"end":0.8,"kind":"noise","note":"",
        "amount":"normal","keep":[],"status":"resolved","chosen_candidate_id":"cards-m1","created":"","updated":""}]});
    let fixes = json!({"schema_version":1,"candidates":[{"id":"cards-m1","label":"test","file":"candidates/c1.wav",
        "mark_id":"m1","cards":true,"region":[0.0,1.5],"rendered_mark":{"start":0.2,"end":0.8}}]});
    std::fs::write(root.join("marks.json"), marks.to_string()).unwrap();
    std::fs::write(root.join("candidates.json"), fixes.to_string()).unwrap();
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle is used until destroy below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    assert_eq!(ok(h, json!({"type":"GetAppState"}))["stale_chosen_marks"], json!([1]));
    let refusal = command(h, json!({"type":"StartMaster"}));
    assert_eq!(refusal["error"]["code"], "stale_fixes");
    assert_eq!(refusal["error"]["marks"], json!([1]));
    ok(h, json!({"type":"StartMaster","allow_stale":true}));
    assert!(until_done(h, 30).iter().any(|e| e["ok"] == true));
    std::fs::remove_file(root.join("candidates/c1.wav")).unwrap();
    assert_eq!(ok(h, json!({"type":"GetAppState"}))["missing_chosen_marks"], json!([1]));
    refused(h, json!({"type":"StartMaster","allow_stale":true}), "missing_fixes");
    refused(h, json!({"type":"StartMaster","allow_stale":true,"export_folder":root}), "missing_fixes");
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn external_marks_change_emits_files_changed_and_start_master_passes_expected_settings() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("ext-marks-and-master-args");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake],"poll_ms":1}).to_string()).unwrap();
    // SAFETY: headless handle is used until destroy below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let mark = ok(h, json!({"type":"MarkRange","start":0.2,"end":0.4}))["mark_id"].as_str().unwrap().to_string();
    std::thread::sleep(Duration::from_millis(20));
    assert!(!events(h).iter().any(|e| e["type"] == "files_changed"), "own write must stay quiet");

    let mut marks_doc: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    marks_doc["marks"][0]["note"] = json!("external memo");
    std::fs::write(root.join("marks.json"), serde_json::to_vec(&marks_doc).unwrap()).unwrap();
    let seen = wait_for(h, 5, |e| e["type"] == "files_changed");
    assert!(seen.iter().any(|e| e["files"].as_array().is_some_and(|fs| fs.contains(&json!("marks.json")))), "{seen:?}");

    let expected = json!({"denoise":false,"soften":false,"polish":false,"loudness":true,"target":-14.0,"ceiling":-1.0,"loudness_mode":"gain","lra":11.0});
    ok(h, json!({"type":"StartMaster","expected_settings":expected}));
    assert!(until_done(h, 30).iter().any(|e| e["app"] == "master" && e["ok"] == true));
    let master_args: Vec<String> = serde_json::from_slice(&std::fs::read(root.join("master-args.json")).unwrap()).unwrap();
    let flag = master_args.iter().position(|a| a == "--expected-settings-json").expect("missing flag");
    let passed: Value = serde_json::from_str(&master_args[flag + 1]).unwrap();
    assert_eq!(passed["target"], json!(-14.0));
    let _ = mark;
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn set_card_emits_engine_started_and_live_jobs_survives_close_project() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("live-jobs-render");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","400"],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle is used until destroy below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let mark = ok(h, json!({"type":"MarkRange","start":0.2,"end":0.4}))["mark_id"].as_str().unwrap().to_string();
    let started = ok(h, json!({"type":"SetCard","mark":mark,"kind":"denoise","on":true,"amount":0.6,"render":true}));
    let job_id = started["job"].as_u64().expect("SetCard must return launched render job id");
    assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 1);

    ok(h, json!({"type":"CloseProject"}));
    assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 1);

    let mut saw_started = false;
    let mut saw_done = false;
    let deadline = Instant::now() + Duration::from_secs(20);
    while !saw_done && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_started" && ev["job"] == job_id {
                saw_started = true;
            }
            if ev["type"] == "engine_done" && ev["job"] == job_id {
                saw_done = true;
            }
        }
        if !saw_done {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(saw_started, "expected engine_started for render job {job_id}");
    assert!(saw_done, "expected engine_done for render job {job_id}");
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64(), Some(0));
    unsafe { aftertake_core_destroy(h) };
}

#[derive(Clone, Copy)]
struct SendHandle(*mut AfterTakeCoreHandle);
impl SendHandle {
    fn ptr(self) -> *mut AfterTakeCoreHandle {
        self.0
    }
}
// SAFETY: Core implements Send + Sync and documents concurrent ABI calls as permitted.
unsafe impl Send for SendHandle {}
unsafe impl Sync for SendHandle {}

#[test]
fn pump_get_state_and_poll_events_never_deadlock() {
    let Some(py) = python() else { return };
    for state_first in [true, false] {
        let dir = TempDir::new(if state_first { "no-deadlock-state" } else { "no-deadlock-poll" });
        let root = &dir.0;
        make_project(root);
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
        let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake],"poll_ms":0}).to_string()).unwrap();
        // SAFETY: headless handle destroyed after all worker threads join.
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        ok(h, json!({"type":"Play"}));
        let started = ok(h, json!({"type":"RunEngine","args":["progress"]}));
        let job_id = started["job"].as_u64().unwrap();
        std::thread::sleep(Duration::from_millis(450));

        let sh = SendHandle(h);
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let tx1 = done_tx.clone();
        let t_pump = std::thread::spawn(move || {
            let _ = ok(sh.ptr(), json!({"type":"Pump","frames":4194304}));
            tx1.send("Pump").unwrap();
        });
        std::thread::sleep(Duration::from_millis(6));

        let tx2 = done_tx.clone();
        let tx3 = done_tx;
        let t_second = if state_first {
            std::thread::spawn(move || {
                let _ = ok(sh.ptr(), json!({"type":"GetState"}));
                tx2.send("GetState").unwrap();
            })
        } else {
            std::thread::spawn(move || {
                let _ = events(sh.ptr());
                tx2.send("PollEvents").unwrap();
            })
        };
        std::thread::sleep(Duration::from_millis(6));
        let t_third = if state_first {
            std::thread::spawn(move || {
                let _ = events(sh.ptr());
                tx3.send("PollEvents").unwrap();
            })
        } else {
            std::thread::spawn(move || {
                let _ = ok(sh.ptr(), json!({"type":"GetState"}));
                tx3.send("GetState").unwrap();
            })
        };

        let mut completed = Vec::new();
        for _ in 0..3 {
            let label = done_rx.recv_timeout(Duration::from_secs(10)).unwrap_or_else(|_| {
                panic!("deadlock detected (state_first={state_first}); completed={completed:?}")
            });
            completed.push(label);
        }
        t_pump.join().unwrap();
        t_second.join().unwrap();
        t_third.join().unwrap();
        let mut saw_done = false;
        let deadline = Instant::now() + Duration::from_secs(10);
        while !saw_done && Instant::now() < deadline {
            if events(h).iter().any(|e| e["type"] == "engine_done" && e["job"] == job_id) {
                saw_done = true;
            } else {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64(), Some(0));
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn checked_delete_clears_hidden_band_solo_on_conflict() {
    let dir = TempDir::new("band-solo-conflict");
    let root = &dir.0;
    make_project(root);
    let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    ok(h, json!({"type":"SongSetSelection","range":[0.5,0.6]}));
    ok(h, json!({"type":"SongSetSelectionBand","band":[900.0,4000.0]}));
    let id = ok(h, json!({"type":"AddMark"}))["mark_id"].as_str().unwrap().to_string();
    ok(h, json!({"type":"ToggleBandSolo"}));
    assert!(ok(h, json!({"type":"GetState"}))["band"].is_array());
    let rev = ok(h, json!({"type":"GetAppState"}))["marks"][0]["revision"].as_str().unwrap().to_string();

    // Externally remove the selected banded marker without polling first.
    let empty_doc = json!({"schema_version":1,"marks":[]});
    std::fs::write(root.join("marks.json"), serde_json::to_vec(&empty_doc).unwrap()).unwrap();
    refused(h, json!({"type":"DeleteMarks","ids":[id],"expected_revisions":{id:rev}}), "invalid_argument");

    let app_state = ok(h, json!({"type":"GetAppState"}));
    assert!(app_state["selected_mark"].is_null());
    assert_eq!(app_state["band_solo"], false);
    assert!(ok(h, json!({"type":"GetState"}))["band"].is_null(), "deck band solo must clear after conflict reconciliation");
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn concurrent_poll_events_cannot_steal_command_job_id() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("poll-no-steal-job");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed after pollers stop.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));

    let sh = SendHandle(h);
    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let mut pollers = Vec::new();
    for _ in 0..3 {
        let stop_c = stop.clone();
        pollers.push(std::thread::spawn(move || {
            while !stop_c.load(std::sync::atomic::Ordering::Relaxed) {
                let _ = events(sh.ptr());
                std::thread::yield_now();
            }
        }));
    }

    for i in 0..10 {
        let reply = ok(h, json!({"type":"RunCheckup"}));
        let job_id = reply["job"].as_u64().unwrap_or_else(|| panic!("iteration {i} missing job id: {reply}"));
        assert!(job_id > 0);
        let deadline = Instant::now() + Duration::from_secs(10);
        while ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap_or(1) > 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    stop.store(true, std::sync::atomic::Ordering::Relaxed);
    for t in pollers {
        t.join().unwrap();
    }
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn queued_render_survives_close_project_and_completes_both_jobs() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("close-keeps-queued-render");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","250"],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();

    let first = ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.5,"render":true}));
    let job1 = first["job"].as_u64().expect("first render must return job id");
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.8,"render":true}));
    assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 2);

    ok(h, json!({"type":"CloseProject"}));
    assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 2);

    let mut done_marks = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(20);
    while done_marks.len() < 2 && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                assert_eq!(ev["ok"], true, "{ev}");
                done_marks.push((ev["job"].as_u64().unwrap(), ev["mark_id"].as_str().unwrap().to_string()));
            }
        }
        if done_marks.len() < 2 {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert_eq!(done_marks.len(), 2, "both active and queued renders must finish: {done_marks:?}");
    assert_eq!(done_marks[0], (job1, a));
    assert_eq!(done_marks[1].1, b);
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64(), Some(0));

    ok(h, json!({"type":"OpenProject","dir":root}));
    assert!(ok(h, json!({"type":"GetAppState"}))["rendering_mark"].is_null());
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn reopening_or_switching_project_mid_render_preserves_queued_renders() {
    let Some(py) = python() else { return };
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","250"],"poll_ms":0}).to_string()).unwrap();

    // 1. Reopen the same project mid-render: active and queued renders re-adopt and finish cleanly.
    let dir1 = TempDir::new("reopen-mid-render");
    let root1 = &dir1.0;
    make_project(root1);
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root1}));
    let a1 = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b1 = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let j1 = ok(h, json!({"type":"SetCard","mark":a1,"kind":"denoise","on":true,"amount":0.5,"render":true}))["job"].as_u64().unwrap();
    ok(h, json!({"type":"SetCard","mark":b1,"kind":"denoise","on":true,"amount":0.8,"render":true}));
    ok(h, json!({"type":"OpenProject","dir":root1}));
    assert_eq!(ok(h, json!({"type":"GetAppState"}))["rendering_mark"], json!(a1));
    assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 2);

    let mut done1 = Vec::new();
    let deadline1 = Instant::now() + Duration::from_secs(20);
    while done1.len() < 2 && Instant::now() < deadline1 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                assert_eq!(ev["ok"], true, "{ev}");
                done1.push((ev["job"].as_u64().unwrap(), ev["mark_id"].as_str().unwrap().to_string()));
            }
        }
        if done1.len() < 2 {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert_eq!(done1.len(), 2, "reopened project must finish both renders: {done1:?}");
    assert_eq!(done1[0], (j1, a1));
    assert_eq!(done1[1].1, b1);
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64(), Some(0));

    // 2. Switch to a second project mid-render: detached queue for project 1 finishes both jobs cleanly.
    let dir2 = TempDir::new("switch-mid-render");
    let root2 = &dir2.0;
    make_project(root2);
    let a2 = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b2 = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let j2 = ok(h, json!({"type":"SetCard","mark":a2,"kind":"denoise","on":true,"amount":0.5,"render":true}))["job"].as_u64().unwrap();
    ok(h, json!({"type":"SetCard","mark":b2,"kind":"denoise","on":true,"amount":0.8,"render":true}));
    ok(h, json!({"type":"OpenProject","dir":root2}));
    assert!(ok(h, json!({"type":"GetAppState"}))["rendering_mark"].is_null());
    assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 2);

    let mut done2 = Vec::new();
    let deadline2 = Instant::now() + Duration::from_secs(20);
    while done2.len() < 2 && Instant::now() < deadline2 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                assert_eq!(ev["ok"], true, "{ev}");
                done2.push((ev["job"].as_u64().unwrap(), ev["mark_id"].as_str().unwrap().to_string()));
            }
        }
        if done2.len() < 2 {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert_eq!(done2.len(), 2, "detached project renders must finish after switching: {done2:?}");
    assert_eq!(done2[0], (j2, a2));
    assert_eq!(done2[1].1, b2);
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64(), Some(0));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn checked_delete_and_settings_never_lose_concurrent_external_writes() {
    fn rename_retry(src: &Path, dst: &Path) {
        for attempt in 0..40 {
            match std::fs::rename(src, dst) {
                Ok(()) => return,
                Err(e) if attempt + 1 < 40 && (e.kind() == std::io::ErrorKind::PermissionDenied || matches!(e.raw_os_error(), Some(5 | 32))) => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(e) => panic!("rename {} -> {} failed: {e}", src.display(), dst.display()),
            }
        }
    }

    // 1. Checked DeleteMarks with concurrent replacement on marks.json (with padding to widen publish window).
    for trial in 0..8 {
        let dir = TempDir::new(&format!("atomic-del-{trial}"));
        let root = &dir.0;
        make_project(root);
        let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
        // SAFETY: headless handle destroyed after thread joins.
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
        let c = ok(h, json!({"type":"MarkRange","start":1.0,"end":1.1}))["mark_id"].as_str().unwrap().to_string();
        // Add padding to marks.json so serialization takes measurable time.
        let mut doc: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
        doc["pad"] = json!("x".repeat(400_000));
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&doc).unwrap()).unwrap();

        let state = ok(h, json!({"type":"GetAppState"}));
        let rev_a = state["marks"].as_array().unwrap().iter().find(|m| m["id"] == a).unwrap()["revision"].as_str().unwrap().to_string();
        let rev_b = state["marks"].as_array().unwrap().iter().find(|m| m["id"] == b).unwrap()["revision"].as_str().unwrap().to_string();
        let mut ext_doc = doc.clone();
        for m in ext_doc["marks"].as_array_mut().unwrap() {
            if m["id"] == b {
                m["note"] = json!("external-edit");
            }
        }
        let ext_path = root.join(".ext-marks.tmp");
        std::fs::write(&ext_path, serde_json::to_vec(&ext_doc).unwrap()).unwrap();
        let dst_path = root.join("marks.json");
        let writer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis((trial % 4) as u64 * 2));
            rename_retry(&ext_path, &dst_path);
        });

        let reply = command(h, json!({"type":"DeleteMarks","ids":[a,b],"expected_revisions":{a.clone():rev_a,b.clone():rev_b}}));
        writer.join().unwrap();
        let disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
        let disk_marks = disk["marks"].as_array().unwrap();
        // Either rejected atomically with all 3 marks and external-edit intact, or completed cleanly BEFORE external write replaced disk.
        assert_ne!(reply["deleted"]["count"], json!(1), "partial deletion is forbidden: {reply}");
        assert!(disk_marks.iter().any(|m| m["id"] == b && m["note"] == "external-edit"), "external-edit was lost on trial {trial}: reply={reply}");
        assert!(disk_marks.iter().any(|m| m["id"] == c), "unrelated mark C missing on trial {trial}");
        unsafe { aftertake_core_destroy(h) };
    }

    // 2. Checked SetMasterSettings with concurrent replacement on app.json.
    for trial in 0..8 {
        let dir = TempDir::new(&format!("atomic-set-{trial}"));
        let root = &dir.0;
        make_project(root);
        let initial_app = json!({
            "schema_version": 1,
            "lyrics_offset": 0.0,
            "master": {"denoise":false,"soften":false,"polish":false,"loudness":true,"target":-14.0,"ceiling":-1.0,"loudness_mode":"gain","lra":11.0},
            "pad": "y".repeat(400_000)
        });
        std::fs::write(root.join("app.json"), serde_json::to_vec(&initial_app).unwrap()).unwrap();
        let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
        // SAFETY: headless handle destroyed after thread joins.
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let initial = ok(h, json!({"type":"GetAppState"}))["master_settings"].clone();
        let mut edited = initial.clone();
        edited["denoise"] = json!(true);

        let ext_app = json!({
            "schema_version": 1,
            "lyrics_offset": 2.4,
            "other": "new",
            "master": {"denoise":false,"soften":false,"polish":false,"loudness":true,"target":-11.0,"ceiling":-1.0,"loudness_mode":"gain","lra":11.0}
        });
        let ext_path = root.join(".ext-app.tmp");
        std::fs::write(&ext_path, serde_json::to_vec(&ext_app).unwrap()).unwrap();
        let dst_path = root.join("app.json");
        let writer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis((trial % 4) as u64 * 2));
            rename_retry(&ext_path, &dst_path);
        });

        let _ = command(h, json!({"type":"SetMasterSettings","settings":edited,"expected_settings":initial}));
        writer.join().unwrap();
        let disk: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
        assert_eq!(disk["master"]["target"], json!(-11.0), "concurrent app.json write lost on trial {trial}");
        assert_eq!(disk["lyrics_offset"], json!(2.4), "lyrics_offset lost on trial {trial}");
        assert_eq!(disk["other"], json!("new"), "extension field lost on trial {trial}");
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn start_master_binds_stale_approval_to_mark_and_candidate_ids() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("stale-consent-binding");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    std::fs::create_dir_all(root.join("candidates")).unwrap();
    std::fs::copy(root.join("audio.wav"), root.join("candidates/cards-m1.wav")).unwrap();
    std::fs::copy(root.join("audio.wav"), root.join("candidates/cards-m2.wav")).unwrap();
    let marks = json!({"schema_version":1,"marks":[
        {"id":"m1","start":0.2,"end":0.3,"kind":"noise","note":"A","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"cards-m1","created":"2026-12-14T10:00:00Z","updated":"2026-12-14T10:00:00Z"},
        {"id":"m2","start":0.7,"end":0.8,"kind":"noise","note":"B","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"cards-m2","created":"2026-12-14T10:00:00Z","updated":"2026-12-14T10:00:00Z"}
    ]});
    let cands = json!({"schema_version":1,"candidates":[
        {"id":"cards-m1","mark_id":"m1","file":"candidates/cards-m1.wav","label":"fx1","created":"2026-12-14T10:00:00Z","rendered_mark":{"start":0.1,"end":0.2}},
        {"id":"cards-m2","mark_id":"m2","file":"candidates/cards-m2.wav","label":"fx2","created":"2026-12-14T10:00:00Z","rendered_mark":{"start":0.5,"end":0.6}}
    ]});
    std::fs::write(root.join("marks.json"), serde_json::to_vec(&marks).unwrap()).unwrap();
    std::fs::write(root.join("candidates.json"), serde_json::to_vec(&cands).unwrap()).unwrap();
    ok(h, json!({"type":"OpenProject","dir":root}));

    let state = ok(h, json!({"type":"GetAppState"}));
    assert_eq!(state["stale_chosen_items"].as_array().unwrap().len(), 2);

    // Approving only m1 must reject newly stale m2.
    let refusal = command(h, json!({"type":"StartMaster","allow_stale":true,"allowed_stale_marks":[{"mark_id":"m1","candidate_id":"cards-m1","candidate_file":"candidates/cards-m1.wav"}]}));
    assert_eq!(refusal["ok"], false);
    assert_eq!(refusal["error"]["code"], "stale_fixes");
    assert_eq!(refusal["error"]["marks"], json!([2]));

    // Replacing m1's rendered file under the same candidate_id must reject the earlier candidate_file approval.
    let stale_file_refusal = command(h, json!({"type":"StartMaster","allow_stale":true,"allowed_stale_marks":[
        {"mark_id":"m1","candidate_id":"cards-m1","candidate_file":"candidates/cards-m1-old.wav"},
        {"mark_id":"m2","candidate_id":"cards-m2","candidate_file":"candidates/cards-m2.wav"}
    ]}));
    assert_eq!(stale_file_refusal["ok"], false);
    assert_eq!(stale_file_refusal["error"]["code"], "stale_fixes");
    assert_eq!(stale_file_refusal["error"]["marks"], json!([1]));

    // Approving both exact (mark_id, candidate_id, candidate_file) tuples passes --allowed-stale-marks-json.
    let approved = json!([
        {"mark_id":"m1","candidate_id":"cards-m1","candidate_file":"candidates/cards-m1.wav"},
        {"mark_id":"m2","candidate_id":"cards-m2","candidate_file":"candidates/cards-m2.wav"}
    ]);
    ok(h, json!({"type":"StartMaster","allow_stale":true,"allowed_stale_marks":approved}));
    assert!(until_done(h, 30).iter().any(|e| e["app"] == "master" && e["ok"] == true));
    let master_args: Vec<String> = serde_json::from_slice(&std::fs::read(root.join("master-args.json")).unwrap()).unwrap();
    let flag = master_args.iter().position(|a| a == "--allowed-stale-marks-json").expect("missing flag");
    let passed: Value = serde_json::from_str(&master_args[flag + 1]).unwrap();
    assert_eq!(passed, approved);
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn stale_session_settings_actions_never_revert_committed_master() {
    let dir = TempDir::new("r5-p1-02-settings-merge");
    let root = &dir.0;
    make_project(root);
    let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handles destroyed below.
    let h1 = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    let h2 = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h1, json!({"type":"OpenProject","dir":root}));
    ok(h2, json!({"type":"OpenProject","dir":root}));

    let initial = json!({"denoise":false,"soften":false,"polish":false,"loudness":true,"target":-14.0,"ceiling":-1.0,"loudness_mode":"gain","lra":11.0});
    let updated = json!({"denoise":false,"soften":false,"polish":false,"loudness":true,"target":-11.0,"ceiling":-1.0,"loudness_mode":"gain","lra":11.0});
    ok(h1, json!({"type":"SetMasterSettings","settings":updated,"expected_settings":initial}));
    // Unpolled second session nudges lyrics and archives a candidate: master target -11.0 must survive!
    ok(h2, json!({"type":"NudgeLyrics","delta":0.25}));
    ok(h2, json!({"type":"Archive","ids":["c-old"]}));

    let disk: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert_eq!(disk["master"]["target"], json!(-11.0));
    assert_eq!(disk["lyrics_offset"], json!(0.25));
    assert_eq!(disk["archived_candidates"], json!(["c-old"]));
    unsafe {
        aftertake_core_destroy(h2);
        aftertake_core_destroy(h1);
    }
}

#[cfg(unix)]
#[test]
fn checked_delete_preserves_dirty_edits_and_cleans_externally_vanished_playback() {
    use std::os::unix::fs::PermissionsExt;
    struct DirModeGuard {
        path: PathBuf,
        mode: u32,
    }
    impl Drop for DirModeGuard {
        fn drop(&mut self) {
            let _ = std::fs::set_permissions(&self.path, std::fs::Permissions::from_mode(self.mode));
        }
    }

    let dir = TempDir::new("r5-p1-01-dirty-delete");
    let root = &dir.0;
    make_project(root);
    let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let c = ok(h, json!({"type":"MarkRange","start":1.0,"end":1.1}))["mark_id"].as_str().unwrap().to_string();

    // Block writes temporarily so editing C and adding D remain dirty in memory.
    let orig_mode = std::fs::metadata(root).unwrap().permissions().mode();
    std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o555)).unwrap();
    let guard = DirModeGuard { path: root.clone(), mode: orig_mode };
    ok(h, json!({"type":"SetNote","id":c,"note":"must keep"}));
    let d = ok(h, json!({"type":"MarkRange","start":1.3,"end":1.4}))["mark_id"].as_str().unwrap().to_string();
    drop(guard);

    let st = ok(h, json!({"type":"GetAppState"}));
    let marks = st["marks"].as_array().unwrap();
    let rev_of = |id: &str| marks.iter().find(|m| m["id"] == id).unwrap()["revision"].as_str().unwrap().to_string();
    let mut revs = serde_json::Map::new();
    revs.insert(a.clone(), json!(rev_of(&a)));
    revs.insert(b.clone(), json!(rev_of(&b)));

    ok(h, json!({"type":"DeleteMarks","ids":[a,b],"expected_revisions":revs}));
    let after: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    let disk_marks = after["marks"].as_array().unwrap();
    assert_eq!(disk_marks.len(), 2);
    assert_eq!(disk_marks.iter().find(|m| m["id"] == c).unwrap()["note"], json!("must keep"));
    assert!(disk_marks.iter().any(|m| m["id"] == d));

    // Playback cleanup for externally removed marker whose candidate is playing during checked delete of another marker.
    std::fs::create_dir_all(root.join("candidates")).unwrap();
    std::fs::copy(root.join("audio.wav"), root.join("candidates/cards-c.wav")).unwrap();
    let cand_doc = json!({"schema_version":1,"candidates":[{"id":"cards-c","mark_id":c,"file":"candidates/cards-c.wav","label":"fx"}]});
    std::fs::write(root.join("candidates.json"), serde_json::to_vec(&cand_doc).unwrap()).unwrap();
    ok(h, json!({"type":"OpenProject","dir":root}));
    ok(h, json!({"type":"ListenTo","candidate":"cards-c","mark":c}));
    let st2 = ok(h, json!({"type":"GetAppState"}));
    assert_eq!(st2["audio"]["active_slot"], json!(1));
    let d_rev = st2["marks"].as_array().unwrap().iter().find(|m| m["id"] == d).unwrap()["revision"].as_str().unwrap().to_string();

    // Remove C externally on disk, then confirm deletion of D.
    let mut disk2: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    disk2["marks"].as_array_mut().unwrap().retain(|m| m["id"] != c);
    std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk2).unwrap()).unwrap();
    let mut revs2 = serde_json::Map::new();
    revs2.insert(d.clone(), json!(d_rev));
    ok(h, json!({"type":"DeleteMarks","ids":[d],"expected_revisions":revs2}));
    let st3 = ok(h, json!({"type":"GetAppState"}));
    assert_eq!(st3["audio"]["active_slot"], json!(0), "externally vanished marker candidate must stop playing");
    assert_eq!(st3["marks"].as_array().unwrap().len(), 0);
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn detached_render_unarchives_candidate_and_preserves_master_settings() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r5-p2-04-detached-unarchive");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","200"],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let cand_b = format!("cards-{b}");
    ok(h, json!({"type":"Archive","ids":[cand_b]}));
    let master_s = json!({"denoise":false,"soften":false,"polish":false,"loudness":true,"target":-11.0,"ceiling":-1.0,"loudness_mode":"gain","lra":11.0});
    ok(h, json!({"type":"SetMasterSettings","settings":master_s}));

    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.45,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
    ok(h, json!({"type":"CloseProject"}));

    let mut done_marks = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(20);
    while done_marks.len() < 2 && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                assert_eq!(ev["ok"], true, "{ev}");
                done_marks.push(ev["mark_id"].as_str().unwrap().to_string());
            }
        }
        if done_marks.len() < 2 {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert_eq!(done_marks, vec![a, b]);
    let app_disk: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert!(app_disk.get("archived_candidates").is_none(), "detached render must unarchive replacement: {app_disk}");
    assert_eq!(app_disk["master"]["target"], json!(-11.0));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn reset_stem_runners_validates_hash_corruption_and_schema() {
    let dir = TempDir::new("r5-p2-06-reset-runners");
    let runners = dir.0.join("stem_runners.json");
    let config = CString::new(json!({"output":"headless","poll_ms":0,"stem_runners_path":runners}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };

    // Healthy registry must never be moved.
    std::fs::write(&runners, r#"{"schema_version":1,"runners":[]}"#).unwrap();
    let repaired = command(h, json!({"type":"ResetStemRunners"}));
    assert_eq!(repaired["ok"], false);
    assert!(repaired["error"]["message"].as_str().unwrap().contains("stem_runners_repaired"));
    assert!(runners.exists());

    // Newer schema version must never be moved.
    std::fs::write(&runners, r#"{"schema_version":99,"runners":[]}"#).unwrap();
    let newer = command(h, json!({"type":"ResetStemRunners"}));
    assert_eq!(newer["ok"], false);
    assert_eq!(newer["error"]["code"], "unsupported_schema_version");
    assert!(runners.exists());

    // SHA mismatch must refuse even on corrupt bytes.
    std::fs::write(&runners, b"{bad").unwrap();
    let mismatch = command(h, json!({"type":"ResetStemRunners","expected_sha256":"0000"}));
    assert_eq!(mismatch["ok"], false);
    assert!(mismatch["error"]["message"].as_str().unwrap().contains("stem_runners_changed"));
    assert_eq!(std::fs::read(&runners).unwrap(), b"{bad");

    // Corrupt JSON resets cleanly with an exact backup copy.
    let sha = aftertake_core::link::crypto::hex(&aftertake_core::link::crypto::sha256(b"{bad"));
    let reset = ok(h, json!({"type":"ResetStemRunners","expected_sha256":sha}));
    let backup = PathBuf::from(reset["backup"].as_str().unwrap());
    assert!(!runners.exists());
    assert_eq!(std::fs::read(&backup).unwrap(), b"{bad");
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn reopening_corrupt_marks_and_restoring_never_erases_markers() {
    let dir = TempDir::new("r6-p1-01-ffi-reopen");
    let root = &dir.0;
    make_project(root);
    let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let original = std::fs::read(root.join("marks.json")).unwrap();

    // Corrupt marks.json and reopen same project with force=true.
    std::fs::write(root.join("marks.json"), b"{broken").unwrap();
    ok(h, json!({"type":"OpenProject","dir":root,"force":true}));
    let st = ok(h, json!({"type":"GetAppState"}));
    assert_eq!(st["marks_unreadable"], true);
    assert_eq!(st["marks"].as_array().unwrap().len(), 2);

    // Repair marks.json and close normally: both marks must survive intact.
    std::fs::write(root.join("marks.json"), &original).unwrap();
    ok(h, json!({"type":"CloseProject"}));
    let disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    let ids: Vec<&str> = disk["marks"].as_array().unwrap().iter().map(|m| m["id"].as_str().unwrap()).collect();
    assert_eq!(ids, vec![a, b]);
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn transient_marks_write_block_never_strands_queued_render_or_allows_master() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r6-p1-04-deferred-render");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","150","--render-write-candidate"],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();

    // Queue B behind active render A, capture committed bytes AFTER both SetCard edits, then transiently break marks.json.
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.4,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.7,"render":true}));
    let original = std::fs::read(root.join("marks.json")).unwrap();
    std::fs::write(root.join("marks.json"), b"{broken").unwrap();

    let deadline = Instant::now() + Duration::from_secs(15);
    let mut saw_a = false;
    while !saw_a && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == a {
                saw_a = true;
            }
        }
        if !saw_a {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(saw_a);

    // StartMaster must be refused while B is deferred.
    let master_blocked = command(h, json!({"type":"StartMaster"}));
    assert_eq!(master_blocked["ok"], false, "{master_blocked}");

    // Repair marks.json (preserving B's denoise card) and verify polling resumes B cleanly.
    std::fs::write(root.join("marks.json"), &original).unwrap();
    let mut saw_b = false;
    let deadline2 = Instant::now() + Duration::from_secs(15);
    while !saw_b && Instant::now() < deadline2 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                assert_eq!(ev["ok"], true, "{ev}");
                saw_b = true;
            }
        }
        if !saw_b {
            std::thread::sleep(Duration::from_millis(60));
        }
    }
    assert!(saw_b, "deferred render B must resume after marks.json becomes writable");
    let cands: Value = serde_json::from_slice(&std::fs::read(root.join("candidates.json")).unwrap()).unwrap();
    let cand_b = cands["candidates"].as_array().unwrap().iter().find(|c| c["mark_id"] == b).expect("candidate B");
    assert_eq!(cand_b["chain"].as_array().unwrap().iter().find(|c| c["kind"] == "denoise").unwrap()["amount"], json!(0.7));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn detached_deferred_render_waits_for_marks_repair_across_close_and_switch() {
    let Some(py) = python() else { return };
    for do_switch in [false, true] {
        let dir = TempDir::new(if do_switch { "r7-p1-03-switch" } else { "r7-p1-03-close" });
        let root = &dir.0;
        let other = dir.0.join("other");
        make_project(root);
        if do_switch {
            make_project(&other);
        }
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
        let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","150","--render-write-candidate"],"poll_ms":0}).to_string()).unwrap();
        // SAFETY: headless handle destroyed below.
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
        let saved = std::fs::read(root.join("marks.json")).unwrap();
        std::fs::write(root.join("marks.json"), b"{broken").unwrap();

        let deadline = Instant::now() + Duration::from_secs(15);
        let mut saw_a = false;
        while !saw_a && Instant::now() < deadline {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == a {
                    saw_a = true;
                }
            }
            if !saw_a {
                std::thread::sleep(Duration::from_millis(15));
            }
        }
        assert!(saw_a);

        // Close or switch while marks.json is still corrupt: detached B must wait, not fail.
        if do_switch {
            ok(h, json!({"type":"OpenProject","dir":&other}));
        } else {
            ok(h, json!({"type":"CloseProject"}));
        }
        for _ in 0..3 {
            let evs = events(h);
            assert!(
                !evs.iter().any(|ev| ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b),
                "detached render B must not launch against corrupt marks.json: {evs:?}"
            );
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 1);

        // Repair marks.json; B must resume and produce its candidate.
        std::fs::write(root.join("marks.json"), &saved).unwrap();
        let mut saw_b = false;
        let deadline2 = Instant::now() + Duration::from_secs(15);
        while !saw_b && Instant::now() < deadline2 {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                    assert_eq!(ev["ok"], true, "{ev}");
                    saw_b = true;
                }
            }
            if !saw_b {
                std::thread::sleep(Duration::from_millis(60));
            }
        }
        assert!(saw_b, "detached B must complete after repair (switch={do_switch})");
        let cands: Value = serde_json::from_slice(&std::fs::read(root.join("candidates.json")).unwrap()).unwrap();
        let cand_b = cands["candidates"].as_array().unwrap().iter().find(|c| c["mark_id"] == b).expect("candidate B");
        assert_eq!(cand_b["chain"].as_array().unwrap().iter().find(|c| c["kind"] == "denoise").unwrap()["amount"], json!(0.8));
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn force_close_and_reopen_preserves_active_and_committed_queued_renders() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r7-p1-04-force-close");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","250"],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let c = ok(h, json!({"type":"MarkRange","start":0.8,"end":0.9}))["mark_id"].as_str().unwrap().to_string();
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.4,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.8,"render":true}));
    let saved = std::fs::read(root.join("marks.json")).unwrap();

    // Break marks.json and create an unrelated unsaved draft on C, then force close and reopen.
    std::fs::write(root.join("marks.json"), b"{broken").unwrap();
    ok(h, json!({"type":"SetNote","id":c,"note":"unsaved C"}));
    assert_eq!(command(h, json!({"type":"CloseProject"}))["ok"], false);
    ok(h, json!({"type":"CloseProject","force":true}));

    std::fs::write(root.join("marks.json"), &saved).unwrap();
    ok(h, json!({"type":"OpenProject","dir":root}));
    let st = ok(h, json!({"type":"GetAppState"}));
    assert_eq!(st["rendering_mark"], json!(a), "reopened song must keep active render A");
    assert_eq!(command(h, json!({"type":"StartMaster"}))["ok"], false);

    let mut done = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(15);
    while done.len() < 2 && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                assert_eq!(ev["ok"], true, "{ev}");
                done.push(ev["mark_id"].as_str().unwrap().to_string());
            }
        }
        if done.len() < 2 {
            std::thread::sleep(Duration::from_millis(25));
        }
    }
    assert_eq!(done, vec![a, b]);
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn fast_deferred_recovery_imports_waiting_ai_cleans_playback_and_notifies() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r7-p2-01-fast-recovery");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","100"],"poll_ms":500}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let wav = std::fs::read(root.join("audio.wav")).unwrap();
    std::fs::create_dir_all(root.join("candidates")).unwrap();
    std::fs::write(root.join("candidates/ca.wav"), &wav).unwrap();
    let cands = json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":a,"file":"candidates/ca.wav","label":"Fix A","created":"2026-12-20T00:00:00Z"}]});
    std::fs::write(root.join("candidates.json"), serde_json::to_vec(&cands).unwrap()).unwrap();
    std::thread::sleep(Duration::from_millis(550));
    let _ = events(h);
    ok(h, json!({"type":"SelectMark","id":a}));
    ok(h, json!({"type":"ListenTo","candidate":"ca","mark":a,"removed":false,"focus":true}));
    assert_ne!(ok(h, json!({"type":"GetAppState"}))["audio"]["active_slot"], json!(0));

    // Break marks.json and write a waiting AI entry X, then poll after regular interval.
    let mut repaired: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    repaired["marks"].as_array_mut().unwrap().retain(|m| m["id"] != a);
    std::fs::write(root.join("marks.json"), b"{broken").unwrap();
    let ai = json!({"schema_version":1,"marks":[{"id":"ai-x","start":1.35,"end":1.45,"kind":"noise","note":"from ai"}]});
    std::fs::write(root.join("ai_marks.json"), serde_json::to_vec(&ai).unwrap()).unwrap();
    std::thread::sleep(Duration::from_millis(550));
    let _ = events(h);
    assert_eq!(ok(h, json!({"type":"GetAppState"}))["marks_unreadable"], true);

    // Queue B (defers under marks_unreadable), repair marks.json removing A, then poll at 80 ms (< 500 ms).
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.6,"render":true}));
    std::fs::write(root.join("marks.json"), serde_json::to_vec(&repaired).unwrap()).unwrap();
    std::thread::sleep(Duration::from_millis(80));
    let evs = events(h);
    assert!(
        evs.iter().any(|ev| ev["type"] == "files_changed"
            && ev["files"].as_array().is_some_and(|arr| arr.iter().any(|f| f == "marks.json"))),
        "fast recovery must emit files_changed for marks.json: {evs:?}"
    );
    let st = ok(h, json!({"type":"GetAppState"}));
    assert_eq!(st["audio"]["active_slot"], json!(0), "removed A must stop playing on fast recovery");
    assert!(st["marks"].as_array().unwrap().iter().any(|m| m["id"] == "ai-x"), "waiting AI mark must import on fast recovery: {st}");
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn polled_external_delete_cleans_playback_before_next_select_or_checked_delete() {
    let dir = TempDir::new("r6-p2-01-ffi-vanished");
    let root = &dir.0;
    make_project(root);
    let config = CString::new(json!({"output":"headless","poll_ms":1}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let wav = std::fs::read(root.join("audio.wav")).unwrap();
    std::fs::create_dir_all(root.join("candidates")).unwrap();
    std::fs::write(root.join("candidates/ca.wav"), &wav).unwrap();
    let cands = json!({"schema_version":1,"candidates":[{"id":"ca","mark_id":a,"file":"candidates/ca.wav","label":"Fix A","created":"2026-12-20T00:00:00Z"}]});
    std::fs::write(root.join("candidates.json"), serde_json::to_vec(&cands).unwrap()).unwrap();
    std::thread::sleep(Duration::from_millis(10));
    let _ = events(h);
    ok(h, json!({"type":"SelectMark","id":a}));
    ok(h, json!({"type":"ListenTo","candidate":"ca","mark":a,"removed":false,"focus":true}));
    assert_ne!(ok(h, json!({"type":"GetAppState"}))["audio"]["active_slot"], json!(0));

    // Externally delete A, poll events, then select B -> B stays selected and A stops playing.
    let mut disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    disk["marks"].as_array_mut().unwrap().retain(|m| m["id"] != a);
    std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk).unwrap()).unwrap();
    std::thread::sleep(Duration::from_millis(10));
    let _ = events(h);
    let st_after_poll = ok(h, json!({"type":"GetAppState"}));
    assert_eq!(st_after_poll["audio"]["active_slot"], json!(0));

    ok(h, json!({"type":"SelectMark","id":b}));
    assert_eq!(ok(h, json!({"type":"GetAppState"}))["open_mark"]["id"], json!(b));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn future_runner_schema_with_unknown_fields_returns_unsupported_and_refuses_reset() {
    let dir = TempDir::new("r6-p2-02-future-runner-schema");
    let runners = dir.0.join("stem_runners.json");
    let config = CString::new(json!({"output":"headless","poll_ms":0,"stem_runners_path":runners}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };

    for payload in [
        r#"{"schema_version":2,"future":true,"runners":[]}"#,
        r#"{"schema_version":2,"runners":{"id":"x"}}"#,
    ] {
        std::fs::write(&runners, payload).unwrap();
        let list = command(h, json!({"type":"ListStemRunners"}));
        assert_eq!(list["ok"], false, "{payload}: {list}");
        assert_eq!(list["error"]["code"], "unsupported_schema_version", "{payload}: {list}");
        let reset = command(h, json!({"type":"ResetStemRunners"}));
        assert_eq!(reset["ok"], false, "{payload}: {reset}");
        assert_eq!(reset["error"]["code"], "unsupported_schema_version", "{payload}: {reset}");
        assert_eq!(std::fs::read_to_string(&runners).unwrap(), payload);
    }
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn settings_write_failures_propagate_errors_and_retry_unarchive() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r6-p2-04-settings-errors");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","150","--render-write-candidate"],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let cand_a = format!("cards-{a}");
    ok(h, json!({"type":"Archive","ids":[cand_a]}));

    // Corrupt app.json so settings mutations fail instead of reporting ok=true.
    std::fs::write(root.join("app.json"), b"{broken").unwrap();
    assert_eq!(command(h, json!({"type":"Archive","ids":[cand_a]}))["ok"], false);
    assert_eq!(command(h, json!({"type":"NudgeLyrics","delta":0.1}))["ok"], false);
    assert_eq!(command(h, json!({"type":"DismissFinding","id":"sib-1"}))["ok"], false);
    assert_eq!(command(h, json!({"type":"Undo"}))["ok"], false);

    // Start render while app.json is broken -> unarchive fails and queues retry, reporting unarchive_error.
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.5,"render":true}));
    let mut saw_err = false;
    let deadline = Instant::now() + Duration::from_secs(15);
    while !saw_err && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == a {
                assert!(ev.get("unarchive_error").is_some(), "expected unarchive_error in {ev}");
                saw_err = true;
            }
        }
        if !saw_err {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(saw_err);

    // Pending unarchive keeps live_jobs >= 1 even after CloseProject so idle renewal cannot drop it.
    ok(h, json!({"type":"CloseProject"}));
    assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 1);

    // Repair app.json with cards-a still archived; next poll must retry and unarchive it.
    let repaired = json!({"schema_version":1,"lyrics_offset":0.0,"archived_candidates":[cand_a]});
    std::fs::write(root.join("app.json"), serde_json::to_vec(&repaired).unwrap()).unwrap();
    let _ = events(h);
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
    let disk: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert!(disk.get("archived_candidates").is_none(), "pending unarchive must retry on poll: {disk}");
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn reopening_corrupt_marks_before_repair_keeps_committed_render() {
    let Some(py) = python() else { return };
    for poll_ms in [0u64, 1u64] {
        let dir = TempDir::new(&format!("r8-p1-02-reopen-corrupt-{poll_ms}"));
        let root = &dir.0;
        make_project(root);
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
        let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","150","--render-write-candidate"],"poll_ms":poll_ms}).to_string()).unwrap();
        // SAFETY: headless handle destroyed below.
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
        let saved = std::fs::read(root.join("marks.json")).unwrap();
        std::fs::write(root.join("marks.json"), b"{broken").unwrap();

        let deadline = Instant::now() + Duration::from_secs(15);
        let mut saw_a = false;
        while !saw_a && Instant::now() < deadline {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == a {
                    saw_a = true;
                }
            }
            if !saw_a {
                std::thread::sleep(Duration::from_millis(15));
            }
        }
        assert!(saw_a);

        // Close and reopen while marks.json is still corrupt: B must stay live across repeated reopens.
        ok(h, json!({"type":"CloseProject"}));
        assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 1);
        ok(h, json!({"type":"OpenProject","dir":root}));
        assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 1);
        assert_eq!(command(h, json!({"type":"StartMaster"}))["ok"], false);
        ok(h, json!({"type":"CloseProject"}));
        ok(h, json!({"type":"OpenProject","dir":root}));
        assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 1);

        // Repair marks.json; B must resume and produce its candidate.
        std::fs::write(root.join("marks.json"), &saved).unwrap();
        let mut saw_b = false;
        let deadline2 = Instant::now() + Duration::from_secs(15);
        while !saw_b && Instant::now() < deadline2 {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                    assert_eq!(ev["ok"], true, "{ev}");
                    saw_b = true;
                }
            }
            if !saw_b {
                std::thread::sleep(Duration::from_millis(60));
            }
        }
        assert!(saw_b, "reopened deferred render B must finish after repair (poll_ms={poll_ms})");
        let cands: Value = serde_json::from_slice(&std::fs::read(root.join("candidates.json")).unwrap()).unwrap();
        assert!(cands["candidates"].as_array().unwrap().iter().any(|c| c["mark_id"] == b));
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn force_close_and_switch_after_dirty_draft_retains_earlier_committed_render() {
    let Some(py) = python() else { return };
    for (do_switch, dirty_kind) in [(false, "card"), (false, "timing"), (false, "render"), (true, "card")] {
        let dir = TempDir::new(&format!("r8-p1-03-{do_switch}-{dirty_kind}"));
        let root = &dir.0;
        let other = dir.0.join("other");
        make_project(root);
        if do_switch {
            make_project(&other);
        }
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
        let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","200","--render-write-candidate"],"poll_ms":0}).to_string()).unwrap();
        // SAFETY: headless handle destroyed below.
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
        let c = ok(h, json!({"type":"MarkRange","start":0.8,"end":0.9}))["mark_id"].as_str().unwrap().to_string();
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.4,"render":true}));
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
        let saved = std::fs::read(root.join("marks.json")).unwrap();

        // Corrupt marks.json, create dirty edits on B plus an uncommitted render on C, then force close/switch.
        std::fs::write(root.join("marks.json"), b"{broken").unwrap();
        match dirty_kind {
            "card" => {
                ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.90,"render":false}));
            }
            "timing" => {
                ok(h, json!({"type":"SetMarkTiming","id":b,"start":0.52,"end":0.62}));
            }
            _ => {
                ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.90,"render":true}));
            }
        }
        ok(h, json!({"type":"SetCard","mark":c,"kind":"denoise","on":true,"amount":0.70,"render":true}));
        if do_switch {
            ok(h, json!({"type":"OpenProject","dir":&other,"force":true}));
        } else {
            ok(h, json!({"type":"CloseProject","force":true}));
        }
        std::fs::write(root.join("marks.json"), &saved).unwrap();

        let mut done = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(15);
        while done.len() < 2 && Instant::now() < deadline {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" {
                    assert_eq!(ev["ok"], true, "{ev}");
                    done.push(ev["mark_id"].as_str().unwrap().to_string());
                }
            }
            if done.len() < 2 {
                std::thread::sleep(Duration::from_millis(30));
            }
        }
        assert_eq!(done, vec![a, b.clone()], "committed B must finish for switch={do_switch} dirty={dirty_kind}");
        let cands: Value = serde_json::from_slice(&std::fs::read(root.join("candidates.json")).unwrap()).unwrap();
        let cand_b = cands["candidates"].as_array().unwrap().iter().find(|x| x["mark_id"] == b).expect("candidate B");
        assert_eq!(cand_b["chain"].as_array().unwrap().iter().find(|x| x["kind"] == "denoise").unwrap()["amount"], json!(0.8));
        assert!(!cands["candidates"].as_array().unwrap().iter().any(|x| x["mark_id"] == c), "uncommitted C must not render");
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn destroy_after_marks_repair_never_launches_deferred_render() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r8-p1-04-destroy-no-launch");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","100","--render-write-candidate"],"poll_ms":0}).to_string()).unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
    let saved = std::fs::read(root.join("marks.json")).unwrap();
    std::fs::write(root.join("marks.json"), b"{broken").unwrap();

    let deadline = Instant::now() + Duration::from_secs(15);
    let mut saw_a = false;
    while !saw_a && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == a {
                saw_a = true;
            }
        }
        if !saw_a {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(saw_a);
    assert!(ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() >= 1);

    // Repair marks.json and immediately destroy without polling: B must never launch after destroy.
    std::fs::write(root.join("marks.json"), &saved).unwrap();
    unsafe { aftertake_core_destroy(h) };
    std::thread::sleep(Duration::from_millis(600));
    assert!(!root.join("candidates").join(format!("cards-{b}.wav")).exists(), "destroy must not launch deferred render B");
    if let Ok(bytes) = std::fs::read(root.join("candidates.json")) {
        let cands: Value = serde_json::from_slice(&bytes).unwrap();
        let ids: Vec<&str> = cands["candidates"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|c| c["mark_id"].as_str())
            .collect();
        assert!(!ids.contains(&b.as_str()), "destroy must not launch deferred render B: {ids:?}");
    }
}

#[test]
fn cross_handle_explicit_archive_survives_stale_unarchive_retry() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r8-p2-01-cross-handle-archive");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let cfg = || CString::new(json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","80","--render-write-candidate"],"poll_ms":0}).to_string()).unwrap();
    let h1 = unsafe { aftertake_core_create(cfg().as_ptr(), std::ptr::null_mut()) };
    let h2 = unsafe { aftertake_core_create(cfg().as_ptr(), std::ptr::null_mut()) };

    ok(h1, json!({"type":"OpenProject","dir":root}));
    let b = ok(h1, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let cand_b = format!("cards-{b}");
    ok(h1, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.5,"render":true}));
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut done1 = false;
    while !done1 && Instant::now() < deadline {
        for ev in events(h1) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                done1 = true;
            }
        }
        if !done1 {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(done1);

    // Corrupt app.json, rerender B on H1 so unarchive fails and queues retry, then close H1.
    std::fs::write(root.join("app.json"), b"{broken").unwrap();
    ok(h1, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.6,"render":true}));
    let deadline2 = Instant::now() + Duration::from_secs(15);
    let mut saw_err = false;
    while !saw_err && Instant::now() < deadline2 {
        for ev in events(h1) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                assert!(ev.get("unarchive_error").is_some(), "{ev}");
                saw_err = true;
            }
        }
        if !saw_err {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(saw_err);
    assert_eq!(ok(h1, json!({"type":"GetState"}))["live_jobs"], json!(1));
    ok(h1, json!({"type":"CloseProject"}));

    // Repair app.json empty and explicitly archive cards-b from H2.
    std::fs::write(root.join("app.json"), br#"{"schema_version":1,"lyrics_offset":0.0}"#).unwrap();
    ok(h2, json!({"type":"OpenProject","dir":root}));
    ok(h2, json!({"type":"Archive","ids":[cand_b]}));

    // H1 polling must retire its stale retry without reversing H2's explicit archive.
    let _ = events(h1);
    assert_eq!(ok(h1, json!({"type":"GetState"}))["live_jobs"], json!(0));
    let disk: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert_eq!(disk["archived_candidates"], json!([cand_b]), "H1 stale retry must not undo H2 explicit archive: {disk}");

    unsafe { aftertake_core_destroy(h2) };
    unsafe { aftertake_core_destroy(h1) };
}

#[test]
fn rejected_delete_after_marks_repair_spawns_recovered_render_and_unblocks_master() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r9-p1-01-rejected-delete-spawns-b");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(
        json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","150","--render-write-candidate"],"poll_ms":0})
            .to_string(),
    )
    .unwrap();
    // SAFETY: headless handle destroyed below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let c = ok(h, json!({"type":"MarkRange","start":1.0,"end":1.1}))["mark_id"].as_str().unwrap().to_string();
    let rev_c = ok(h, json!({"type":"GetAppState"}))["marks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["id"] == c)
        .unwrap()["revision"]
        .as_str()
        .unwrap()
        .to_string();
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
    let saved = std::fs::read(root.join("marks.json")).unwrap();
    std::fs::write(root.join("marks.json"), b"{broken").unwrap();

    let deadline = Instant::now() + Duration::from_secs(15);
    let mut saw_a = false;
    while !saw_a && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == a {
                saw_a = true;
            }
        }
        if !saw_a {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(saw_a);
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(1));

    // Restore marks.json and immediately reject checked DeleteMarks([C]) BEFORE polling again.
    std::fs::write(root.join("marks.json"), &saved).unwrap();
    let del = command(h, json!({"type":"DeleteMarks","ids":[c],"expected_revisions":{c.clone():rev_c}}));
    assert_eq!(del["ok"], false, "{del}");
    assert_eq!(del["error"]["code"], "invalid_argument", "{del}");

    let mut b_done = 0usize;
    let deadline2 = Instant::now() + Duration::from_secs(15);
    while b_done == 0 && Instant::now() < deadline2 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                assert_eq!(ev["ok"], true, "{ev}");
                b_done += 1;
            }
        }
        if b_done == 0 {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    assert_eq!(b_done, 1, "recovered render B must run once even when DeleteMarks returns an error");
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
    let disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    let disk_ids: Vec<&str> = disk["marks"].as_array().unwrap().iter().filter_map(|m| m["id"].as_str()).collect();
    assert_eq!(disk_ids, vec![a.as_str(), b.as_str(), c.as_str()]);
    let cands: Value = serde_json::from_slice(&std::fs::read(root.join("candidates.json")).unwrap()).unwrap();
    let cand_ids: Vec<&str> = cands["candidates"].as_array().unwrap().iter().filter_map(|x| x["mark_id"].as_str()).collect();
    assert!(cand_ids.contains(&b.as_str()), "{cand_ids:?}");

    ok(h, json!({"type":"StartMaster"}));
    assert!(until_done(h, 30).iter().any(|e| e["app"] == "master" && e["ok"] == true));
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn discarding_failed_delete_preserves_committed_queued_render() {
    let Some(py) = python() else { return };
    let cases: &[(&str, bool, bool)] = &[
        ("redo-close-corrupt", false, false),
        ("direct-switch-corrupt", true, false),
        #[cfg(unix)]
        ("redo-close-ro", false, true),
        #[cfg(unix)]
        ("redo-switch-ro", true, true),
        #[cfg(unix)]
        ("direct-close-ro", false, true),
    ];
    for &(label, do_switch, use_ro_dir) in cases {
        let use_direct = label.starts_with("direct-");
        let dir = TempDir::new(&format!("r9-p1-02-{label}"));
        let root = &dir.0;
        let other = dir.0.join("other");
        make_project(root);
        if do_switch {
            make_project(&other);
        }
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
        let config = CString::new(
            json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","250","--render-write-candidate"],"poll_ms":0})
                .to_string(),
        )
        .unwrap();
        // SAFETY: headless handle destroyed below.
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
        let c = ok(h, json!({"type":"MarkRange","start":1.0,"end":1.1}))["mark_id"].as_str().unwrap().to_string();
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
        let rev_b_after_card = ok(h, json!({"type":"GetAppState"}))["marks"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["id"] == b)
            .unwrap()["revision"]
            .as_str()
            .unwrap()
            .to_string();
        if !use_direct {
            ok(h, json!({"type":"DeleteMarks","ids":[b],"expected_revisions":{b.clone():rev_b_after_card}}));
            assert_eq!(ok(h, json!({"type":"Undo"}))["done"], true);
        }
        let saved = std::fs::read(root.join("marks.json")).unwrap();
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(2), "{label}");

        #[cfg(unix)]
        let orig_mode = {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(root).unwrap().permissions().mode();
            if use_ro_dir {
                std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o555)).unwrap();
            }
            mode
        };
        if !use_ro_dir {
            std::fs::write(root.join("marks.json"), b"{broken").unwrap();
        }
        if use_direct {
            ok(h, json!({"type":"DeleteMark","id":b}));
        } else {
            assert_eq!(ok(h, json!({"type":"Redo"}))["done"], true, "{label}");
        }
        assert_eq!(command(h, json!({"type":"CloseProject","force":false}))["ok"], false, "{label}");
        if do_switch {
            ok(h, json!({"type":"OpenProject","dir":&other,"force":true}));
        } else {
            ok(h, json!({"type":"CloseProject","force":true}));
        }
        #[cfg(unix)]
        if use_ro_dir {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root, std::fs::Permissions::from_mode(orig_mode)).unwrap();
        }
        if !use_ro_dir {
            std::fs::write(root.join("marks.json"), &saved).unwrap();
        }

        let mut done = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(15);
        while done.len() < 2 && Instant::now() < deadline {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" {
                    assert_eq!(ev["ok"], true, "{label}: {ev}");
                    done.push(ev["mark_id"].as_str().unwrap().to_string());
                }
            }
            if done.len() < 2 {
                std::thread::sleep(Duration::from_millis(25));
            }
        }
        assert_eq!(done, vec![a.clone(), b.clone()], "{label}: committed B must finish after discarding failed delete");
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0), "{label}");
        let disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
        let disk_ids: Vec<&str> = disk["marks"].as_array().unwrap().iter().filter_map(|m| m["id"].as_str()).collect();
        assert_eq!(disk_ids, vec![a.as_str(), b.as_str(), c.as_str()], "{label}");
        unsafe { aftertake_core_destroy(h) };
    }

    // Persisted-delete control: when deletion succeeds, B does not render and disk is AC.
    let dir = TempDir::new("r9-p1-02-persisted-delete-control");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(
        json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","250","--render-write-candidate"],"poll_ms":0})
            .to_string(),
    )
    .unwrap();
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let c = ok(h, json!({"type":"MarkRange","start":1.0,"end":1.1}))["mark_id"].as_str().unwrap().to_string();
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
    let rev_b = ok(h, json!({"type":"GetAppState"}))["marks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["id"] == b)
        .unwrap()["revision"]
        .as_str()
        .unwrap()
        .to_string();
    ok(h, json!({"type":"DeleteMarks","ids":[b],"expected_revisions":{b.clone():rev_b}}));
    ok(h, json!({"type":"CloseProject","force":true}));
    let mut done = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(15);
    while done.is_empty() && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                done.push(ev["mark_id"].as_str().unwrap().to_string());
            }
        }
        if done.is_empty() {
            std::thread::sleep(Duration::from_millis(25));
        }
    }
    std::thread::sleep(Duration::from_millis(450));
    for ev in events(h) {
        if ev["type"] == "engine_done" && ev["app"] == "render" {
            done.push(ev["mark_id"].as_str().unwrap().to_string());
        }
    }
    assert_eq!(done, vec![a.clone()]);
    let disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    let disk_ids: Vec<&str> = disk["marks"].as_array().unwrap().iter().filter_map(|m| m["id"].as_str()).collect();
    assert_eq!(disk_ids, vec![a.as_str(), c.as_str()]);
    unsafe { aftertake_core_destroy(h) };
}

#[cfg(unix)]
#[test]
fn discarding_failed_delete_with_poll_preserves_committed_queued_render() {
    use std::os::unix::fs::PermissionsExt;
    let Some(py) = python() else { return };
    for do_switch in [false, true] {
        let label = if do_switch { "switch" } else { "close" };
        let dir = TempDir::new(&format!("r12-p1-4-poll-{label}"));
        let root = &dir.0;
        let other = dir.0.join("other");
        make_project(root);
        if do_switch {
            make_project(&other);
        }
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
        let config = CString::new(
            json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","750","--render-write-candidate"],"poll_ms":5})
                .to_string(),
        )
        .unwrap();
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
        let c = ok(h, json!({"type":"MarkRange","start":1.0,"end":1.1}))["mark_id"].as_str().unwrap().to_string();
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.80,"render":true}));
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(2), "{label}");

        let orig_mode = std::fs::metadata(root).unwrap().permissions().mode();
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o555)).unwrap();
        ok(h, json!({"type":"DeleteMark","id":b}));
        assert_eq!(command(h, json!({"type":"CloseProject","force":false}))["ok"], false, "{label}");

        // Edit only C's note in-place while sibling temp creation stays denied.
        let marks_path = root.join("marks.json");
        let mut disk: Value = serde_json::from_slice(&std::fs::read(&marks_path).unwrap()).unwrap();
        disk["marks"].as_array_mut().unwrap().iter_mut().find(|m| m["id"] == c).unwrap()["note"] = json!("external-c");
        std::fs::write(&marks_path, serde_json::to_vec(&disk).unwrap()).unwrap();
        let mut polled_c = false;
        let poll_deadline = Instant::now() + Duration::from_secs(2);
        while !polled_c && Instant::now() < poll_deadline {
            for ev in events(h) {
                if ev["type"] == "files_changed" {
                    let _ = ev;
                }
            }
            if let Some(note) = ok(h, json!({"type":"GetAppState"}))["marks"]
                .as_array()
                .and_then(|arr| arr.iter().find(|m| m["id"] == c))
                .and_then(|m| m["note"].as_str())
            {
                if note == "external-c" {
                    polled_c = true;
                }
            }
            if !polled_c {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        assert!(polled_c, "{label}: poll must observe C's external note update");
        if do_switch {
            ok(h, json!({"type":"OpenProject","dir":&other,"force":true}));
        } else {
            ok(h, json!({"type":"CloseProject","force":true}));
        }
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(orig_mode)).unwrap();

        let mut done = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(15);
        while done.len() < 2 && Instant::now() < deadline {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" {
                    assert_eq!(ev["ok"], true, "{label}: {ev}");
                    done.push(ev["mark_id"].as_str().unwrap().to_string());
                }
            }
            if done.len() < 2 {
                std::thread::sleep(Duration::from_millis(25));
            }
        }
        assert_eq!(done, vec![a.clone(), b.clone()], "{label}: committed B must still complete after poll + discard");
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0), "{label}");
        let after: Value = serde_json::from_slice(&std::fs::read(&marks_path).unwrap()).unwrap();
        let ids: Vec<&str> = after["marks"].as_array().unwrap().iter().filter_map(|m| m["id"].as_str()).collect();
        assert_eq!(ids, vec![a.as_str(), b.as_str(), c.as_str()], "{label}");
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn discarding_dirty_rerender_of_active_mark_does_not_repeat_active_render() {
    let Some(py) = python() else { return };
    let modes: &[bool] = &[
        false,
        #[cfg(unix)]
        true,
    ];
    for &use_ro_dir in modes {
        let dir = TempDir::new(&format!("r9-p2-01-dirty-active-{use_ro_dir}"));
        let root = &dir.0;
        make_project(root);
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
        let config = CString::new(
            json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","250","--render-write-candidate"],"poll_ms":0})
                .to_string(),
        )
        .unwrap();
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
        let saved = std::fs::read(root.join("marks.json")).unwrap();
        #[cfg(unix)]
        let orig_mode = {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(root).unwrap().permissions().mode();
            if use_ro_dir {
                std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o555)).unwrap();
            }
            mode
        };
        if !use_ro_dir {
            std::fs::write(root.join("marks.json"), b"{broken").unwrap();
        }
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.90,"render":true}));
        ok(h, json!({"type":"CloseProject","force":true}));
        #[cfg(unix)]
        if use_ro_dir {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root, std::fs::Permissions::from_mode(orig_mode)).unwrap();
        }
        if !use_ro_dir {
            std::fs::write(root.join("marks.json"), &saved).unwrap();
        }

        let mut done = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(15);
        while done.is_empty() && Instant::now() < deadline {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" {
                    assert_eq!(ev["ok"], true, "{ev}");
                    done.push(ev["mark_id"].as_str().unwrap().to_string());
                }
            }
            if done.is_empty() {
                std::thread::sleep(Duration::from_millis(25));
            }
        }
        std::thread::sleep(Duration::from_millis(500));
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                done.push(ev["mark_id"].as_str().unwrap().to_string());
            }
        }
        assert_eq!(done, vec![a], "discarded dirty rerender of active A must not repeat A (ro={use_ro_dir})");
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
        unsafe { aftertake_core_destroy(h) };
    }

    // Positive control: a committed follow-up rerender of A (.90) DOES run even if a later .95 draft fails to save.
    let dir = TempDir::new("r9-p2-01-committed-followup");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(
        json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","250","--render-write-candidate"],"poll_ms":0})
            .to_string(),
    )
    .unwrap();
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.90,"render":true}));
    let saved = std::fs::read(root.join("marks.json")).unwrap();
    std::fs::write(root.join("marks.json"), b"{broken").unwrap();
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.95,"render":true}));
    ok(h, json!({"type":"CloseProject","force":true}));
    std::fs::write(root.join("marks.json"), &saved).unwrap();

    let mut done = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(15);
    while done.len() < 2 && Instant::now() < deadline {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                done.push((
                    ev["mark_id"].as_str().unwrap().to_string(),
                    ev["ok"].as_bool().unwrap_or(false),
                ));
            }
        }
        if done.len() < 2 {
            std::thread::sleep(Duration::from_millis(25));
        }
    }
    assert_eq!(done.len(), 2, "{done:?}");
    assert_eq!(done[0].0, a);
    assert_eq!(done[1], (a.clone(), true), "committed followup 0.90 must succeed: {done:?}");
    let cands: Value = serde_json::from_slice(&std::fs::read(root.join("candidates.json")).unwrap()).unwrap();
    let cand_a = cands["candidates"].as_array().unwrap().iter().find(|x| x["mark_id"] == a).expect("candidate A");
    assert_eq!(cand_a["chain"].as_array().unwrap().iter().find(|x| x["kind"] == "denoise").unwrap()["amount"], json!(0.9));
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn closed_link_rearchive_rotates_token_and_blocks_stale_unarchive_retry() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r9-p2-02-closed-rearchive");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(
        json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","80","--render-write-candidate"],"poll_ms":0})
            .to_string(),
    )
    .unwrap();
    let h1 = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h1, json!({"type":"OpenProject","dir":root}));
    let b = ok(h1, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let cand_b = format!("cards-{b}");
    ok(h1, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.5,"render":true}));
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut done1 = false;
    while !done1 && Instant::now() < deadline {
        for ev in events(h1) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                done1 = true;
            }
        }
        if !done1 {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(done1);
    ok(h1, json!({"type":"Archive","ids":[cand_b]}));
    let saved_app = std::fs::read(root.join("app.json")).unwrap();
    let before_json: Value = serde_json::from_slice(&saved_app).unwrap();
    let old_tok = before_json["archive_tokens"][&cand_b].as_str().unwrap().to_string();

    // Corrupt app.json and rerender B on H1 so unarchive fails and queues a retry bound to old_tok.
    std::fs::write(root.join("app.json"), b"{broken").unwrap();
    ok(h1, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.6,"render":true}));
    let deadline2 = Instant::now() + Duration::from_secs(15);
    let mut saw_err = false;
    while !saw_err && Instant::now() < deadline2 {
        for ev in events(h1) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                assert!(ev.get("unarchive_error").is_some(), "{ev}");
                saw_err = true;
            }
        }
        if !saw_err {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(saw_err);
    assert_eq!(ok(h1, json!({"type":"GetState"}))["live_jobs"], json!(1));
    ok(h1, json!({"type":"CloseProject"}));

    // Restore app.json with old_tok and perform an explicit closed Link re-archive.
    std::fs::write(root.join("app.json"), &saved_app).unwrap();
    let req = serde_json::from_value(json!({
        "client_id": "phone",
        "ops": [{"op_id": "rearch-b", "type": "archive_candidate", "mark_id": b, "candidate_id": cand_b}]
    }))
    .unwrap();
    let resp = aftertake_core::link::ops::apply_closed(root, &req).unwrap().unwrap();
    assert_eq!(resp.receipts[0].status, "applied");
    let mid_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    let new_tok = mid_json["archive_tokens"][&cand_b].as_str().unwrap().to_string();
    assert_ne!(new_tok, old_tok, "closed re-archive must rotate token");
    assert_eq!(mid_json["archived_candidates"], json!([cand_b]));

    // Polling H1 must retire its stale retry without unarchiving cards-B.
    let _ = events(h1);
    assert_eq!(ok(h1, json!({"type":"GetState"}))["live_jobs"], json!(0));
    let after_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert_eq!(after_json["archived_candidates"], json!([cand_b]), "stale retry must not undo closed re-archive: {after_json}");
    unsafe { aftertake_core_destroy(h1) };
}

#[test]
fn detached_and_live_renders_skip_replaced_or_duplicated_mark_and_keep_archived_wav() {
    let Some(py) = python() else { return };
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let wait_done = |h: *mut AfterTakeCoreHandle, expect_min: usize| -> Vec<Value> {
        let mut done = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(15);
        while (done.len() < expect_min || ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() > 0)
            && Instant::now() < deadline
        {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" {
                    done.push(ev);
                }
            }
            if done.len() < expect_min || ok(h, json!({"type":"GetState"}))["live_jobs"].as_u64().unwrap() > 0 {
                std::thread::sleep(Duration::from_millis(20));
            }
        }
        std::thread::sleep(Duration::from_millis(200));
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                done.push(ev);
            }
        }
        done
    };

    // 1. Detached queue cases: replace-other, adopt, duplicate.
    for case in ["replace-other", "adopt", "duplicate"] {
        let dir = TempDir::new(&format!("r10-detach-{case}"));
        let root = &dir.0;
        make_project(root);
        let config = CString::new(
            json!({"output":"headless","engine_program":py,"engine_args":[&fake,"--render-delay-ms","180","--render-write-candidate"],"poll_ms":0})
                .to_string(),
        )
        .unwrap();
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
        let cand_b = format!("cards-{b}");
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.52,"render":true}));
        assert_eq!(wait_done(h, 1).len(), 1);
        let wav_b = root.join("candidates").join(format!("{cand_b}.wav"));
        assert!(wav_b.exists());
        ok(h, json!({"type":"Archive","ids":[cand_b]}));
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.64,"render":true}));
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.83,"render":true}));
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(2));
        ok(h, json!({"type":"CloseProject"}));

        if case == "duplicate" {
            let mut disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
            let mut dup = disk["marks"].as_array().unwrap().iter().find(|m| m["id"] == b).unwrap().clone();
            dup["start"] = json!(1.6);
            dup["end"] = json!(1.7);
            dup["kind"] = json!("other");
            disk["marks"].as_array_mut().unwrap().insert(0, dup);
            std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk).unwrap()).unwrap();
        } else {
            let req = serde_json::from_value(json!({
                "client_id": "phone",
                "ops": [
                    {"op_id": "del-b", "type": "delete_mark", "mark_id": b},
                    {"op_id": "add-b", "type": "add_mark", "mark_id": b, "start": 1.6, "end": 1.7, "kind": "other", "note": "replacement"}
                ]
            }))
            .unwrap();
            let resp = aftertake_core::link::ops::apply_closed(root, &req).unwrap().unwrap();
            assert_eq!(resp.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);
        }
        if case == "adopt" {
            ok(h, json!({"type":"OpenProject","dir":root}));
        }
        let done = wait_done(h, 1);
        let rendered_ids: Vec<&str> = done.iter().filter_map(|e| e["mark_id"].as_str()).collect();
        assert_eq!(rendered_ids, vec![a.as_str()], "detached {case} must skip replaced/duplicated B");
        assert!(wav_b.exists(), "detached {case} must preserve archived WAV");
        let app_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
        assert_eq!(app_json["archived_candidates"], json!([cand_b]), "detached {case} must preserve archive");
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0), "detached {case}");
        unsafe { aftertake_core_destroy(h) };
    }

    // 2. Live cases: external replacement, duplicate, queued, queued-poll, plus no-extern control.
    for case in ["external", "duplicate", "queued", "queued-poll", "no-extern"] {
        let dir = TempDir::new(&format!("r10-live-{case}"));
        let root = &dir.0;
        make_project(root);
        let poll_ms = if case == "queued-poll" { 1 } else { 0 };
        let config = CString::new(
            json!({"output":"headless","engine_program":py,"engine_args":[&fake,"--render-delay-ms","180","--render-write-candidate"],"poll_ms":poll_ms})
                .to_string(),
        )
        .unwrap();
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
        let cand_b = format!("cards-{b}");
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.52,"render":true}));
        assert_eq!(wait_done(h, 1).len(), 1);
        let wav_b = root.join("candidates").join(format!("{cand_b}.wav"));
        assert!(wav_b.exists());
        ok(h, json!({"type":"Archive","ids":[cand_b]}));
        if case.starts_with("queued") {
            ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.57,"render":true}));
            ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.83,"render":true}));
        }
        if case != "no-extern" {
            let mut disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
            let marks = disk["marks"].as_array_mut().unwrap();
            let idx = marks.iter().position(|m| m["id"] == b).unwrap();
            if case == "duplicate" {
                let mut dup = marks[idx].clone();
                dup["start"] = json!(0.33);
                dup["end"] = json!(0.43);
                dup["kind"] = json!("other");
                marks.insert(idx, dup);
            } else {
                marks[idx]["start"] = json!(1.6);
                marks[idx]["end"] = json!(1.7);
                marks[idx]["kind"] = json!("other");
                marks[idx]["chain"] = Value::Null;
            }
            std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk).unwrap()).unwrap();
        }
        if case == "queued-poll" {
            std::thread::sleep(Duration::from_millis(20));
        }
        if !case.starts_with("queued") {
            ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.83,"render":true}));
        }
        let expect_min = if case == "no-extern" || case.starts_with("queued") { 1 } else { 0 };
        let done = wait_done(h, expect_min);
        let rendered_ids: Vec<&str> = done.iter().filter_map(|e| e["mark_id"].as_str()).collect();
        let app_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
        if case == "no-extern" {
            assert_eq!(rendered_ids, vec![b.as_str()]);
            assert!(app_json.get("archived_candidates").is_none());
        } else if case.starts_with("queued") {
            assert_eq!(rendered_ids, vec![a.as_str()], "live {case} must skip replaced B");
            assert!(wav_b.exists(), "live {case} must keep archived WAV");
            assert_eq!(app_json["archived_candidates"], json!([cand_b]), "live {case} must preserve archive");
        } else {
            assert!(rendered_ids.is_empty(), "live {case} must not render replaced/duplicated B: {rendered_ids:?}");
            assert!(wav_b.exists(), "live {case} must keep archived WAV");
            assert_eq!(app_json["archived_candidates"], json!([cand_b]), "live {case} must preserve archive");
        }
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0), "live {case}");
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn real_engine_unrelated_save_and_delete_preserve_archived_wav_of_replaced_queued_mark() {
    let Some(py) = engine_python() else { return };
    for op in ["set-note", "checked-delete"] {
        let dir = TempDir::new(&format!("r11-p1-1-{op}"));
        let root = &dir.0;
        make_project(root);
        let config = CString::new(
            json!({
                "output": "headless",
                "engine_program": py,
                "engine_args": ["-c", "from aftertake_engine.cli import main; raise SystemExit(main())"],
                "poll_ms": 0
            })
            .to_string(),
        )
        .unwrap();
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.3}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.8}))["mark_id"].as_str().unwrap().to_string();
        let c = ok(h, json!({"type":"MarkRange","start":1.0,"end":1.2}))["mark_id"].as_str().unwrap().to_string();
        let cand_b = format!("cards-{b}");
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.52,"render":true}));
        let deadline1 = Instant::now() + Duration::from_secs(30);
        let mut init_done = false;
        while !init_done && Instant::now() < deadline1 {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                    assert_eq!(ev["ok"], true, "{ev}");
                    init_done = true;
                }
            }
            if !init_done {
                std::thread::sleep(Duration::from_millis(20));
            }
        }
        assert!(init_done);
        let cands_before: Value = serde_json::from_slice(&std::fs::read(root.join("candidates.json")).unwrap()).unwrap();
        let rel_b = cands_before["candidates"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["id"] == cand_b)
            .unwrap()["file"]
            .as_str()
            .unwrap()
            .to_string();
        let wav_b = root.join(&rel_b);
        assert!(wav_b.exists());
        ok(h, json!({"type":"Archive","ids":[cand_b]}));
        let rev_c = ok(h, json!({"type":"GetAppState"}))["marks"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["id"] == c)
            .unwrap()["revision"]
            .as_str()
            .unwrap()
            .to_string();

        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.57,"render":true}));
        ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.83,"render":true}));

        let mut disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
        let marks = disk["marks"].as_array_mut().unwrap();
        let idx = marks.iter().position(|m| m["id"] == b).unwrap();
        marks[idx]["start"] = json!(1.6);
        marks[idx]["end"] = json!(1.7);
        marks[idx]["kind"] = json!("other");
        marks[idx]["chain"] = Value::Null;
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk).unwrap()).unwrap();

        if op == "set-note" {
            ok(h, json!({"type":"SetNote","id":a,"note":"unrelated"}));
        } else {
            ok(h, json!({"type":"DeleteMarks","ids":[c],"expected_revisions":{c.clone():rev_c}}));
        }

        let mut done = Vec::new();
        let deadline2 = Instant::now() + Duration::from_secs(30);
        while Instant::now() < deadline2 {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" {
                    done.push(ev["mark_id"].as_str().unwrap().to_string());
                }
            }
            if !done.is_empty() && ok(h, json!({"type":"GetState"}))["live_jobs"] == json!(0) {
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert_eq!(done, vec![a], "op={op} must render only A");
        assert!(wav_b.exists(), "op={op} must keep archived WAV");
        let app_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
        assert_eq!(app_json["archived_candidates"], json!([cand_b]), "op={op} must preserve archive");
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn real_engine_active_render_refuses_closed_link_replacement_and_preserves_wav() {
    let Some(py) = engine_python() else { return };
    let dir = TempDir::new("r11-p1-2-active-replace");
    let root = &dir.0;
    make_project(root);
    let config = CString::new(
        json!({
            "output": "headless",
            "engine_program": py,
            "engine_args": ["-c", "from aftertake_engine.cli import main; raise SystemExit(main())"],
            "poll_ms": 0
        })
        .to_string(),
    )
    .unwrap();
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.8}))["mark_id"].as_str().unwrap().to_string();
    let cand_b = format!("cards-{b}");
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.52,"render":true}));
    let deadline1 = Instant::now() + Duration::from_secs(30);
    let mut init_done = false;
    while !init_done && Instant::now() < deadline1 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                assert_eq!(ev["ok"], true, "{ev}");
                init_done = true;
            }
        }
        if !init_done {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    assert!(init_done);
    let cands_before: Value = serde_json::from_slice(&std::fs::read(root.join("candidates.json")).unwrap()).unwrap();
    let rel_b = cands_before["candidates"]
        .as_array()
        .unwrap()
        .iter()
        .find(|x| x["id"] == cand_b)
        .unwrap()["file"]
        .as_str()
        .unwrap()
        .to_string();
    let wav_b = root.join(&rel_b);
    assert!(wav_b.exists());
    ok(h, json!({"type":"Archive","ids":[cand_b]}));

    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.83,"render":true}));
    ok(h, json!({"type":"CloseProject"}));
    let req = serde_json::from_value(json!({
        "client_id": "phone",
        "ops": [
            {"op_id": "del-b", "type": "delete_mark", "mark_id": b},
            {"op_id": "add-b", "type": "add_mark", "mark_id": b, "start": 1.6, "end": 1.7, "kind": "other"}
        ]
    }))
    .unwrap();
    let resp = aftertake_core::link::ops::apply_closed(root, &req).unwrap().unwrap();
    assert_eq!(resp.receipts.iter().map(|r| r.status.as_str()).collect::<Vec<_>>(), ["applied", "applied"]);

    let deadline2 = Instant::now() + Duration::from_secs(30);
    let mut saw_done = None;
    while saw_done.is_none() && Instant::now() < deadline2 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                saw_done = Some(ev);
            }
        }
        if saw_done.is_none() {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    let done = saw_done.expect("active render completion");
    assert_eq!(done["ok"], false, "replaced mark must be rejected by real engine: {done}");
    assert!(wav_b.exists(), "previous archived WAV must remain on disk");
    let app_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert_eq!(app_json["archived_candidates"], json!([cand_b]), "archive must remain intact");
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn detached_queued_render_preserves_newer_closed_link_rearchive() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r11-p2-2-detached-rearchive");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(
        json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","180","--render-write-candidate"],"poll_ms":0})
            .to_string(),
    )
    .unwrap();
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let cand_b = format!("cards-{b}");
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.52,"render":true}));
    let deadline1 = Instant::now() + Duration::from_secs(15);
    let mut init_done = false;
    while !init_done && Instant::now() < deadline1 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                init_done = true;
            }
        }
        if !init_done {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(init_done);
    ok(h, json!({"type":"Archive","ids":[cand_b]}));
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.57,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.83,"render":true}));
    ok(h, json!({"type":"CloseProject"}));
    let req = serde_json::from_value(json!({
        "client_id": "phone",
        "ops": [{"op_id": "rearch-b", "type": "archive_candidate", "mark_id": b, "candidate_id": cand_b}]
    }))
    .unwrap();
    let resp = aftertake_core::link::ops::apply_closed(root, &req).unwrap().unwrap();
    assert_eq!(resp.receipts[0].status, "applied");

    let mut done = Vec::new();
    let deadline2 = Instant::now() + Duration::from_secs(15);
    while done.len() < 2 && Instant::now() < deadline2 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                assert_eq!(ev["ok"], true, "{ev}");
                done.push(ev["mark_id"].as_str().unwrap().to_string());
            }
        }
        if done.len() < 2 {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    assert_eq!(done, vec![a, b]);
    let app_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert_eq!(app_json["archived_candidates"], json!([cand_b]), "detached dispatch must not undo newer rearchive");
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn detached_render_rejects_default_chain_amount_or_keep_change() {
    let Some(py) = python() else { return };
    for field in ["amount", "keep"] {
        let dir = TempDir::new(&format!("r11-p2-3-{field}"));
        let root = &dir.0;
        make_project(root);
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
        let config = CString::new(
            json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","180","--render-write-candidate"],"poll_ms":0})
                .to_string(),
        )
        .unwrap();
        let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
        ok(h, json!({"type":"OpenProject","dir":root}));
        let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
        let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.8}))["mark_id"].as_str().unwrap().to_string();
        // Queue B with chain: null (default noise chain) behind active A.
        ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.55,"render":true}));
        ok(h, json!({"type":"ResetCards","mark":b}));
        ok(h, json!({"type":"CloseProject"}));

        let mut disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
        let target = disk["marks"].as_array_mut().unwrap().iter_mut().find(|m| m["id"] == b).unwrap();
        if field == "amount" {
            target["amount"] = json!("hard");
        } else {
            target["keep"] = json!(["melody"]);
        }
        std::fs::write(root.join("marks.json"), serde_json::to_vec(&disk).unwrap()).unwrap();

        ok(h, json!({"type":"OpenProject","dir":root}));
        let mut done = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(15);
        while Instant::now() < deadline {
            for ev in events(h) {
                if ev["type"] == "engine_done" && ev["app"] == "render" {
                    done.push(ev["mark_id"].as_str().unwrap().to_string());
                }
            }
            if !done.is_empty() && ok(h, json!({"type":"GetState"}))["live_jobs"] == json!(0) {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        std::thread::sleep(Duration::from_millis(250));
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                done.push(ev["mark_id"].as_str().unwrap().to_string());
            }
        }
        assert_eq!(done, vec![a], "field={field}: changed default-chain input must drop queued B");
        assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
        unsafe { aftertake_core_destroy(h) };
    }
}

#[test]
fn live_queued_render_preserves_newer_closed_link_rearchive() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r12-p2-1-live-rearchive");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(
        json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","250","--render-write-candidate"],"poll_ms":0})
            .to_string(),
    )
    .unwrap();
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let cand_b = format!("cards-{b}");
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.52,"render":true}));
    let deadline1 = Instant::now() + Duration::from_secs(15);
    let mut init_done = false;
    while !init_done && Instant::now() < deadline1 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                init_done = true;
            }
        }
        if !init_done {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(init_done);
    ok(h, json!({"type":"Archive","ids":[cand_b]}));
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.57,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.83,"render":true}));

    // Keep the handle open with poll_ms=0; rearchive B through closed Link and edit A's note on disk.
    let req = serde_json::from_value(json!({
        "client_id": "phone",
        "ops": [{"op_id": "rearch-live-b", "type": "archive_candidate", "mark_id": b, "candidate_id": cand_b}]
    }))
    .unwrap();
    let resp = aftertake_core::link::ops::apply_closed(root, &req).unwrap().unwrap();
    assert_eq!(resp.receipts[0].status, "applied");
    let marks_path = root.join("marks.json");
    let mut disk: Value = serde_json::from_slice(&std::fs::read(&marks_path).unwrap()).unwrap();
    disk["marks"].as_array_mut().unwrap().iter_mut().find(|m| m["id"] == a).unwrap()["note"] = json!("external-a");
    std::fs::write(&marks_path, serde_json::to_vec(&disk).unwrap()).unwrap();

    let mut done = Vec::new();
    let deadline2 = Instant::now() + Duration::from_secs(15);
    while done.len() < 2 && Instant::now() < deadline2 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                assert_eq!(ev["ok"], true, "{ev}");
                done.push(ev["mark_id"].as_str().unwrap().to_string());
            }
        }
        if done.len() < 2 {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    assert_eq!(done, vec![a, b]);
    let app_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert_eq!(app_json["archived_candidates"], json!([cand_b]), "live dequeued render must not undo newer rearchive");
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn discarded_draft_never_transfers_archive_token_to_committed_render() {
    let Some(py) = python() else { return };
    let dir = TempDir::new("r13-p2-4-discarded-draft-token");
    let root = &dir.0;
    make_project(root);
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/helpers/fake_engine.py");
    let config = CString::new(
        json!({"output":"headless","engine_program":py,"engine_args":[fake,"--render-delay-ms","180","--render-write-candidate"],"poll_ms":0})
            .to_string(),
    )
    .unwrap();
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let cand_b = format!("cards-{b}");
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.52,"render":true}));
    let deadline1 = Instant::now() + Duration::from_secs(15);
    let mut init_done = false;
    while !init_done && Instant::now() < deadline1 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" && ev["mark_id"] == b {
                init_done = true;
            }
        }
        if !init_done {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    assert!(init_done);
    ok(h, json!({"type":"Archive","ids":[cand_b]}));
    ok(h, json!({"type":"SetCard","mark":a,"kind":"denoise","on":true,"amount":0.57,"render":true}));
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.83,"render":true}));
    let saved_marks = std::fs::read(root.join("marks.json")).unwrap();

    // Rearchive B via closed Link, break marks.json, create an uncommitted draft render on B, then force-close and repair.
    let req = serde_json::from_value(json!({
        "client_id": "phone",
        "ops": [{"op_id": "rearch-b", "type": "archive_candidate", "mark_id": b, "candidate_id": cand_b}]
    }))
    .unwrap();
    let resp = aftertake_core::link::ops::apply_closed(root, &req).unwrap().unwrap();
    assert_eq!(resp.receipts[0].status, "applied");
    std::fs::write(root.join("marks.json"), b"{broken").unwrap();
    ok(h, json!({"type":"SetCard","mark":b,"kind":"denoise","on":true,"amount":0.90,"render":true}));
    ok(h, json!({"type":"CloseProject","force":true}));
    std::fs::write(root.join("marks.json"), &saved_marks).unwrap();

    let mut done = Vec::new();
    let deadline2 = Instant::now() + Duration::from_secs(15);
    while done.len() < 2 && Instant::now() < deadline2 {
        for ev in events(h) {
            if ev["type"] == "engine_done" && ev["app"] == "render" {
                assert_eq!(ev["ok"], true, "{ev}");
                done.push(ev["mark_id"].as_str().unwrap().to_string());
            }
        }
        if done.len() < 2 {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    assert_eq!(done, vec![a, b]);
    let app_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert_eq!(app_json["archived_candidates"], json!([cand_b]), "discarded draft token must not leak to committed render B");
    assert_eq!(ok(h, json!({"type":"GetState"}))["live_jobs"], json!(0));
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn archive_undo_skips_externally_rearchived_candidate_and_undoes_unaffected() {
    let dir = TempDir::new("r13-p2-5-archive-undo-token");
    let root = &dir.0;
    make_project(root);
    let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let a = ok(h, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(h, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let ca = format!("cards-{a}");
    let cb = format!("cards-{b}");
    std::fs::create_dir_all(root.join("candidates")).unwrap();
    std::fs::write(root.join("candidates").join(format!("{ca}.wav")), b"wav").unwrap();
    std::fs::write(root.join("candidates").join(format!("{cb}.wav")), b"wav").unwrap();
    std::fs::write(
        root.join("candidates.json"),
        serde_json::to_vec(&json!({
            "schema_version": 1,
            "candidates": [
                {"id": ca, "mark_id": a, "file": format!("candidates/{ca}.wav"), "label": "Fix A", "created": "2026-12-27T00:00:00Z"},
                {"id": cb, "mark_id": b, "file": format!("candidates/{cb}.wav"), "label": "Fix B", "created": "2026-12-27T00:00:00Z"}
            ]
        }))
        .unwrap(),
    )
    .unwrap();
    ok(h, json!({"type":"CloseProject"}));
    ok(h, json!({"type":"OpenProject","dir":root}));
    ok(h, json!({"type":"Archive","ids":[ca, cb]}));

    // Closed Link re-archives only ca, advancing its token while cb keeps the original token.
    let req = serde_json::from_value(json!({
        "client_id": "phone",
        "ops": [{"op_id": "rearch-ca", "type": "archive_candidate", "mark_id": a, "candidate_id": ca}]
    }))
    .unwrap();
    assert_eq!(aftertake_core::link::ops::apply_closed(root, &req).unwrap().unwrap().receipts[0].status, "applied");

    ok(h, json!({"type":"Undo"}));
    let app_json: Value = serde_json::from_slice(&std::fs::read(root.join("app.json")).unwrap()).unwrap();
    assert_eq!(app_json["archived_candidates"], json!([ca]), "rearchived ca stays archived while unaffected cb is undone");
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn runner_schema_whole_number_forms_match_contract() {
    let dir = TempDir::new("r13-p2-7-runner-whole-schema");
    let runners = dir.0.join("stem_runners.json");
    let config = CString::new(json!({"output":"headless","poll_ms":0,"stem_runners_path":runners}).to_string()).unwrap();
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };

    for future in [r#"{"schema_version":2.0,"runners":[]}"#, r#"{"schema_version":2e0,"runners":[]}"#] {
        std::fs::write(&runners, future).unwrap();
        let list = command(h, json!({"type":"ListStemRunners"}));
        assert_eq!(list["ok"], false, "{future}: {list}");
        assert_eq!(list["error"]["code"], "unsupported_schema_version", "{future}: {list}");
        let reset = command(h, json!({"type":"ResetStemRunners"}));
        assert_eq!(reset["ok"], false, "{future}: {reset}");
        assert_eq!(reset["error"]["code"], "unsupported_schema_version", "{future}: {reset}");
        assert_eq!(std::fs::read_to_string(&runners).unwrap(), future);
    }

    for valid in [r#"{"schema_version":1.0,"runners":[]}"#, r#"{"schema_version":1e0,"runners":[]}"#] {
        std::fs::write(&runners, valid).unwrap();
        let list = ok(h, json!({"type":"ListStemRunners"}));
        assert_eq!(list["runners"], json!([]));
        let reset = command(h, json!({"type":"ResetStemRunners"}));
        assert_eq!(reset["ok"], false, "{valid}: {reset}");
        assert!(
            reset["error"]["message"].as_str().unwrap_or("").contains("stem_runners_repaired"),
            "{valid}: {reset}"
        );
        assert_eq!(std::fs::read_to_string(&runners).unwrap(), valid);
    }

    for corrupt in [r#"{"schema_version":1.5,"runners":[]}"#, "{not-json"] {
        std::fs::write(&runners, corrupt).unwrap();
        let list = command(h, json!({"type":"ListStemRunners"}));
        assert_eq!(list["ok"], false, "{corrupt}: {list}");
        assert_eq!(list["error"]["code"], "decode", "{corrupt}: {list}");
        let reset = ok(h, json!({"type":"ResetStemRunners"}));
        let backup = reset["backup"].as_str().unwrap();
        assert_eq!(std::fs::read_to_string(backup).unwrap(), corrupt);
        assert!(!runners.exists());
    }
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn r15_idle_edit_write_error_and_conflict_recovery() {
    let make_handle = || {
        let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
        // SAFETY: valid config string destroyed before the test exits.
        unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) }
    };
    let make_polling_handle = || {
        let config = CString::new(json!({"output":"headless","poll_ms":10}).to_string()).unwrap();
        // SAFETY: valid config string destroyed before the test exits.
        unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) }
    };
    let wait_marks_changed = |h: *mut AfterTakeCoreHandle| {
        let mut saw_marks = false;
        for _ in 0..17 {
            if events(h).iter().any(|e| {
                e["type"] == "files_changed"
                    && e["files"].as_array().is_some_and(|fs| fs.iter().any(|f| f == "marks.json"))
            }) {
                saw_marks = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(15));
        }
        assert!(saw_marks, "expected files_changed event containing marks.json");
    };
    let read_marks = |root: &Path| -> Value {
        serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap()
    };

    // Case 1: Single-writer blocked write sets marks_write_failed, refuses close, and saves after repair.
    let d1 = TempDir::new("r15-single-write-err");
    let r1 = d1.0.join("song");
    make_project(&r1);
    let h1 = make_handle();
    ok(h1, json!({"type":"OpenProject","dir":r1}));
    let a1 = ok(h1, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let lock1 = r1.join(".app-write.lock");
    let _ = std::fs::remove_file(&lock1);
    std::fs::create_dir(&lock1).unwrap();
    ok(h1, json!({"type":"SetNote","id":a1,"note":"important memo"}));
    let st1 = ok(h1, json!({"type":"GetAppState"}));
    assert_eq!(st1["marks_write_failed"], true);
    assert_eq!(st1["marks_unreadable"], false);
    assert_eq!(st1["marks_conflict_unsaved"], false);
    refused(h1, json!({"type":"CloseProject"}), "io");
    std::fs::remove_dir(&lock1).unwrap();
    ok(h1, json!({"type":"CloseProject"}));
    assert_eq!(read_marks(&r1)["marks"][0]["note"], "important memo");
    unsafe { aftertake_core_destroy(h1) };

    // Case 2: Two-handle conflict + immediate close preserves disk timing, refuses silent close, and keeps memo in MarksRecovery.
    let d2 = TempDir::new("r15-conflict-close");
    let r2 = d2.0.join("song");
    make_project(&r2);
    let ha = make_handle();
    ok(ha, json!({"type":"OpenProject","dir":r2}));
    let a2 = ok(ha, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let hb = make_handle();
    ok(hb, json!({"type":"OpenProject","dir":r2}));
    let lock2 = r2.join(".app-write.lock");
    let _ = std::fs::remove_file(&lock2);
    std::fs::create_dir(&lock2).unwrap();
    ok(ha, json!({"type":"SetNote","id":a2,"note":"important memo"}));
    std::fs::remove_dir(&lock2).unwrap();
    ok(hb, json!({"type":"SetMarkTiming","id":a2,"start":0.2,"end":0.3}));
    refused(ha, json!({"type":"CloseProject"}), "io");
    let sta = ok(ha, json!({"type":"GetAppState"}));
    assert_eq!(sta["marks_conflict_unsaved"], true);
    let rec = ok(ha, json!({"type":"MarksRecovery"}));
    assert_eq!(rec["file"]["marks"][0]["note"], "important memo");
    assert_eq!(read_marks(&r2)["marks"][0]["start"], 0.2);
    ok(ha, json!({"type":"CloseProject","force":true}));
    assert_eq!(read_marks(&r2)["marks"][0]["start"], 0.2);
    unsafe { aftertake_core_destroy(ha); aftertake_core_destroy(hb) };

    // Case 3: Two-handle conflict + poll before close keeps marks_conflict_unsaved and recoverable draft across unrelated status changes.
    let d3 = TempDir::new("r15-conflict-poll");
    let r3 = d3.0.join("song");
    make_project(&r3);
    let ha3 = make_polling_handle();
    ok(ha3, json!({"type":"OpenProject","dir":r3}));
    let a3 = ok(ha3, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let hb3 = make_handle();
    ok(hb3, json!({"type":"OpenProject","dir":r3}));
    let lock3 = r3.join(".app-write.lock");
    let _ = std::fs::remove_file(&lock3);
    std::fs::create_dir(&lock3).unwrap();
    ok(ha3, json!({"type":"SetNote","id":a3,"note":"important memo"}));
    std::fs::remove_dir(&lock3).unwrap();
    ok(hb3, json!({"type":"SetMarkTiming","id":a3,"start":0.2,"end":0.3}));
    wait_marks_changed(ha3);
    ok(ha3, json!({"type":"RequestCopied"}));
    let sta3 = ok(ha3, json!({"type":"GetAppState"}));
    assert_eq!(sta3["marks_conflict_unsaved"], true);
    let rec3 = ok(ha3, json!({"type":"MarksRecovery"}));
    assert_eq!(rec3["file"]["marks"][0]["note"], "important memo");
    refused(ha3, json!({"type":"CloseProject"}), "io");
    ok(ha3, json!({"type":"CloseProject","force":true}));
    assert_eq!(read_marks(&r3)["marks"][0]["start"], 0.2);
    unsafe { aftertake_core_destroy(ha3); aftertake_core_destroy(hb3) };

    // Case 4: Non-conflicting external edit merges cleanly and clears failure flags.
    let d4 = TempDir::new("r15-non-conflict");
    let r4 = d4.0.join("song");
    make_project(&r4);
    let ha4 = make_polling_handle();
    ok(ha4, json!({"type":"OpenProject","dir":r4}));
    let a4 = ok(ha4, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b4 = ok(ha4, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let hb4 = make_handle();
    ok(hb4, json!({"type":"OpenProject","dir":r4}));
    let lock4 = r4.join(".app-write.lock");
    let _ = std::fs::remove_file(&lock4);
    std::fs::create_dir(&lock4).unwrap();
    ok(ha4, json!({"type":"SetNote","id":a4,"note":"memo-a"}));
    std::fs::remove_dir(&lock4).unwrap();
    ok(hb4, json!({"type":"SetNote","id":b4,"note":"memo-b"}));
    wait_marks_changed(ha4);
    let sta4 = ok(ha4, json!({"type":"GetAppState"}));
    assert_eq!(sta4["marks_write_failed"], false);
    assert_eq!(sta4["marks_conflict_unsaved"], false);
    ok(ha4, json!({"type":"CloseProject"}));
    let final_marks = read_marks(&r4);
    assert_eq!(final_marks["marks"][0]["note"], "memo-a");
    assert_eq!(final_marks["marks"][1]["note"], "memo-b");
    unsafe { aftertake_core_destroy(ha4); aftertake_core_destroy(hb4) };

    // Case 5: DeleteMarks on an untouched mark preserves the pre-merge conflict draft for another mark.
    let d5 = TempDir::new("r15-delete-conflict");
    let r5 = d5.0.join("song");
    make_project(&r5);
    let ha5 = make_handle();
    ok(ha5, json!({"type":"OpenProject","dir":r5}));
    let a5 = ok(ha5, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b5 = ok(ha5, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let st5_init = ok(ha5, json!({"type":"GetAppState"}));
    let rev_b5 = st5_init["marks"].as_array().unwrap()
        .iter().find(|m| m["id"] == b5).unwrap()["revision"].as_str().unwrap().to_string();
    let hb5 = make_handle();
    ok(hb5, json!({"type":"OpenProject","dir":r5}));
    let lock5 = r5.join(".app-write.lock");
    let _ = std::fs::remove_file(&lock5);
    std::fs::create_dir(&lock5).unwrap();
    ok(ha5, json!({"type":"SetNote","id":a5,"note":"important memo"}));
    std::fs::remove_dir(&lock5).unwrap();
    ok(hb5, json!({"type":"SetMarkTiming","id":a5,"start":0.2,"end":0.3}));
    ok(ha5, json!({"type":"DeleteMarks","ids":[b5],"expected_revisions":{b5.clone():rev_b5}}));
    let sta5 = ok(ha5, json!({"type":"GetAppState"}));
    assert_eq!(sta5["marks_conflict_unsaved"], true);
    let rec5 = ok(ha5, json!({"type":"MarksRecovery"}));
    assert_eq!(rec5["file"]["marks"].as_array().unwrap().iter().find(|m| m["id"] == a5).unwrap()["note"], "important memo");
    refused(ha5, json!({"type":"CloseProject"}), "io");
    ok(ha5, json!({"type":"CloseProject","force":true}));
    let final5 = read_marks(&r5);
    assert_eq!(final5["marks"].as_array().unwrap().len(), 1);
    assert_eq!(final5["marks"][0]["id"], a5);
    assert_eq!(final5["marks"][0]["start"], 0.2);
    unsafe { aftertake_core_destroy(ha5); aftertake_core_destroy(hb5) };
}

#[test]
fn stem_load_peaks_and_mix_state() {
    let dir = TempDir::new("stem-mix-peaks");
    let root = dir.0.join("song");
    make_project(&root);
    let stems_dir = root.join("stems");
    std::fs::create_dir_all(&stems_dir).unwrap();
    let tone: Vec<f32> = (0..48000).flat_map(|i| [0.4 * (i as f32 * 2.0 * std::f32::consts::PI * 220.0 / 48000.0).sin(); 2]).collect();
    wav::write_i16(&stems_dir.join("vocals.wav"), 2, 48000, &tone).unwrap();
    wav::write_i16(&stems_dir.join("other.wav"), 2, 48000, &tone.iter().map(|v| v * 0.25).collect::<Vec<_>>()).unwrap();
    std::fs::write(
        root.join("stems.json"),
        serde_json::to_vec(&json!({
            "schema_version": 1,
            "generation": "gen-1",
            "source": {"provider": "local-onnx", "mode": "vocals"},
            "parts": [
                {"part": "vocals", "name": "Vocals", "file": "stems/vocals.wav", "fix": true, "pitch_ok": true},
                {"part": "other", "name": "Other", "file": "stems/other.wav", "fix": false, "pitch_ok": false}
            ]
        }))
        .unwrap(),
    )
    .unwrap();
    std::fs::write(
        root.join("marks.json"),
        serde_json::to_vec(&json!({
            "schema_version": 1,
            "marks": [{"id":"m1","start":0.2,"end":0.8,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}]
        }))
        .unwrap(),
    )
    .unwrap();
    std::fs::write(
        root.join("candidates.json"),
        serde_json::to_vec(&json!({
            "schema_version": 1,
            "candidates": [{"id":"c1","label":"Fix 1","file":"candidates/c1.wav","mark_id":"m1","region":[0.0,1.0]}]
        }))
        .unwrap(),
    )
    .unwrap();
    let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
    // SAFETY: valid config string destroyed before the test exits.
    let handle = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(handle, json!({"type":"OpenProject","dir":root}));
    let loaded = ok(handle, json!({"type":"LoadStem","index":0,"path":"stems/vocals.wav"}));
    assert!(loaded["seconds"].as_f64().unwrap() > 0.9);
    assert!(!loaded["min"].as_array().unwrap().is_empty());
    assert_eq!(loaded["min"].as_array().unwrap().len(), loaded["max"].as_array().unwrap().len());
    ok(handle, json!({"type":"LoadStem","index":1,"path":"stems/other.wav"}));
    ok(handle, json!({"type":"SetStemMix","solo":[0],"mute":[1]}));
    let st = ok(handle, json!({"type":"GetAppState"}));
    assert_eq!(st["stems"]["parts"].as_array().unwrap().len(), 2);
    assert_eq!(st["stems"]["parts"][0]["part"], "vocals");
    assert_eq!(st["stems"]["parts"][0]["fix"], true);
    assert_eq!(st["stems"]["loaded"], json!([0, 1]));
    assert_eq!(st["stems"]["solo"], json!([0]));
    assert_eq!(st["stems"]["mute"], json!([1]));
    ok(handle, json!({"type":"SelectMark","id":"m1"}));
    ok(handle, json!({"type":"ListenTo","candidate":"c1","mark":"m1","removed":false}));
    let st_fix = ok(handle, json!({"type":"GetAppState"}));
    assert_ne!(st_fix["audio"]["active_slot"], 0);
    assert_eq!(st_fix["stems"]["solo"], json!([]));
    assert_eq!(st_fix["stems"]["mute"], json!([]));
    ok(handle, json!({"type":"SetStemMix","solo":[0],"mute":[]}));
    let st_solo = ok(handle, json!({"type":"GetAppState"}));
    assert_eq!(st_solo["audio"]["active_slot"], 0);
    assert_eq!(st_solo["stems"]["solo"], json!([0]));
    unsafe { aftertake_core_destroy(handle) };
}

#[test]
fn r16_export_choice_guards() {
    let Some(py) = engine_python() else { return };
    let make_handle = |engine_py: &Path| {
        let config = CString::new(json!({
            "output": "headless",
            "poll_ms": 0,
            "engine_program": engine_py,
            "engine_args": ["-m", "aftertake_engine.cli"],
        }).to_string()).unwrap();
        // SAFETY: valid config string destroyed before test exits.
        unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) }
    };
    let setup = |root: &Path| {
        make_project(root);
        std::fs::write(
            root.join("marks.json"),
            serde_json::to_vec(&json!({
                "schema_version": 1,
                "marks": [
                    {"id":"m1","start":0.2,"end":0.8,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""},
                    {"id":"m2","start":1.0,"end":1.4,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}
                ]
            })).unwrap(),
        ).unwrap();
        std::fs::write(
            root.join("candidates.json"),
            serde_json::to_vec(&json!({
                "schema_version": 1,
                "candidates": [{"id":"c1","label":"Fix 1","file":"candidates/c1.wav","mark_id":"m1","region":[0.0,1.0]}]
            })).unwrap(),
        ).unwrap();
    };

    // 1. Blocked-write Choose + external conflict on same mark refuses StartMaster export.
    let d1 = TempDir::new("r16-exp-conflict");
    let r1 = d1.0.join("song");
    let out1 = d1.0.join("out");
    std::fs::create_dir_all(&out1).unwrap();
    setup(&r1);
    let ha = make_handle(&py);
    let hb = make_handle(&py);
    ok(ha, json!({"type":"OpenProject","dir":r1}));
    ok(hb, json!({"type":"OpenProject","dir":r1}));
    let lock1 = r1.join(".app-write.lock");
    let _ = std::fs::remove_file(&lock1);
    std::fs::create_dir(&lock1).unwrap();
    ok(ha, json!({"type":"Choose","mark":"m1","candidate":"c1"}));
    let st_dialog = ok(ha, json!({"type":"GetAppState"}));
    assert_eq!(st_dialog["marks_write_failed"], true);
    assert_eq!(st_dialog["chosen_fixes"].as_array().unwrap().len(), 1);
    std::fs::remove_dir(&lock1).unwrap();
    ok(hb, json!({"type":"SetNote","id":"m1","note":"external memo"}));
    let err1 = command(ha, json!({
        "type": "StartMaster",
        "export_folder": out1,
        "expected_settings": st_dialog["master_settings"],
        "expected_choices": st_dialog["chosen_fixes"],
    }));
    assert_eq!(err1["ok"], false, "{err1}");
    assert!(err1["error"]["message"].as_str().unwrap_or("").contains("master_choices_changed"), "{err1}");
    assert!(std::fs::read_dir(&out1).unwrap().next().is_none());
    unsafe { aftertake_core_destroy(ha); aftertake_core_destroy(hb) };

    // 2. No prior write failure: external KeepOriginal after dialog snapshot refuses export AND preview.
    let d2 = TempDir::new("r16-exp-nofail");
    let r2 = d2.0.join("song");
    let out2 = d2.0.join("out");
    std::fs::create_dir_all(&out2).unwrap();
    setup(&r2);
    let ha2 = make_handle(&py);
    ok(ha2, json!({"type":"OpenProject","dir":r2}));
    ok(ha2, json!({"type":"Choose","mark":"m1","candidate":"c1"}));
    let st2 = ok(ha2, json!({"type":"GetAppState"}));
    assert_eq!(st2["marks_write_failed"], false);
    let hb2 = make_handle(&py);
    ok(hb2, json!({"type":"OpenProject","dir":r2}));
    ok(hb2, json!({"type":"KeepOriginal","mark":"m1"}));
    for export_folder in [json!(out2), Value::Null] {
        let err2 = command(ha2, json!({
            "type": "StartMaster",
            "export_folder": export_folder,
            "expected_settings": st2["master_settings"],
            "expected_choices": st2["chosen_fixes"],
        }));
        assert_eq!(err2["ok"], false, "{err2}");
        assert!(err2["error"]["message"].as_str().unwrap_or("").contains("master_choices_changed"), "{err2}");
    }
    assert!(std::fs::read_dir(&out2).unwrap().next().is_none());
    unsafe { aftertake_core_destroy(ha2); aftertake_core_destroy(hb2) };

    // 3. Control: unrelated edit to m2 succeeds and exports c1.
    let d3 = TempDir::new("r16-exp-control");
    let r3 = d3.0.join("song");
    let out3 = d3.0.join("out");
    std::fs::create_dir_all(&out3).unwrap();
    setup(&r3);
    let ha3 = make_handle(&py);
    let hb3 = make_handle(&py);
    ok(ha3, json!({"type":"OpenProject","dir":r3}));
    ok(hb3, json!({"type":"OpenProject","dir":r3}));
    ok(ha3, json!({"type":"Choose","mark":"m1","candidate":"c1"}));
    let st3 = ok(ha3, json!({"type":"GetAppState"}));
    ok(hb3, json!({"type":"SetNote","id":"m2","note":"unrelated"}));
    let started = ok(ha3, json!({
        "type": "StartMaster",
        "export_folder": out3,
        "expected_settings": st3["master_settings"],
        "expected_choices": st3["chosen_fixes"],
    }));
    let seen = until_done(ha3, 60);
    assert!(seen.iter().any(|e| e["app"] == "master" && e["job"] == started["job"] && e["ok"] == true), "{seen:?}");
    let export_dir = std::fs::read_dir(&out3).unwrap().next().unwrap().unwrap().path();
    let exported: Value = serde_json::from_slice(&std::fs::read(export_dir.join("aftertake.json")).unwrap()).unwrap();
    let serialized = exported.to_string();
    assert!(serialized.contains("\"c1\""), "{serialized}");
    unsafe { aftertake_core_destroy(ha3); aftertake_core_destroy(hb3) };
}

#[test]
fn r16_multi_conflict_recovery() {
    let make_handle = || {
        let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
        // SAFETY: valid config string destroyed before test exits.
        unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) }
    };
    let d = TempDir::new("r16-multi-conflict");
    let root = d.0.join("song");
    make_project(&root);
    let ha = make_handle();
    let hb = make_handle();
    ok(ha, json!({"type":"OpenProject","dir":root}));
    let a = ok(ha, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    let b = ok(ha, json!({"type":"MarkRange","start":0.5,"end":0.6}))["mark_id"].as_str().unwrap().to_string();
    let c = ok(ha, json!({"type":"MarkRange","start":1.0,"end":1.1}))["mark_id"].as_str().unwrap().to_string();
    ok(hb, json!({"type":"OpenProject","dir":root}));
    let lock = root.join(".app-write.lock");

    // Conflict A
    let _ = std::fs::remove_file(&lock);
    std::fs::create_dir(&lock).unwrap();
    ok(ha, json!({"type":"SetNote","id":a,"note":"memo A"}));
    std::fs::remove_dir(&lock).unwrap();
    ok(hb, json!({"type":"SetMarkTiming","id":a,"start":0.2,"end":0.3}));
    refused(ha, json!({"type":"CloseProject"}), "io");

    // Write-blocked edit on B must be visible in MarksRecovery alongside conflict A.
    let _ = std::fs::remove_file(&lock);
    std::fs::create_dir(&lock).unwrap();
    ok(ha, json!({"type":"SetNote","id":b,"note":"memo B"}));
    let rec_mid = ok(ha, json!({"type":"MarksRecovery"}))["file"]["marks"].as_array().unwrap().clone();
    assert_eq!(rec_mid.iter().find(|m| m["id"] == a).unwrap()["note"], "memo A");
    assert_eq!(rec_mid.iter().find(|m| m["id"] == b).unwrap()["note"], "memo B");

    // Conflict B keeps both memo A and memo B.
    std::fs::remove_dir(&lock).unwrap();
    ok(hb, json!({"type":"SetMarkTiming","id":b,"start":0.7,"end":0.8}));
    refused(ha, json!({"type":"CloseProject"}), "io");
    let rec_after = ok(ha, json!({"type":"MarksRecovery"}))["file"]["marks"].as_array().unwrap().clone();
    assert_eq!(rec_after.iter().find(|m| m["id"] == a).unwrap()["note"], "memo A");
    assert_eq!(rec_after.iter().find(|m| m["id"] == b).unwrap()["note"], "memo B");

    // Checked delete conflict on C preserves earlier A and B conflicts too.
    let st_c = ok(ha, json!({"type":"GetAppState"}));
    let rev_c = st_c["marks"].as_array().unwrap().iter().find(|m| m["id"] == c).unwrap()["revision"].as_str().unwrap().to_string();
    let _ = std::fs::remove_file(&lock);
    std::fs::create_dir(&lock).unwrap();
    ok(ha, json!({"type":"SetNote","id":a,"note":"memo A2"}));
    std::fs::remove_dir(&lock).unwrap();
    ok(hb, json!({"type":"SetNote","id":c,"note":"ext C"}));
    let rev_c2 = ok(hb, json!({"type":"GetAppState"}))["marks"].as_array().unwrap().iter().find(|m| m["id"] == c).unwrap()["revision"].as_str().unwrap().to_string();
    assert_ne!(rev_c, rev_c2);
    // hb changed C, so DeleteMarks rejects with marks_changed and reconciles while preserving memo A2 & B!
    refused(ha, json!({"type":"DeleteMarks","ids":[c],"expected_revisions":{c.clone():rev_c}}), "invalid_argument");
    let rec_del = ok(ha, json!({"type":"MarksRecovery"}))["file"]["marks"].as_array().unwrap().clone();
    assert_eq!(rec_del.iter().find(|m| m["id"] == a).unwrap()["note"], "memo A2");
    assert_eq!(rec_del.iter().find(|m| m["id"] == b).unwrap()["note"], "memo B");
    unsafe { aftertake_core_destroy(ha); aftertake_core_destroy(hb) };
}

#[test]
fn r16_unreadable_moved_keeps_conflict_draft() {
    let make_handle = |poll_ms: u64| {
        let config = CString::new(json!({"output":"headless","poll_ms":poll_ms}).to_string()).unwrap();
        // SAFETY: valid config string destroyed before test exits.
        unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) }
    };
    let wait_marks_changed = |h: *mut AfterTakeCoreHandle| {
        let mut saw = false;
        for _ in 0..30 {
            if events(h).iter().any(|e| {
                e["type"] == "files_changed"
                    && e["files"].as_array().is_some_and(|fs| fs.iter().any(|f| f == "marks.json"))
            }) {
                saw = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(15));
        }
        assert!(saw, "expected files_changed for marks.json");
    };

    let d = TempDir::new("r16-unreadable-moved");
    let root = d.0.join("song");
    let other = d.0.join("other");
    make_project(&root);
    make_project(&other);
    let ha = make_handle(10);
    let hb = make_handle(0);
    ok(ha, json!({"type":"OpenProject","dir":root}));
    let a = ok(ha, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    ok(hb, json!({"type":"OpenProject","dir":root}));
    let lock = root.join(".app-write.lock");
    let _ = std::fs::remove_file(&lock);
    std::fs::create_dir(&lock).unwrap();
    ok(ha, json!({"type":"SetNote","id":a,"note":"memo A"}));
    std::fs::remove_dir(&lock).unwrap();
    ok(hb, json!({"type":"SetMarkTiming","id":a,"start":0.2,"end":0.3}));
    refused(ha, json!({"type":"CloseProject"}), "io");
    std::fs::write(root.join("marks.json"), "{bad").unwrap();
    wait_marks_changed(ha);
    let st = ok(ha, json!({"type":"GetAppState"}));
    assert_eq!(st["marks_unreadable"], true);
    assert_eq!(st["marks_conflict_unsaved"], true);
    std::fs::rename(root.join("marks.json"), root.join("moved.json")).unwrap();
    refused(ha, json!({"type":"CloseProject"}), "io");
    refused(ha, json!({"type":"OpenProject","dir":other}), "io");
    let rec = ok(ha, json!({"type":"MarksRecovery"}))["file"]["marks"].as_array().unwrap().clone();
    assert_eq!(rec.iter().find(|m| m["id"] == a).unwrap()["note"], "memo A");
    ok(ha, json!({"type":"CloseProject","force":true}));
    unsafe { aftertake_core_destroy(ha); aftertake_core_destroy(hb) };

    // Clean unreadable file moved aside still closes normally.
    let dc = TempDir::new("r16-unreadable-clean");
    let rc = dc.0.join("song");
    make_project(&rc);
    let hc = make_handle(10);
    ok(hc, json!({"type":"OpenProject","dir":rc}));
    ok(hc, json!({"type":"MarkRange","start":0.1,"end":0.2}));
    std::fs::write(rc.join("marks.json"), "{bad").unwrap();
    wait_marks_changed(hc);
    std::fs::rename(rc.join("marks.json"), rc.join("moved.json")).unwrap();
    ok(hc, json!({"type":"CloseProject"}));
    unsafe { aftertake_core_destroy(hc) };
}

#[test]
fn r16_stem_generation_invalidation_and_session() {
    let dir = TempDir::new("r16-stem-gen");
    let root = dir.0.join("song");
    make_project(&root);
    let stems_dir = root.join("stems");
    std::fs::create_dir_all(&stems_dir).unwrap();
    let loud: Vec<f32> = (0..48000).flat_map(|i| [0.4 * (i as f32 * 2.0 * std::f32::consts::PI * 220.0 / 48000.0).sin(); 2]).collect();
    let quiet: Vec<f32> = loud.iter().map(|v| v * 0.25).collect();
    wav::write_i16(&stems_dir.join("vocals.wav"), 2, 48000, &loud).unwrap();
    wav::write_i16(&stems_dir.join("other.wav"), 2, 48000, &quiet).unwrap();
    std::fs::write(
        root.join("stems.json"),
        serde_json::to_vec(&json!({
            "schema_version": 1,
            "generation": "gen-1",
            "source": {"provider": "local-onnx", "mode": "vocals"},
            "parts": [
                {"part": "vocals", "name": "Vocals", "file": "stems/vocals.wav", "fix": true, "pitch_ok": true},
                {"part": "other", "name": "Other", "file": "stems/other.wav", "fix": false, "pitch_ok": false}
            ]
        })).unwrap(),
    ).unwrap();
    std::fs::write(
        root.join("marks.json"),
        serde_json::to_vec(&json!({
            "schema_version": 1,
            "marks": [{"id":"m1","start":0.2,"end":0.8,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}]
        })).unwrap(),
    ).unwrap();
    std::fs::write(
        root.join("candidates.json"),
        serde_json::to_vec(&json!({
            "schema_version": 1,
            "candidates": [{"id":"c1","label":"Fix 1","file":"candidates/c1.wav","mark_id":"m1","region":[0.0,1.0]}]
        })).unwrap(),
    ).unwrap();
    let config = CString::new(json!({"output":"headless","poll_ms":10}).to_string()).unwrap();
    // SAFETY: valid config string destroyed before test exits.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    ok(h, json!({"type":"OpenProject","dir":root}));
    let lv = ok(h, json!({"type":"LoadStem","index":0,"path":"stems/vocals.wav"}));
    let lo = ok(h, json!({"type":"LoadStem","index":1,"path":"stems/other.wav"}));
    assert!((lv["top"].as_f64().unwrap() - 0.4).abs() < 0.01);
    assert!((lo["top"].as_f64().unwrap() - 0.1).abs() < 0.01);
    ok(h, json!({"type":"SetStemMix","solo":[0],"mute":[1]}));
    let sess: Value = serde_json::from_slice(&std::fs::read(root.join("session.json")).unwrap()).unwrap();
    assert_eq!(sess["solo_stems"], json!(["vocals"]));
    assert_eq!(sess["muted_stems"], json!(["other"]));

    // Switching to a fix clears solo/mute in session.json too.
    ok(h, json!({"type":"SelectMark","id":"m1"}));
    ok(h, json!({"type":"ListenTo","candidate":"c1","mark":"m1","removed":false}));
    let sess_fix: Value = serde_json::from_slice(&std::fs::read(root.join("session.json")).unwrap()).unwrap();
    assert!(sess_fix.get("solo_stems").is_none() || sess_fix["solo_stems"].is_null());
    assert!(sess_fix.get("muted_stems").is_none() || sess_fix["muted_stems"].is_null());

    // Re-solo, then swap stems.json to generation 2 where index 0 is drums (file missing).
    ok(h, json!({"type":"SetStemMix","solo":[0],"mute":[1]}));
    std::fs::write(
        root.join("stems.json"),
        serde_json::to_vec(&json!({
            "schema_version": 1,
            "generation": "gen-2",
            "source": {"provider": "local-onnx", "mode": "4stems"},
            "parts": [
                {"part": "drums", "name": "Drums", "file": "stems/drums.wav", "fix": false, "pitch_ok": false}
            ]
        })).unwrap(),
    ).unwrap();
    let mut saw = false;
    for _ in 0..30 {
        if events(h).iter().any(|e| {
            e["type"] == "files_changed"
                && e["files"].as_array().is_some_and(|fs| fs.iter().any(|f| f == "stems.json"))
        }) {
            saw = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(15));
    }
    assert!(saw, "expected files_changed for stems.json");
    let st2 = ok(h, json!({"type":"GetAppState"}));
    assert_eq!(st2["stems"]["loaded"], json!([]));
    assert_eq!(st2["stems"]["solo"], json!([]));
    assert_eq!(st2["stems"]["mute"], json!([]));
    let sess2: Value = serde_json::from_slice(&std::fs::read(root.join("session.json")).unwrap()).unwrap();
    assert!(sess2.get("solo_stems").is_none() || sess2["solo_stems"].is_null());
    assert!(sess2.get("muted_stems").is_none() || sess2["muted_stems"].is_null());
    let stale_load = command(h, json!({"type":"LoadStem","index":0,"path":"stems/vocals.wav"}));
    assert_eq!(stale_load["ok"], false, "{stale_load}");
    assert!(stale_load["error"]["message"].as_str().unwrap_or("").contains("stems_changed"), "{stale_load}");
    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn flush_project_writes_pending_marks_and_requires_open_project() {
    let dir = TempDir::new("flush-project");
    let root = dir.0.join("song");
    let projects = dir.0.join("projects");
    std::fs::create_dir_all(&projects).unwrap();
    make_project(&root);
    let config = CString::new(
        json!({"output": "headless", "poll_ms": 0, "projects_dir": projects}).to_string(),
    ).unwrap();
    // SAFETY: valid headless config paired with aftertake_core_destroy below.
    let h = unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) };
    assert!(!h.is_null());

    // No open project -> refused.
    refused(h, json!({"type": "FlushProject"}), "no_project");

    // Open song, block marks.json write, add mark, verify FlushProject fails until writable again.
    ok(h, json!({"type": "OpenProject", "dir": root}));
    let marks_path = root.join("marks.json");
    std::fs::remove_file(&marks_path).unwrap();
    std::fs::create_dir(&marks_path).unwrap();
    ok(h, json!({"type": "Seek", "time": 0.4}));
    ok(h, json!({"type": "AddMark"}));
    let blocked = command(h, json!({"type": "FlushProject"}));
    assert_eq!(blocked["ok"], false, "{blocked}");

    std::fs::remove_dir(&marks_path).unwrap();
    let flushed = ok(h, json!({"type": "FlushProject"}));
    assert_eq!(flushed["ok"], true, "{flushed}");
    let saved: Value = serde_json::from_slice(&std::fs::read(&marks_path).unwrap()).unwrap();
    assert_eq!(saved["marks"].as_array().unwrap().len(), 1);

    // Open beat -> FlushProject succeeds cleanly.
    let created = ok(h, json!({"type": "CreateBeat", "title": "Flush Beat"}));
    ok(h, json!({"type": "OpenProject", "dir": created["dir"]}));
    let beat_flushed = ok(h, json!({"type": "FlushProject"}));
    assert_eq!(beat_flushed["ok"], true, "{beat_flushed}");

    unsafe { aftertake_core_destroy(h) };
}

#[test]
fn flush_project_refuses_when_marks_conflict_draft_exists() {
    let make_handle = || {
        let config = CString::new(json!({"output":"headless","poll_ms":0}).to_string()).unwrap();
        // SAFETY: valid headless config destroyed before test exits.
        unsafe { aftertake_core_create(config.as_ptr(), std::ptr::null_mut()) }
    };
    let dir = TempDir::new("flush-project-conflict");
    let root = dir.0.join("song");
    make_project(&root);
    let ha = make_handle();
    let hb = make_handle();
    ok(ha, json!({"type":"OpenProject","dir":root}));
    let id = ok(ha, json!({"type":"MarkRange","start":0.1,"end":0.2}))["mark_id"].as_str().unwrap().to_string();
    ok(hb, json!({"type":"OpenProject","dir":root}));

    // Create a conflict draft on handle A by blocking lock during A's note edit and editing timing on B.
    let lock = root.join(".app-write.lock");
    let _ = std::fs::remove_file(&lock);
    std::fs::create_dir(&lock).unwrap();
    ok(ha, json!({"type":"SetNote","id":id,"note":"memo A"}));
    std::fs::remove_dir(&lock).unwrap();
    ok(hb, json!({"type":"SetMarkTiming","id":id,"start":0.2,"end":0.3}));

    refused(ha, json!({"type":"FlushProject"}), "io");
    let on_disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    assert!(on_disk["marks"].as_array().unwrap().iter().all(|m| m["note"].as_str().unwrap_or("") != "memo A"));
    let rec = ok(ha, json!({"type":"MarksRecovery"}))["file"]["marks"].as_array().unwrap().clone();
    assert_eq!(rec.iter().find(|m| m["id"] == id).unwrap()["note"], "memo A");

    unsafe { aftertake_core_destroy(ha) };
    unsafe { aftertake_core_destroy(hb) };
}
