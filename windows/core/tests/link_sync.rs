//! The Mac app's `LinkSyncTests` (app/Tests/AfterTakeTests/LinkSyncTests.swift), test for test, on the
//! Windows core: the same inputs, the same answers expected.
//!
//! | Mac test | here |
//! |---|---|
//! | `testPairingPayloadRoundTrip` | [`pairing_payload_round_trip`] |
//! | `testValidationHelpers` | [`validation_helpers`] |
//! | `testTailscaleHostIsCGNATOrTailscaleULAOnly` | [`tailscale_host_is_cgnat_or_tailscale_ula_only`] |
//! | `testTailscaleAddressesAreASubsetOfLocalOnesInsideCGNAT` | [`tailscale_addresses_are_a_subset_of_local_ones_inside_cgnat`] |
//! | `testSSEFrameParserBlankLinesChunksAndComments` | [`sse_frame_parser_blank_lines_chunks_and_comments`] |
//! | `testAnchorHelperAndPeakDownsample` | [`anchor_helper_and_peak_downsample`] |
//! | `testRealAppModelApplyMobileOpsClosedAndCorruptMarks` | [`real_apply_mobile_ops_closed_and_corrupt_marks`] |
//! | `testLinkServerAuthRangeOpsAndSSE` | [`link_server_auth_range_ops_and_sse`] |

#[path = "helpers/link_client.rs"]
mod link_client;

use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};

use aftertake_core::analysis::Peaks;
use aftertake_core::audio::pcm::wav;
use aftertake_core::error::Result;
use aftertake_core::link::crypto::sha256_hex;
use aftertake_core::link::ops::{apply_closed, RECEIPTS};
use aftertake_core::link::project::state_of_folder;
use aftertake_core::link::{net, LinkHost, LinkOptions, LinkServer};
use aftertake_core::model::link::{
    anchor_for, is_allowed_local_host, is_tailscale_host, is_valid_mark_id, LinkAsset, LinkOpBatchRequest, LinkOpBatchResponse, LinkOpReceipt, LinkPairingPayload, LinkPeaks,
    LinkProjectState, LinkProjectSummary, MobileReceiptsFile, SseFrameParser,
};
use aftertake_core::model::{AppSettingsFile, Extra, LyricLine, LyricsFile, MarksFile, ProjectMeta, Word};

use link_client::{get, pair, post_json, request, Events};

struct TempDir(PathBuf);

/// Tests run at the same time, and two can start within one tick of the clock (a microsecond on macOS): the count keeps
/// their folders apart, so none removes another's when it ends.
static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

impl TempDir {
    fn new(label: &str) -> TempDir {
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let count = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("aftertake-link-tests-{label}-{}-{stamp}-{count}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        TempDir(dir)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// `makeTempProject`: a 1068-byte WAV (256 stereo 16-bit frames at 44.1 kHz), project.json, no marks.
fn make_temp_project(base: &Path, slug: &str) -> PathBuf {
    let dir = base.join(slug);
    std::fs::create_dir_all(&dir).unwrap();
    wav::write_i16(&dir.join("audio.wav"), 2, 44100, &vec![0.25f32; 512]).unwrap();
    assert_eq!(std::fs::metadata(dir.join("audio.wav")).unwrap().len(), 1068);
    std::fs::write(dir.join("project.json"), json!({"schema_version": 1, "title": "테스트 곡", "slug": slug, "audio": "audio.wav", "sample_rate": 44100, "channels": 2, "duration": 120.0}).to_string()).unwrap();
    std::fs::write(dir.join("marks.json"), r#"{"schema_version":1,"marks":[]}"#).unwrap();
    dir
}

#[test]
fn pairing_payload_round_trip() {
    let payload = LinkPairingPayload { host: "192.168.0.42".into(), port: 48120, pin: "123456".into(), name: Some("Studio Mac".into()) };
    assert_eq!(LinkPairingPayload::parse(&payload.url_string()), Some(payload));
    assert_eq!(LinkPairingPayload::parse("https://example.com?host=a&port=1&pin=123456"), None);
    assert_eq!(LinkPairingPayload::parse("aftertake-link://pair?host=&port=48120&pin=123456"), None);
    assert_eq!(LinkPairingPayload::parse("aftertake-link://pair?host=1.2.3.4&port=99999&pin=123456"), None);
}

#[test]
fn validation_helpers() {
    assert!(is_valid_mark_id("m1a2b3c"));
    assert!(is_valid_mark_id("m_01-ab"));
    assert!(!is_valid_mark_id(""));
    assert!(!is_valid_mark_id("../escape"));
    assert!(!is_valid_mark_id("has space"));
    assert!(!is_valid_mark_id("UpperCase"));
    assert!(!is_valid_mark_id(&"a".repeat(33)));

    for ok in ["localhost", "MacBook.local", "192.168.0.15", "10.1.2.3", "172.16.5.4", "100.88.1.2", "::1", "fe80::1"] {
        assert!(is_allowed_local_host(ok), "{ok}");
    }
    assert!(!is_allowed_local_host("evil.example.com"));
    assert!(!is_allowed_local_host("8.8.8.8"));
}

#[test]
fn tailscale_host_is_cgnat_or_tailscale_ula_only() {
    // 100.64.0.0/10: 100.64.0.0 – 100.127.255.255
    for yes in ["100.64.0.1", "100.88.1.2", " 100.127.255.254 "] {
        assert!(is_tailscale_host(yes), "{yes}");
    }
    for no in ["100.63.255.255", "100.128.0.1", "192.168.0.15", "10.1.2.3", "127.0.0.1", "100.88.1", "100.88.1.2.3", "100.88.1.999"] {
        assert!(!is_tailscale_host(no), "{no}");
    }
    // fd7a:115c:a1e0::/48
    for yes in ["fd7a:115c:a1e0::1", "[FD7A:115C:A1E0:ab12:4843:cd96:6258:b240]", "fd7a:115c:a1e0::1%utun4"] {
        assert!(is_tailscale_host(yes), "{yes}");
    }
    for no in ["fd7a:115c:a1e1::1", "fe80::1", "::1", "MacBook.local", "localhost", ""] {
        assert!(!is_tailscale_host(no), "{no}");
    }
    // every Tailscale host is also an allowed link host
    for host in ["100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1"] {
        assert!(is_allowed_local_host(host), "{host}");
    }
}

#[test]
fn tailscale_addresses_are_a_subset_of_local_ones_inside_cgnat() {
    // what this machine has depends on whether Tailscale is running: only the filter is checked
    let local: Vec<String> = net::local_ipv4_addresses().iter().map(|a| a.ip.to_string()).collect();
    let tailscale = net::tailscale_ipv4_addresses();
    for entry in &tailscale {
        assert!(is_tailscale_host(&entry.ip.to_string()), "{entry:?}");
        assert!(local.contains(&entry.ip.to_string()), "{entry:?}");
    }
    assert_eq!(tailscale.len(), local.iter().filter(|ip| is_tailscale_host(ip)).count());
    // the tunnel interfaces (utun* on a Mac, the Tailscale adapter on Windows) come first
    if let Some(first_other) = tailscale.iter().position(|a| !net::is_tunnel(&a.name)) {
        assert!(!tailscale[first_other..].iter().any(|a| net::is_tunnel(&a.name)), "tunnel interfaces come first: {tailscale:?}");
    }
}

#[test]
fn sse_frame_parser_blank_lines_chunks_and_comments() {
    let mut parser = SseFrameParser::new();
    let raw = ": keepalive\n\nevent: hello\ndata: {\"event\":\"hello\"}\r\n\r\nevent: changed\ndata: {\"event\":\ndata: \"changed\"}\n\n";
    // fed three bytes at a time: chunk edges anywhere keep the blank lines
    let mut frames: Vec<String> = Vec::new();
    for chunk in raw.as_bytes().chunks(3) {
        frames.extend(parser.feed(chunk));
    }
    assert_eq!(frames, ["{\"event\":\"hello\"}", "{\"event\":\n\"changed\"}"]);
}

#[test]
fn anchor_helper_and_peak_downsample() {
    let word = |w: &str, s: f64, e: f64| Word { w: w.into(), s, e, est: false, extra: Extra::new() };
    let lyrics = LyricsFile {
        source: None,
        lines: vec![LyricLine { text: "첫 번째 줄".into(), start: 10.0, end: 13.0, words: vec![word("첫", 10.0, 11.0), word("번째", 11.1, 12.0)], section: None, extra: Extra::new() }],
        extra: Extra::new(),
    };
    let anchor = anchor_for(11.5, Some(&lyrics), 0.2).expect("an anchor");
    assert_eq!(anchor.line, 1);
    assert_eq!(anchor.word, 1);
    assert_eq!(anchor.text, "번째");

    let mut floats = vec![0.0f32; 4096];
    floats[100] = 0.75;
    floats[3000] = -0.9;
    let full = Peaks::compute(&floats, 1, 16).unwrap();
    let down = LinkPeaks::downsample(&full, 44100.0, 32);
    assert!(down.mins.len() <= 32);
    assert_eq!(down.mins.len(), down.maxs.len());
    assert!(down.top > 0.89, "{}", down.top);
}

fn batch(ops: Vec<Value>) -> LinkOpBatchRequest {
    serde_json::from_value(json!({"client_id": "dev-jphone", "ops": ops})).unwrap()
}

fn statuses(r: &LinkOpBatchResponse) -> Vec<&str> {
    r.receipts.iter().map(|r| r.status.as_str()).collect()
}

/// choose_candidate carries the `cache_key` of the fix the phone heard: a fix made again since (another file
/// version) is refused with `candidate_version_changed`, the same key is chosen, no key (an older phone) passes.
#[test]
fn choose_candidate_refuses_a_fix_made_again_since_it_was_heard() {
    let base = TempDir::new("version");
    let dir = make_temp_project(&base.0, "version-closed");
    std::fs::write(dir.join("cand1.wav"), b"c1").unwrap();
    std::fs::write(dir.join("candidates.json"), r#"{"schema_version":1,"candidates":[{"id":"c-for-m1","slot":1,"label":"Fix 1","file":"cand1.wav","mark_id":"m1valid"}]}"#).unwrap();
    let add = apply_closed(&dir, &batch(vec![json!({"op_id": "op-add", "type": "add_mark", "mark_id": "m1valid", "start": 20.0, "end": 21.0})])).unwrap().unwrap();
    assert_eq!(statuses(&add), ["applied"]);
    let state = state_of_folder(&dir).expect("a state");
    let heard = state.assets.iter().find(|a| a.asset_id == "cand:c-for-m1").expect("the fix is an asset").cache_key.clone();
    let resp = apply_closed(
        &dir,
        &batch(vec![
            json!({"op_id": "op-old", "type": "choose_candidate", "mark_id": "m1valid", "candidate_id": "c-for-m1", "expected_cache_key": "0123456789abcdef01234567"}),
            json!({"op_id": "op-heard", "type": "choose_candidate", "mark_id": "m1valid", "candidate_id": "c-for-m1", "expected_cache_key": heard}),
            json!({"op_id": "op-no-key", "type": "choose_candidate", "mark_id": "m1valid", "candidate_id": "c-for-m1"}),
        ]),
    )
    .unwrap()
    .unwrap();
    assert_eq!(statuses(&resp), ["rejected", "applied", "applied"]);
    assert_eq!(resp.receipts[0].reason.as_deref(), Some("candidate_version_changed"));
    // the op keeps the key through a round trip, and an op without one writes none
    let op: aftertake_core::model::link::LinkOp = serde_json::from_value(json!({"op_id": "o", "type": "choose_candidate", "expected_cache_key": "k"})).unwrap();
    assert_eq!(op.expected_cache_key.as_deref(), Some("k"));
    assert_eq!(serde_json::to_value(&op).unwrap()["expected_cache_key"], json!("k"));
    let bare: aftertake_core::model::link::LinkOp = serde_json::from_value(json!({"op_id": "o", "type": "choose_candidate"})).unwrap();
    assert!(serde_json::to_value(&bare).unwrap().get("expected_cache_key").is_none());
}

#[test]
fn real_apply_mobile_ops_closed_and_corrupt_marks() {
    let base = TempDir::new("closed");
    let dir = make_temp_project(&base.0, "real-closed");
    // two fixes on disk, for two different markers
    std::fs::write(dir.join("cand1.wav"), b"c1").unwrap();
    std::fs::write(dir.join("cand2.wav"), b"c2").unwrap();
    let candidates = |extra: &str| {
        format!(
            r#"{{"schema_version":1,"candidates":[{{"id":"c-for-m1","slot":1,"label":"Fix 1","file":"cand1.wav","mark_id":"m1valid"}},{{"id":"c-for-m2","slot":2,"label":"Fix 2","file":"cand2.wav","mark_id":"m2other"}}{extra}]}}"#
        )
    };
    std::fs::write(dir.join("candidates.json"), candidates("")).unwrap();

    // 1. a safe id in place of ../escape, a band outside 20 Hz..Nyquist refused, trigger_master refused when
    //    the project is not open
    let resp1 = apply_closed(
        &dir,
        &batch(vec![
            json!({"op_id": "op-band", "type": "add_mark", "mark_id": "mbadband", "start": 5.0, "end": 6.0, "fmin": 5.0, "fmax": 50000.0}),
            json!({"op_id": "op-add-1", "type": "add_mark", "mark_id": "../escape/path", "start": 10.0, "end": 11.0, "kind": "noise", "note": "klik"}),
            json!({"op_id": "op-add-2", "type": "add_mark", "mark_id": "m1valid", "start": 20.0, "end": 21.0, "kind": "beat"}),
            json!({"op_id": "op-master", "type": "trigger_master"}),
        ]),
    )
    .unwrap()
    .expect("a project");
    assert_eq!(resp1.receipts[0].status, "rejected");
    assert_eq!(resp1.receipts[0].reason.as_deref(), Some("invalid_band"));
    assert_eq!(resp1.receipts[1].status, "applied");
    assert_ne!(resp1.receipts[1].mark_id.as_deref(), Some("../escape/path"));
    assert!(is_valid_mark_id(resp1.receipts[1].mark_id.as_deref().unwrap_or("")));
    assert_eq!(resp1.receipts[2].status, "applied");
    assert_eq!(resp1.receipts[2].mark_id.as_deref(), Some("m1valid"));
    assert_eq!(resp1.receipts[3].status, "rejected");
    assert_eq!(resp1.receipts[3].reason.as_deref(), Some("project_not_open"));

    // 2. a fix of another marker is refused, the marker's own is chosen, an op sent again is a duplicate
    let resp2 = apply_closed(
        &dir,
        &batch(vec![
            json!({"op_id": "op-choose-wrong", "type": "choose_candidate", "mark_id": "m1valid", "candidate_id": "c-for-m2"}),
            json!({"op_id": "op-choose-ok", "type": "choose_candidate", "mark_id": "m1valid", "candidate_id": "c-for-m1"}),
            json!({"op_id": "op-add-2", "type": "add_mark", "mark_id": "m1valid", "start": 20.0, "end": 21.0}),
        ]),
    )
    .unwrap()
    .unwrap();
    assert_eq!(resp2.receipts[0].status, "rejected");
    assert_eq!(resp2.receipts[0].reason.as_deref(), Some("candidate_not_found"));
    assert_eq!(statuses(&resp2)[1..], ["applied", "duplicate"]);
    let receipts: MobileReceiptsFile = serde_json::from_slice(&std::fs::read(dir.join(RECEIPTS)).unwrap()).unwrap();
    assert!(receipts.applied_ops.contains_key("dev-jphone:op-add-2"));

    // 2b. 보관 from the phone on a project that is not open: kept in app.json (its other settings stay), the
    // chosen fix and another marker's fix are refused, and the put-away fix leaves the state the phone gets
    std::fs::write(dir.join("cand3.wav"), b"c3").unwrap();
    std::fs::write(dir.join("candidates.json"), candidates(r#",{"id":"c-spare-m1","slot":3,"label":"Fix 3","file":"cand3.wav","mark_id":"m1valid"}"#)).unwrap();
    std::fs::write(dir.join("app.json"), r#"{"schema_version":1,"lyrics_offset":0.25}"#).unwrap();
    let marks_before = std::fs::read(dir.join("marks.json")).unwrap();
    let resp2b = apply_closed(
        &dir,
        &batch(vec![
            json!({"op_id": "op-put-chosen", "type": "archive_candidate", "mark_id": "m1valid", "candidate_id": "c-for-m1"}),
            json!({"op_id": "op-put-other", "type": "archive_candidate", "mark_id": "m1valid", "candidate_id": "c-for-m2"}),
            json!({"op_id": "op-put-ok", "type": "archive_candidate", "mark_id": "m1valid", "candidate_id": "c-spare-m1"}),
        ]),
    )
    .unwrap()
    .unwrap();
    assert_eq!(statuses(&resp2b), ["rejected", "rejected", "applied"]);
    assert_eq!(resp2b.receipts[0].reason.as_deref(), Some("candidate_chosen"));
    assert_eq!(resp2b.receipts[1].reason.as_deref(), Some("candidate_not_found"));
    let settings: AppSettingsFile = serde_json::from_slice(&std::fs::read(dir.join("app.json")).unwrap()).unwrap();
    assert_eq!(settings.archived_candidates, Some(vec!["c-spare-m1".to_string()]));
    assert_eq!(settings.lyrics_offset, 0.25);
    assert_eq!(std::fs::read(dir.join("marks.json")).unwrap(), marks_before);
    let state = state_of_folder(&dir).expect("a state");
    assert_eq!(state.candidates.iter().map(|c| c.id.as_str()).collect::<Vec<_>>(), ["c-for-m1", "c-for-m2"]);
    assert_eq!(state.candidates.iter().map(|c| c.stored_number()).collect::<Vec<_>>(), [Some(1), Some(1)]); // per marker
    assert!(!state.assets.iter().any(|a| a.asset_id == "cand:c-spare-m1"));

    // 3. a marks.json that does not read is refused and never written over
    let corrupt = b"{corrupt json!".to_vec();
    std::fs::write(dir.join("marks.json"), &corrupt).unwrap();
    let resp3 = apply_closed(&dir, &batch(vec![json!({"op_id": "op-after-corrupt", "type": "add_mark", "start": 30.0, "end": 30.0})])).unwrap().unwrap();
    assert_eq!(resp3.receipts[0].status, "rejected");
    assert_eq!(resp3.receipts[0].reason.as_deref(), Some("marks_unreadable"));
    assert_eq!(std::fs::read(dir.join("marks.json")).unwrap(), corrupt);
}

/// The Mac test's providers: the project's files as they are, its own receipts for the ops.
struct TestHost {
    dir: PathBuf,
    slug: String,
    receipts: Mutex<MobileReceiptsFile>,
}

impl LinkHost for TestHost {
    fn projects(&self) -> Vec<LinkProjectSummary> {
        let marks = read_marks(&self.dir);
        vec![serde_json::from_value(json!({"slug": self.slug, "title": "테스트 곡", "kind": "song", "duration": 120, "marks_count": marks.len(), "resolved_count": 0, "has_master": false, "open_on_mac": true})).unwrap()]
    }

    fn state(&self, slug: &str) -> Option<LinkProjectState> {
        if slug != self.slug {
            return None;
        }
        let meta: ProjectMeta = serde_json::from_slice(&std::fs::read(self.dir.join("project.json")).ok()?).ok()?;
        let marks = read_marks(&self.dir);
        let asset: LinkAsset = serde_json::from_value(json!({"asset_id": "original", "label": "원본", "kind": "original", "format": "wav", "sample_rate": 44100, "channels": 2, "size_bytes": 1068, "cache_key": "orig-k"})).unwrap();
        Some(LinkProjectState {
            schema_version: 1,
            revision: format!("rev-{}", marks.len()),
            project: meta,
            lyrics: None,
            lyrics_offset: 0.0,
            marks,
            candidates: Vec::new(),
            master: None,
            codec: None,
            assets: vec![asset],
            peaks: None,
            extra: Extra::new(),
        })
    }

    fn project_dir(&self, slug: &str) -> Option<PathBuf> {
        (slug == self.slug).then(|| self.dir.clone())
    }

    fn apply_ops(&self, slug: &str, request: &LinkOpBatchRequest) -> Result<Option<LinkOpBatchResponse>> {
        if slug != self.slug {
            return Ok(None);
        }
        let mut receipts = self.receipts.lock().unwrap();
        let mut marks = read_marks(&self.dir);
        let mut out = Vec::new();
        for op in &request.ops {
            let key = format!("{}:{}", request.client_id, op.op_id);
            if let Some(prior) = receipts.applied_ops.get(&key) {
                out.push(LinkOpReceipt { op_id: op.op_id.clone(), status: "duplicate".into(), mark_id: Some(prior.clone()), reason: None, extra: Extra::new() });
                continue;
            }
            let id = op.mark_id.clone().unwrap_or_else(|| "m1".into());
            marks.push(serde_json::from_value(json!({"id": id, "start": op.start.unwrap_or(1.0), "end": op.end.unwrap_or(1.0), "kind": "noise", "note": op.note.clone().unwrap_or_default(), "amount": "normal", "keep": ["melody", "timing"], "status": "open", "created": "", "updated": "", "source": "ios"})).unwrap());
            receipts.applied_ops.insert(key, id.clone());
            out.push(LinkOpReceipt { op_id: op.op_id.clone(), status: "applied".into(), mark_id: Some(id), reason: None, extra: Extra::new() });
        }
        std::fs::write(self.dir.join("marks.json"), serde_json::to_vec(&MarksFile::new(marks.clone())).unwrap()).unwrap();
        Ok(Some(LinkOpBatchResponse { receipts: out, revision: format!("rev-{}", marks.len()), extra: Extra::new() }))
    }
}

fn read_marks(dir: &Path) -> Vec<aftertake_core::model::Mark> {
    std::fs::read(dir.join("marks.json")).ok().and_then(|b| serde_json::from_slice::<MarksFile>(&b).ok()).map(|m| m.marks).unwrap_or_default()
}

fn test_server(host: Arc<TestHost>, cache: &Path) -> LinkServer {
    let mut options = LinkOptions::new(cache);
    options.bind_host = IpAddr::from([127, 0, 0, 1]);
    options.port = 0;
    options.server_id = Some("srv-test-1".into());
    options.server_name = "TestMac".into();
    options.app_version = "0.1.0".into();
    LinkServer::start(options, host).unwrap()
}

#[test]
fn link_server_auth_range_ops_and_sse() {
    let base = TempDir::new("server");
    let project = make_temp_project(&base.0, "test-song");
    let slug = "test-song";
    let host = Arc::new(TestHost { dir: project.clone(), slug: slug.into(), receipts: Mutex::new(MobileReceiptsFile::default()) });

    let server1 = test_server(host.clone(), &base.0.join("cache"));
    let addr1 = server1.local_addr();

    // 1. /info is public and says the server's id and port
    let info = get(addr1, "/api/v1/info", None, &[]);
    assert_eq!(info.status, 200);
    assert_eq!(info.json()["server_id"], "srv-test-1");
    assert_eq!(info.json()["port"], addr1.port());

    // 2. pairing is closed until opened: 403
    assert_eq!(pair(addr1, &server1.pin(), "dev1").status, 403);

    // 3. open: a wrong PIN is 403 five times, then 429; the PIN changed after the five
    server1.open_pairing(Duration::from_secs(60));
    let initial = server1.pin();
    let wrong = if initial == "000000" { "111111" } else { "000000" };
    for attempt in 0..6 {
        assert_eq!(pair(addr1, wrong, "dev1").status, if attempt < 5 { 403 } else { 429 }, "attempt {attempt}");
    }
    assert_ne!(server1.pin(), initial);
    server1.stop();

    // 4. a fresh server: pairing changes the PIN and gives a token kept only as its SHA-256; a token in the
    //    query is not a token
    let server2 = test_server(host, &base.0.join("cache"));
    let addr2 = server2.local_addr();
    server2.open_pairing(Duration::from_secs(60));
    let pre_pair = server2.pin();
    let paired = pair(addr2, &pre_pair, "dev-jphone");
    assert_eq!(paired.status, 200);
    assert_eq!(paired.json()["server_id"], "srv-test-1");
    let token = paired.json()["token"].as_str().unwrap().to_string();
    assert_ne!(server2.pin(), pre_pair);
    assert!(server2.store().device_for_token_hash(&token).is_none());
    assert!(server2.store().device_for_token_hash(&sha256_hex(&token)).is_some());
    assert_eq!(get(addr2, &format!("/api/v1/events?token={token}"), None, &[]).status, 401);

    // a POST that is not JSON: 415
    let not_json = request(addr2, "POST", "/api/v1/pair", &[("Content-Type", "text/plain")], Some(b"{}"));
    assert_eq!(not_json.status, 415);

    // 5. a range is 206; an If-Range of another version gives it whole (200); the same ETag is 304 with no
    //    Content-Length
    let asset = format!("/api/v1/projects/{slug}/assets/original");
    let part = get(addr2, &asset, Some(&token), &[("Range", "bytes=0-63")]);
    assert_eq!(part.status, 206);
    assert_eq!(part.body.len(), 64);
    let etag = part.header("ETag").expect("an ETag").to_string();
    let whole = get(addr2, &asset, Some(&token), &[("Range", "bytes=0-63"), ("If-Range", "\"stale-etag\"")]);
    assert_eq!(whole.status, 200);
    assert!(whole.body.len() > 64);
    let same = get(addr2, &asset, Some(&token), &[("If-None-Match", &etag)]);
    assert_eq!(same.status, 304);
    assert!(same.header("Content-Length").is_none());

    // 6. ops, and the same op again
    let ops = json!({"client_id": "dev-jphone", "ops": [{"op_id": "op-unique-1", "type": "add_mark", "mark_id": "m-ios1", "start": 4.5, "end": 4.5, "kind": "noise", "note": "klik"}]});
    let first = post_json(addr2, &format!("/api/v1/projects/{slug}/ops"), Some(&token), &ops);
    assert_eq!(first.status, 200);
    assert_eq!(first.json()["receipts"][0]["status"], "applied");
    let again = post_json(addr2, &format!("/api/v1/projects/{slug}/ops"), Some(&token), &ops);
    assert_eq!(again.json()["receipts"][0]["status"], "duplicate");

    // 7. the event stream: hello, then the change told after it
    let mut events = Events::open(addr2, &token);
    assert_eq!(events.status, 200);
    let hello = events.next(Duration::from_secs(5)).expect("hello");
    assert_eq!(hello["event"], "hello");
    server2.broadcast_change(Some(slug));
    let changed = events.next_named("changed", Duration::from_secs(5)).expect("a changed event");
    assert_eq!(changed["slug"], slug);
}

/// The same socket requests, peer policy, pairing links and live stream budget as LinkPolicyTests.
#[test]
fn shared_link_http_contract() {
    use aftertake_core::link::server::peer_allowed;
    use serde::Deserialize;

    #[derive(Deserialize)]
    struct Peer {
        ip: IpAddr,
        allow_lan: bool,
        status: u16,
    }
    #[derive(Deserialize)]
    struct Request {
        name: String,
        raw: String,
        status: u16,
    }
    #[derive(Deserialize)]
    struct Pairing {
        allow_lan: bool,
        candidates: Vec<String>,
        hosts: Vec<String>,
    }
    #[derive(Deserialize)]
    struct Streams {
        limit: usize,
        accepted: u16,
        overflow: u16,
    }
    #[derive(Deserialize)]
    struct Contract {
        peers: Vec<Peer>,
        requests: Vec<Request>,
        pairing: Vec<Pairing>,
        sse: Streams,
    }
    let contract: Contract = serde_json::from_str(include_str!("../../../contract/cases/link-http.json")).unwrap();
    // The socket peer cannot be supplied by a header. Exercise the accept loop's predicate directly.
    for peer in contract.peers {
        assert!(matches!(peer.status, 200 | 403));
        assert_eq!(peer_allowed(peer.ip, peer.allow_lan), peer.status == 200, "{}", peer.ip);
    }

    let base = TempDir::new("contract");
    let host = Arc::new(TestHost {
        dir: base.0.clone(),
        slug: "contract".into(),
        receipts: Mutex::new(MobileReceiptsFile::default()),
    });
    for case in contract.pairing {
        let mut options = LinkOptions::new(&base.0);
        assert!(!options.allow_lan);
        options.allow_lan = case.allow_lan;
        options.bind_host = IpAddr::from([127, 0, 0, 1]);
        options.port = 0;
        let server = LinkServer::start(options, host.clone()).unwrap();
        let mut hosts = Vec::new();
        for candidate in case.candidates {
            if let Some(payload) = server.pairing_payload(Some(&candidate)) {
                let parsed = LinkPairingPayload::parse(&payload.url_string()).unwrap();
                assert_eq!(parsed.port, server.port());
                assert_eq!(parsed.host, candidate);
                hosts.push(parsed.host);
            }
        }
        assert_eq!(hosts, case.hosts);
    }

    let server = test_server(host, &base.0);
    let addr = server.local_addr();
    for case in contract.requests {
        let reply = link_client::raw(addr, case.raw.as_bytes()).unwrap();
        assert_eq!(reply.status, case.status, "{}", case.name);
    }

    server.open_pairing(Duration::from_secs(60));
    let token = pair(addr, &server.pin(), "contract-device").json()["token"].as_str().unwrap().to_owned();
    let sse = contract.sse;
    assert_eq!(sse.limit, 32);
    let mut streams = Vec::new();
    for i in 0..sse.limit {
        let events = Events::open(addr, &token);
        assert_eq!(events.status, sse.accepted, "stream {i}");
        assert_eq!(events.header("Content-Type"), Some("text/event-stream; charset=utf-8"));
        streams.push(events);
    }
    assert_eq!(Events::open(addr, &token).status, sse.overflow);
    assert_eq!(server.connected_clients(), sse.limit);
}
