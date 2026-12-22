//! AfterTake Link through the handle the WinUI app holds (`StartLink`, `GetLinkStatus`, `RotateLinkPin`,
//! `RevokeLinkDevices`, `StopLink`), talked to as the iPhone app talks to it: plain HTTP/1.1 on the loopback,
//! a real event stream. Made-up projects in a temporary folder; no audio device (a headless output).
//!
//! - pairing: the window, the PIN, wrong PINs counted until 429, the PIN changed, the token kept only as its
//!   SHA-256 in the token file (and still good after a restart), a bad or revoked token refused, a revoke
//!   closing the open event stream, a `Host` from elsewhere refused, the keepalive
//! - a project that is not open: the list, its state (`/manifest` and `/state`) with a revision that follows
//!   the files' stamps, its audio in ranges with an ETag, the `.m4a` copy, the phone's ops written into its
//!   files with a `changed` event, and an unreadable `marks.json` left as it is
//! - the open project: the phone's ops go through the song screen (and are in `GetAppState`), a change made
//!   in the app is a `changed` event, a 완성본 asked for by the phone is made (by the stand-in engine), and an
//!   unreadable `marks.json` refuses the phone's changes

#[path = "helpers/link_client.rs"]
mod link_client;

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use aftertake_core::audio::pcm::{find_ffmpeg, wav};
use aftertake_core::ffi::core::Core;
use aftertake_core::link::crypto::sha256_hex;
use aftertake_core::link::{Codec, Tool, Transcoder};
use aftertake_core::model::link::LinkPairingPayload;

use link_client::{get, pair, post_json, raw, request, Events};

struct TempDir(PathBuf);

/// Tests run at the same time, and two can start within one tick of the clock (a microsecond on macOS): the count keeps
/// their folders apart, so none removes another's when it ends.
static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

impl TempDir {
    fn new(label: &str) -> TempDir {
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let count = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("aftertake-link-{label}-{}-{stamp}-{count}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        TempDir(dir)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

const SLUG: &str = "가상의-노래";

/// A project as the engine's `import` leaves it, with one marker and its fix: two seconds of a 440 Hz tone.
fn make_project(root: &Path) {
    let tone: Vec<f32> = (0..96000).flat_map(|i| [0.5 * (i as f32 * 2.0 * std::f32::consts::PI * 440.0 / 48000.0).sin(); 2]).collect();
    std::fs::create_dir_all(root.join("candidates")).unwrap();
    wav::write_i16(&root.join("audio.wav"), 2, 48000, &tone).unwrap();
    wav::write_i16(&root.join("candidates").join("c1.wav"), 2, 48000, &tone.iter().map(|v| v * 0.5).collect::<Vec<_>>()).unwrap();
    let meta = json!({"schema_version": 1, "title": "가상의 노래", "slug": SLUG, "audio": "audio.wav", "sample_rate": 48000, "channels": 2, "duration": 2.0});
    std::fs::write(root.join("project.json"), meta.to_string()).unwrap();
    std::fs::write(root.join("marks.json"), r#"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.4,"kind":"noise","note":"칙","amount":"normal","keep":["melody","timing"],"status":"open","created":"","updated":""}]}"#).unwrap();
    std::fs::write(root.join("candidates.json"), r#"{"schema_version":1,"candidates":[{"id":"c1","slot":1,"label":"칙 줄임","file":"candidates/c1.wav","mark_id":"m1","created":"2026-12-14T10:00:00.000+09:00"}]}"#).unwrap();
}

/// A beat project: the phone is not shown it.
fn make_beat(root: &Path) {
    std::fs::create_dir_all(root).unwrap();
    std::fs::write(root.join("project.json"), json!({"schema_version": 1, "kind": "beat", "title": "비트", "slug": "비트", "audio": "a.wav", "sample_rate": 48000, "channels": 2, "duration": 1.0}).to_string()).unwrap();
}

/// A path segment as a URL carries it.
fn enc(s: &str) -> String {
    s.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-._~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect()
}

fn project_path(slug: &str, rest: &str) -> String {
    format!("/api/v1/projects/{}/{rest}", enc(slug))
}

fn python() -> Option<PathBuf> {
    if let Some(named) = std::env::var_os("AFTERTAKE_TEST_PYTHON").filter(|p| !p.is_empty()) {
        return Some(named.into());
    }
    let names: [&str; 2] = if cfg!(windows) { ["python", "python3"] } else { ["python3", "python"] };
    names.into_iter().find(|name| Command::new(name).args(["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"]).output().is_ok_and(|out| out.status.success())).map(PathBuf::from)
}

fn core(projects: &Path, engine: bool) -> Core {
    let mut config = json!({"output": "headless", "poll_ms": 1, "lang": "ko", "projects_dir": projects.to_string_lossy()});
    if engine {
        if let Some(py) = python() {
            config["engine_program"] = json!(py.to_string_lossy());
            config["engine_args"] = json!([Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("helpers").join("fake_engine.py").to_string_lossy()]);
        }
    }
    Core::new(&config.to_string()).unwrap()
}

fn ok(core: &Core, cmd: Value) -> Value {
    let reply = core.command(&cmd.to_string());
    assert_eq!(reply["ok"], true, "{cmd} -> {reply}");
    reply
}

fn start_link(core: &Core, dir: &Path, pairing_seconds: f64) -> (Value, SocketAddr) {
    start_loopback(core, dir, pairing_seconds, false)
}

fn start_loopback(core: &Core, dir: &Path, pairing_seconds: f64, allow_lan: bool) -> (Value, SocketAddr) {
    let status = ok(
        core,
        json!({"type": "StartLink", "bind_host": "127.0.0.1", "allow_lan": allow_lan, "port": 0, "token_store_path": dir.join("link.json").to_string_lossy(), "cache_dir": dir.join("cache").to_string_lossy(), "pairing_seconds": pairing_seconds, "keepalive_seconds": 0.2}),
    );
    let port = status["port"].as_u64().unwrap() as u16;
    (status, SocketAddr::from(([127, 0, 0, 1], port)))
}

fn pin(core: &Core) -> String {
    ok(core, json!({"type": "GetLinkStatus"}))["pin"].as_str().unwrap().to_string()
}

fn paired_token(core: &Core, addr: SocketAddr, device: &str) -> String {
    let r = pair(addr, &pin(core), device);
    assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
    r.json()["token"].as_str().unwrap().to_string()
}

/// Polls the handle as the UI does until an event `pick` keeps comes (or the time runs out).
fn wait_event(core: &Core, seconds: u64, pick: impl Fn(&Value) -> bool) -> Option<Value> {
    wait_kept(core, &mut Vec::new(), seconds, pick)
}

/// [`wait_event`], keeping every event polled in `kept` (and looking there first): one wait does not lose
/// the event another waits for.
fn wait_kept(core: &Core, kept: &mut Vec<Value>, seconds: u64, pick: impl Fn(&Value) -> bool) -> Option<Value> {
    let began = Instant::now();
    loop {
        if let Some(e) = kept.iter().find(|e| pick(e)) {
            return Some(e.clone());
        }
        if began.elapsed() >= Duration::from_secs(seconds) {
            return None;
        }
        kept.extend(core.poll_events());
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn default_link_binds_only_tailscale_or_loopback_and_omits_unusable_qr() {
    let dir = TempDir::new("link-default");
    let core = core(&dir.0, false);
    let status = ok(&core, json!({"type":"StartLink", "port":0, "pairing_seconds":0,
        "token_store_path":dir.0.join("link.json"), "cache_dir":dir.0.join("cache")}));
    if let Some(first) = status["tailscale_addresses"].as_array().unwrap().first() {
        assert_eq!(status["bind_host"], first["ip"]);
        assert_eq!(status["pairing_host"], first["ip"]);
        assert!(status["pairing_uri"].is_string());
    } else {
        assert_eq!(status["bind_host"], "127.0.0.1");
        assert!(status["pairing_uri"].is_null());
    }
    ok(&core, json!({"type":"StopLink"}));
    let (local, _) = start_link(&core, &dir.0, 0.0);
    assert!(local["pairing_uri"].is_null(), "never offer a phone a loopback QR by default");
}

#[test]
fn peer_policy_requires_lan_opt_in_and_never_allows_public_ips() {
    use aftertake_core::link::server::peer_allowed;
    for ip in ["127.1.2.3", "::1", "::ffff:127.0.0.1", "100.64.0.0", "100.127.255.255",
               "::ffff:100.92.1.1", "fd7a:115c:a1e0::ab"] {
        assert!(peer_allowed(ip.parse().unwrap(), false) && peer_allowed(ip.parse().unwrap(), true), "{ip}");
    }
    for ip in ["10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.1", "169.254.0.1",
               "::ffff:192.168.1.2", "fc00::1", "fd7a:115c:a1e1::1", "fe80::42", "febf::1"] {
        assert!(!peer_allowed(ip.parse().unwrap(), false) && peer_allowed(ip.parse().unwrap(), true), "{ip}");
    }
    for ip in ["100.63.255.255", "100.128.0.0", "172.32.0.1", "8.8.8.8", "2001:db8::42", "::", "0.0.0.0"] {
        assert!(!peer_allowed(ip.parse().unwrap(), false) && !peer_allowed(ip.parse().unwrap(), true), "{ip}");
    }
}

#[test]
fn http_11_requires_a_nonempty_host() {
    let dir = TempDir::new("link-host");
    let core = core(&dir.0, false);
    let (_, addr) = start_link(&core, &dir.0, 0.0);
    for header in ["", "Host:  \t\r\n", "Host: localhost\r\nHost: localhost\r\n"] {
        let request = format!("GET /api/v1/info HTTP/1.1\r\n{header}\r\n");
        assert_eq!(raw(addr, request.as_bytes()).unwrap().status, 400);
    }
    assert_eq!(raw(addr, b"GET /api/v1/info HTTP/1.0\r\n\r\n").unwrap().status, 200);
}

#[test]
fn concurrent_closed_project_batches_keep_all_marks_and_receipts() {
    let dir = TempDir::new("concurrent-ops");
    let projects = dir.0.join("projects");
    let root = projects.join(SLUG);
    make_project(&root);
    let core = core(&projects, false);
    let (_, addr) = start_link(&core, &dir.0, 60.0);
    let token = paired_token(&core, addr, "phone");
    let barrier = std::sync::Barrier::new(6);
    std::thread::scope(|scope| {
        for i in 0..6 {
            let (barrier, token) = (&barrier, &token);
            scope.spawn(move || {
                let start = 0.6 + f64::from(i) * 0.2;
                let batch = json!({"client_id":"phone", "ops":[{
                    "type":"add_mark", "op_id":format!("op-{i}"), "mark_id":format!("phone-{i}"),
                    "start":start, "end":start + 0.1, "kind":"noise"
                }]});
                barrier.wait();
                let response = post_json(addr, &project_path(SLUG, "ops"), Some(token), &batch);
                assert_eq!(response.status, 200);
                assert_eq!(response.json()["receipts"][0]["status"], "applied");
            });
        }
    });
    let marks: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    let receipts: Value = serde_json::from_slice(&std::fs::read(root.join(".mobile_receipts.json")).unwrap()).unwrap();
    assert_eq!(marks["marks"].as_array().unwrap().len(), 7);
    for i in 0..6 {
        assert_eq!(receipts["applied_ops"][format!("phone:op-{i}")], format!("phone-{i}"));
    }
}

#[test]
fn pairing_pins_tokens_and_revoking_through_the_handle() {
    let dir = TempDir::new("pairing");
    let projects = dir.0.join("projects");
    std::fs::create_dir_all(&projects).unwrap();
    let core = core(&projects, false);

    // stopped: what is shown, and nothing listens
    let stopped = ok(&core, json!({"type": "GetLinkStatus"}));
    assert_eq!(stopped["running"], false);
    assert!(stopped["pin"].is_null());
    assert!(core.command(&json!({"type": "RotateLinkPin"}).to_string())["ok"] == false);

    let (status, addr) = start_loopback(&core, &dir.0, 0.0, true);
    assert_eq!(status["running"], true);
    assert_eq!(status["bind_host"], "127.0.0.1");
    assert_eq!(status["pairing_open"], false);
    let first_pin = status["pin"].as_str().unwrap().to_string();
    assert!(first_pin.len() == 6 && first_pin.bytes().all(|b| b.is_ascii_digit()), "{first_pin}");
    // Explicit opt-in lets the QR round-trip test use its loopback listener.
    let uri = status["pairing_uri"].as_str().expect("a pairing link");
    let payload = LinkPairingPayload::parse(uri).expect("it reads back");
    assert_eq!((payload.host.as_str(), payload.port, payload.pin.as_str()), ("127.0.0.1", addr.port(), first_pin.as_str()));
    assert_eq!(status["pairing_host_is_tailscale"], false);
    assert!(status["tailscale_addresses"].is_array() && status["tailscale_connected"].is_boolean());
    assert!(wait_event(&core, 2, |e| e["type"] == "link_changed" && e["what"] == "started").is_some());

    // /info needs no token
    let info = get(addr, "/api/v1/info", None, &[]);
    assert_eq!(info.status, 200);
    assert_eq!(info.json()["port"], addr.port());
    assert_eq!(info.json()["requires_pairing"], true);
    assert!(info.header("Content-Type").unwrap().starts_with("application/json"));

    // the pairing window is closed: 403; opened, a wrong PIN is 403 five times, then 429 (even the right one)
    assert_eq!(pair(addr, &first_pin, "dev1").status, 403);
    let opened = ok(&core, json!({"type": "OpenLinkPairing", "seconds": 60}));
    assert_eq!(opened["pairing_open"], true);
    assert!(opened["pairing_seconds_left"].as_u64().unwrap() > 50);
    let wrong = if first_pin == "000000" { "111111" } else { "000000" };
    for attempt in 0..5 {
        assert_eq!(pair(addr, wrong, "dev1").status, 403, "attempt {attempt}");
    }
    let limited = pair(addr, wrong, "dev1");
    assert_eq!(limited.status, 429);
    assert_eq!(limited.header("Retry-After"), Some("60"));
    let rotated = pin(&core);
    assert_ne!(rotated, first_pin, "five wrong PINs in a row change it");
    assert_eq!(pair(addr, &rotated, "dev1").status, 429, "the lockout holds for the right PIN too");
    assert!(wait_event(&core, 2, |e| e["type"] == "link_changed" && e["what"] == "pin").is_some());

    // stopped, nothing answers; started again (the lockout gone with it), a pairing works and changes the PIN
    assert_eq!(ok(&core, json!({"type": "StopLink"}))["stopped"], true);
    assert!(raw(addr, b"GET /api/v1/info HTTP/1.1\r\n\r\n").is_none());
    let (_, addr) = start_link(&core, &dir.0, 300.0);
    let before = pin(&core);
    let token = paired_token(&core, addr, "dev-jphone");
    assert_eq!(token.len(), 64);
    assert_ne!(pin(&core), before, "a PIN that paired is used up");
    assert_eq!(pair(addr, &before, "dev-other").status, 403);
    // the token file keeps its SHA-256, never the token
    let kept = std::fs::read_to_string(dir.0.join("link.json")).unwrap();
    assert!(kept.contains(&sha256_hex(&token)) && !kept.contains(&token));
    let devices = ok(&core, json!({"type": "GetLinkStatus"}))["devices"].clone();
    assert_eq!(devices[0]["id"], "dev-jphone");
    assert_eq!(devices[0]["name"], "가상의 iPhone");

    // a route but the two needs the bearer token of a paired phone
    let bare = get(addr, "/api/v1/projects", None, &[]);
    assert_eq!(bare.status, 401);
    assert_eq!(bare.header("WWW-Authenticate"), Some("Bearer realm=\"AfterTakeLink\""));
    assert_eq!(bare.json()["error"], "Unauthorized");
    assert_eq!(get(addr, "/api/v1/projects", Some(&"0".repeat(64)), &[]).status, 401);
    assert_eq!(get(addr, "/api/v1/projects", Some(&token), &[]).status, 200);
    // a page elsewhere cannot reach it through a name of its own (DNS rebinding)
    let rebound = raw(addr, format!("GET /api/v1/info HTTP/1.1\r\nHost: evil.example.com:{}\r\n\r\n", addr.port()).as_bytes()).unwrap();
    assert_eq!(rebound.status, 403);
    // what is not HTTP the server reads is refused
    assert_eq!(request(addr, "POST", "/api/v1/pair", &[("Content-Type", "text/plain")], Some(b"{}")).status, 415);
    assert_eq!(raw(addr, b"GET /api/v1/info HTTP/2.0\r\n\r\n").unwrap().status, 400);

    // the event stream: its head, hello, keepalives; the phone counted as connected
    let mut events = Events::open(addr, &token);
    assert_eq!(events.status, 200);
    assert_eq!(events.header("Content-Type"), Some("text/event-stream; charset=utf-8"));
    assert_eq!(events.next(Duration::from_secs(5)).expect("hello")["event"], "hello");
    assert!(!events.closed_within(Duration::from_millis(700)));
    assert!(String::from_utf8_lossy(&events.seen).contains(": keepalive\n\n"), "{}", String::from_utf8_lossy(&events.seen));
    assert!(wait_event(&core, 2, |e| e["type"] == "link_changed" && e["what"] == "clients" && e["connected"] == 1).is_some());
    assert_eq!(ok(&core, json!({"type": "GetLinkStatus"}))["connected"], 1);

    // a restart closes the stream; the token is still good after it (only its hash was kept)
    ok(&core, json!({"type": "StopLink"}));
    assert!(events.closed_within(Duration::from_secs(3)));
    let (_, addr) = start_link(&core, &dir.0, 0.0);
    assert_eq!(get(addr, "/api/v1/projects", Some(&token), &[]).status, 200);

    // a new PIN opens the window again
    let rotated = ok(&core, json!({"type": "RotateLinkPin"}));
    assert_eq!(rotated["pairing_open"], true);
    assert_ne!(rotated["pin"], json!(before));

    // revoked: the open stream closes at once, the token is refused
    let mut events = Events::open(addr, &token);
    assert_eq!(events.next(Duration::from_secs(5)).expect("hello")["event"], "hello");
    let after = ok(&core, json!({"type": "RevokeLinkDevices"}));
    assert_eq!(after["devices"], json!([]));
    assert!(events.closed_within(Duration::from_secs(3)), "the stream of a revoked phone closes");
    assert_eq!(get(addr, "/api/v1/projects", Some(&token), &[]).status, 401);
    assert!(!std::fs::read_to_string(dir.0.join("link.json")).unwrap().contains(&sha256_hex(&token)));
    ok(&core, json!({"type": "StopLink"}));
    assert_eq!(ok(&core, json!({"type": "GetLinkStatus"}))["running"], false);
}

#[test]
fn a_closed_project_is_read_and_changed_in_its_files() {
    let dir = TempDir::new("closed");
    let projects = dir.0.join("projects");
    let root = projects.join(SLUG);
    make_project(&root);
    make_beat(&projects.join("비트"));
    let core = core(&projects, false);
    let (_, addr) = start_link(&core, &dir.0, 60.0);
    let token = paired_token(&core, addr, "dev-jphone");

    // the list: the song (not open here), no beat project
    let list = get(addr, "/api/v1/projects", Some(&token), &[]).json();
    assert_eq!(list.as_array().unwrap().len(), 1, "{list}");
    assert_eq!(list[0]["slug"], SLUG);
    assert_eq!(list[0]["open_on_mac"], false);
    assert_eq!(list[0]["marks_count"], 1);
    assert_eq!(get(addr, &project_path("비트", "state"), Some(&token), &[]).status, 404);
    assert_eq!(get(addr, &project_path("없는-곡", "manifest"), Some(&token), &[]).status, 404);
    assert_eq!(get(addr, &project_path(".hidden", "manifest"), Some(&token), &[]).status, 400);

    // the state, as /manifest and as /state; its revision follows the files' stamps
    let manifest = get(addr, &project_path(SLUG, "manifest"), Some(&token), &[]).json();
    let state = get(addr, &project_path(SLUG, "state"), Some(&token), &[]).json();
    assert_eq!(manifest["revision"], state["revision"]);
    let rev1 = manifest["revision"].as_str().unwrap().to_string();
    assert_eq!(rev1.len(), 16);
    let ids: Vec<&str> = manifest["assets"].as_array().unwrap().iter().map(|a| a["asset_id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["original", "cand:c1"]);
    assert_eq!(manifest["assets"][0]["label"], "원본");
    assert!(manifest["peaks"].is_null(), "peaks only for the project open in the app");
    assert_eq!(get(addr, &project_path(SLUG, "manifest"), Some(&token), &[]).json()["revision"], json!(rev1), "the same files, the same revision");
    // the fix made again under the same name: a new revision and a new cache key
    let key1 = manifest["assets"][1]["cache_key"].clone();
    std::thread::sleep(Duration::from_millis(20));
    wav::write_i16(&root.join("candidates").join("c1.wav"), 2, 48000, &vec![0.1f32; 2 * 1000]).unwrap();
    let manifest2 = get(addr, &project_path(SLUG, "manifest"), Some(&token), &[]).json();
    assert_ne!(manifest2["revision"], json!(rev1));
    assert_ne!(manifest2["assets"][1]["cache_key"], key1);

    // the audio: a range is 206 with its bytes, the same version again is 304, a range past the end is 416
    let file = std::fs::read(root.join("audio.wav")).unwrap();
    let audio = project_path(SLUG, "audio/original");
    let part = get(addr, &audio, Some(&token), &[("Range", "bytes=0-1023")]);
    assert_eq!(part.status, 206);
    assert_eq!(part.header("Content-Range"), Some(format!("bytes 0-1023/{}", file.len()).as_str()));
    assert_eq!(part.header("Accept-Ranges"), Some("bytes"));
    assert_eq!(part.header("Content-Type"), Some("audio/wav"));
    assert_eq!(part.body, file[..1024]);
    let etag = part.header("ETag").unwrap().to_string();
    let tail = get(addr, &project_path(SLUG, "assets/original"), Some(&token), &[("Range", "bytes=-100")]);
    assert_eq!((tail.status, tail.body.as_slice()), (206, &file[file.len() - 100..]));
    assert_eq!(get(addr, &audio, Some(&token), &[("If-None-Match", &etag)]).status, 304);
    let past = get(addr, &audio, Some(&token), &[("Range", &format!("bytes={}-", file.len()))]);
    assert_eq!(past.status, 416);
    assert_eq!(past.header("Content-Range"), Some(format!("bytes */{}", file.len()).as_str()));
    let whole = get(addr, &audio, Some(&token), &[]);
    assert_eq!((whole.status, whole.body.len()), (200, file.len()));
    // only the project's own audio files are served
    for bad in ["../project.json", "audio.wav", "cand:nope", "master"] {
        assert_eq!(get(addr, &project_path(SLUG, &format!("audio/{}", enc(bad))), Some(&token), &[]).status, 404, "{bad}");
    }

    // the .m4a the phone plays: made once into the cache (when this machine has afconvert or FFmpeg)
    let m4a = get(addr, &format!("{audio}?format=alac"), Some(&token), &[]);
    assert_eq!(m4a.status, 200);
    if Tool::find().is_some() {
        assert_eq!(m4a.header("Content-Type"), Some("audio/mp4"));
        assert_eq!(&m4a.body[4..8], b"ftyp", "an MPEG-4 file");
        let cached: Vec<_> = std::fs::read_dir(dir.0.join("cache")).unwrap().filter_map(|e| e.ok()).filter(|e| e.path().extension().is_some_and(|x| x == "m4a")).collect();
        assert_eq!(cached.len(), 1);
        let again = get(addr, &format!("{audio}?format=alac"), Some(&token), &[("Range", "bytes=0-99")]);
        assert_eq!((again.status, again.header("ETag")), (206, m4a.header("ETag")), "served from the cache");
    } else {
        // no transcoder here: the original is served, as on the Mac when afconvert fails
        assert_eq!(m4a.header("Content-Type"), Some("audio/wav"));
        eprintln!("no afconvert or FFmpeg on this machine: the M4A copy was not made (the original was served)");
    }

    // the phone's ops are written into the project's files, and the phones are told
    let mut events = Events::open(addr, &token);
    assert_eq!(events.next(Duration::from_secs(5)).unwrap()["event"], "hello");
    let ops = json!({"client_id": "dev-jphone", "ops": [
        {"op_id": "op-1", "type": "add_mark", "mark_id": "m-ios1", "start": 1.0, "end": 1.2, "kind": "noise", "note": "칙 소리", "fmin": 4000, "fmax": 9000},
        {"op_id": "op-2", "type": "choose_candidate", "mark_id": "m1", "candidate_id": "c1"},
        {"op_id": "op-3", "type": "update_mark", "mark_id": "m1", "note": "iPhone에서 고침"},
        {"op_id": "op-4", "type": "trigger_render", "mark_id": "m1"}
    ]});
    let reply = post_json(addr, &project_path(SLUG, "ops"), Some(&token), &ops);
    assert_eq!(reply.status, 200);
    let receipts = reply.json()["receipts"].clone();
    let statuses: Vec<&str> = receipts.as_array().unwrap().iter().map(|r| r["status"].as_str().unwrap()).collect();
    assert_eq!(statuses, ["applied", "applied", "applied", "rejected"]);
    assert_eq!(receipts[3]["reason"], "project_not_open");
    let changed = events.next_named("changed", Duration::from_secs(5)).expect("a changed event");
    assert_eq!(changed["slug"], SLUG);
    let marks: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    let m_ios = marks["marks"].as_array().unwrap().iter().find(|m| m["id"] == "m-ios1").expect("the phone's marker");
    assert_eq!((m_ios["source"].as_str(), m_ios["fmin"].as_f64(), m_ios["fmax"].as_f64()), (Some("ios"), Some(4000.0), Some(9000.0)));
    let m1 = marks["marks"].as_array().unwrap().iter().find(|m| m["id"] == "m1").unwrap();
    assert_eq!((m1["status"].as_str(), m1["chosen_candidate_id"].as_str(), m1["note"].as_str()), (Some("resolved"), Some("c1"), Some("iPhone에서 고침")));
    let applied = wait_event(&core, 2, |e| e["type"] == "mobile_ops_applied").expect("a mobile_ops_applied event");
    assert_eq!((applied["slug"].as_str(), applied["open"].as_bool(), applied["applied"].as_u64()), (Some(SLUG), Some(false), Some(3)));
    // sent again: the receipts say so, nothing is added
    let again = post_json(addr, &project_path(SLUG, "ops"), Some(&token), &ops).json();
    assert_eq!(again["receipts"][0]["status"], "duplicate");
    assert_eq!(again["receipts"][0]["mark_id"], "m-ios1");
    // what is not an ops batch
    assert_eq!(request(addr, "POST", &project_path(SLUG, "ops"), &[("Content-Type", "application/json"), ("Authorization", &format!("Bearer {token}"))], Some(b"{nope")).status, 400);
    assert_eq!(post_json(addr, &project_path("없는-곡", "ops"), Some(&token), &ops).status, 404);

    // a marks.json that does not read: the phone's changes are refused and the file stays as it is
    let corrupt = b"{\"schema_version\":1,\"marks\":[{broken".to_vec();
    std::fs::write(root.join("marks.json"), &corrupt).unwrap();
    let refused = post_json(addr, &project_path(SLUG, "ops"), Some(&token), &json!({"client_id": "dev-jphone", "ops": [{"op_id": "op-9", "type": "add_mark", "start": 0.5, "end": 0.5}]}));
    assert_eq!(refused.status, 200);
    assert_eq!(refused.json()["receipts"][0]["reason"], "marks_unreadable");
    assert_eq!(std::fs::read(root.join("marks.json")).unwrap(), corrupt);
    ok(&core, json!({"type": "StopLink"}));
}

/// What Windows uses for the `.m4a` (it has no afconvert): FFmpeg, as `find_ffmpeg` finds it (beside the app,
/// the engine's imageio-ffmpeg, PATH). ALAC and AAC, made once; a failing FFmpeg leaves the original served.
#[test]
fn ffmpeg_makes_the_m4a_once() {
    let dir = TempDir::new("ffmpeg");
    let root = dir.0.join(SLUG);
    make_project(&root);
    let source = root.join("audio.wav");
    let broken = Transcoder::new(dir.0.join("cache-broken"), Some(Tool::Ffmpeg(dir.0.join("no-ffmpeg-here"))));
    assert_eq!(broken.serve(&source, Codec::Alac), source, "no FFmpeg: the original");
    let Some(ffmpeg) = find_ffmpeg() else {
        eprintln!("no FFmpeg on this machine: the Windows transcoder was not run");
        return;
    };
    let t = Transcoder::new(dir.0.join("cache"), Some(Tool::Ffmpeg(ffmpeg)));
    for codec in [Codec::Alac, Codec::Aac] {
        let made = t.serve(&source, codec);
        assert_ne!(made, source, "{codec:?} was made");
        assert_eq!(made.extension().and_then(|e| e.to_str()), Some("m4a"));
        let bytes = std::fs::read(&made).unwrap();
        assert_eq!(&bytes[4..8], b"ftyp", "{codec:?}: an MPEG-4 file");
        let stamp = std::fs::metadata(&made).unwrap().modified().unwrap();
        assert_eq!(t.serve(&source, codec), made, "the same file again: the cached copy");
        assert_eq!(std::fs::metadata(&made).unwrap().modified().unwrap(), stamp, "not made twice");
    }
    // the source changed: a new copy
    let before = t.serve(&source, Codec::Alac);
    std::thread::sleep(Duration::from_millis(20));
    wav::write_i16(&source, 2, 48000, &vec![0.2f32; 2 * 4800]).unwrap();
    assert_ne!(t.serve(&source, Codec::Alac), before);
}

#[test]
fn the_open_project_is_changed_through_the_song_screen() {
    let dir = TempDir::new("open");
    let projects = dir.0.join("projects");
    let root = projects.join(SLUG);
    make_project(&root);
    let has_engine = python().is_some();
    let core = core(&projects, true);
    ok(&core, json!({"type": "OpenProject", "dir": root.to_string_lossy()}));
    ok(&core, json!({"type": "ComputePeaks", "slot": 0}));
    let (_, addr) = start_link(&core, &dir.0, 60.0);
    let token = paired_token(&core, addr, "dev-jphone");

    let list = get(addr, "/api/v1/projects", Some(&token), &[]).json();
    assert_eq!(list[0]["open_on_mac"], true);
    let state = get(addr, &project_path(SLUG, "state"), Some(&token), &[]).json();
    assert!(state["peaks"]["mins"].as_array().is_some_and(|m| !m.is_empty() && m.len() <= 1600), "the open project's waveform");

    let mut events = Events::open(addr, &token);
    assert_eq!(events.next(Duration::from_secs(5)).unwrap()["event"], "hello");

    // the phone's marker and choice, made by the song screen: in GetAppState, and on disk
    let ops = json!({"client_id": "dev-jphone", "ops": [
        {"op_id": "op-1", "type": "add_mark", "mark_id": "m-ios1", "start": 1.0, "end": 1.2, "note": "칙 소리"},
        {"op_id": "op-2", "type": "choose_candidate", "mark_id": "m1", "candidate_id": "c1"},
        {"op_id": "op-3", "type": "trigger_render", "mark_id": "m1"}
    ]});
    let reply = post_json(addr, &project_path(SLUG, "ops"), Some(&token), &ops).json();
    let statuses: Vec<&str> = reply["receipts"].as_array().unwrap().iter().map(|r| r["status"].as_str().unwrap()).collect();
    // a noise marker's suggested cards are on: its render is asked for, and started at the next poll
    assert_eq!(statuses, ["applied", "applied", "applied"]);
    assert_eq!(events.next_named("changed", Duration::from_secs(5)).expect("changed")["slug"], SLUG);
    let mut kept: Vec<Value> = Vec::new();
    let applied = wait_kept(&core, &mut kept, 2, |e| e["type"] == "mobile_ops_applied").expect("mobile_ops_applied");
    assert_eq!(applied["open"], true);
    if has_engine {
        // the stand-in engine has no `render`: the job ends, failed, and the screen takes it back
        assert!(wait_kept(&core, &mut kept, 20, |e| e["type"] == "engine_done" && e["app"] == "render" && e["mark_id"] == "m1").is_some(), "the render the phone asked for ran");
    }
    let app = ok(&core, json!({"type": "GetAppState"}));
    let m_ios = app["marks"].as_array().unwrap().iter().find(|m| m["id"] == "m-ios1").expect("in the song screen");
    assert_eq!(m_ios["source"], "ios");
    let m1 = app["marks"].as_array().unwrap().iter().find(|m| m["id"] == "m1").unwrap();
    assert_eq!((m1["status"].as_str(), m1["chosen"].as_str()), (Some("resolved"), Some("c1")));
    let on_disk: Value = serde_json::from_slice(&std::fs::read(root.join("marks.json")).unwrap()).unwrap();
    assert!(on_disk["marks"].as_array().unwrap().iter().any(|m| m["id"] == "m-ios1"));
    // the song screen's own write is no files_changed news for the UI
    kept.extend(core.poll_events());
    assert!(!kept.iter().any(|e| e["type"] == "files_changed" && e["files"].as_array().unwrap().contains(&json!("marks.json"))), "{kept:?}");

    // a change made in the app is news for the phone
    ok(&core, json!({"type": "SetNote", "id": "m1", "note": "앱에서 고침"}));
    assert_eq!(events.next_named("changed", Duration::from_secs(5)).expect("changed after SetNote")["slug"], SLUG);
    let state = get(addr, &project_path(SLUG, "state"), Some(&token), &[]).json();
    assert!(state["marks"].as_array().unwrap().iter().any(|m| m["note"] == "앱에서 고침"));

    if has_engine {
        // the 완성본 the phone asks for: made at the next poll (by the stand-in engine); asked again meanwhile, busy
        let master = |op_id: &str| post_json(addr, &project_path(SLUG, "ops"), Some(&token), &json!({"client_id": "dev-jphone", "ops": [{"op_id": op_id, "type": "trigger_master"}]})).json();
        assert_eq!(master("op-m1")["receipts"][0]["status"], "applied");
        let busy = master("op-m2");
        assert_eq!((busy["receipts"][0]["status"].as_str(), busy["receipts"][0]["reason"].as_str()), (Some("rejected"), Some("busy")));
        let done = wait_event(&core, 20, |e| e["type"] == "engine_done" && e["app"] == "master").expect("the 완성본 job ends");
        assert_eq!(done["ok"], true, "{done}");
        let app = ok(&core, json!({"type": "GetAppState"}));
        assert_eq!(app["master"]["file"], "master-fake.wav");
        assert_eq!(app["status"]["ko"], "완성본을 만들었어요");
        let state = get(addr, &project_path(SLUG, "state"), Some(&token), &[]).json();
        assert!(state["assets"].as_array().unwrap().iter().any(|a| a["asset_id"] == "master" && a["label"] == "완성본"));
    } else {
        eprintln!("no Python 3.9+: the 완성본 asked for by the phone was not made");
    }

    // a marks.json that does not read, seen by the song screen: the phone's changes are refused, the file kept
    let corrupt = b"{\"marks\": [".to_vec();
    std::fs::write(root.join("marks.json"), &corrupt).unwrap();
    std::thread::sleep(Duration::from_millis(5));
    core.poll_events();
    let refused = post_json(addr, &project_path(SLUG, "ops"), Some(&token), &json!({"client_id": "dev-jphone", "ops": [{"op_id": "op-9", "type": "add_mark", "start": 0.5, "end": 0.5}]})).json();
    assert_eq!(refused["receipts"][0]["reason"], "marks_unreadable", "{refused}");
    assert_eq!(std::fs::read(root.join("marks.json")).unwrap(), corrupt);
    ok(&core, json!({"type": "StopLink"}));
}
