//! AfterTake Link: the wire types and helpers shared by the desktop app and the iPhone app
//! (`Sync/LinkProtocol.swift`). The server itself is the app's; this is what both ends say to each other.

use std::collections::{BTreeMap, VecDeque};

use serde::{Deserialize, Serialize};

use super::candidates::Candidate;
use super::lenient::{int, opt_int};
use super::master::{CodecFile, MasterFile};
use super::song::{Anchor, LyricsFile, Mark, MarkAmount, MarkKind, ProjectMeta};
use super::{Extra, SCHEMA_VERSION};
use crate::analysis::Peaks;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkServerInfo {
    #[serde(deserialize_with = "int")]
    pub schema_version: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_id: Option<String>,
    pub server_name: String,
    pub app_version: String,
    #[serde(deserialize_with = "int")]
    pub port: i64,
    pub requires_pairing: bool,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkPairRequest {
    pub pin: String,
    pub device_name: String,
    pub device_id: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkPairResponse {
    pub token: String,
    pub device_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_id: Option<String>,
    pub server_name: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkPairedDevice {
    pub id: String,
    pub name: String,
    pub paired_at: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkProjectSummary {
    pub slug: String,
    pub title: String,
    pub kind: String,
    pub duration: f64,
    #[serde(deserialize_with = "int")]
    pub marks_count: i64,
    #[serde(deserialize_with = "int")]
    pub resolved_count: i64,
    pub has_master: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated: Option<String>,
    /// The wire name predates Windows: true while the project is open in the desktop app that serves it.
    pub open_on_mac: bool,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkAsset {
    pub asset_id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark_id: Option<String>,
    /// "original" | "master" | "candidate" | "codec"
    pub kind: String,
    /// "wav" | "f32"
    pub format: String,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub sample_rate: Option<i64>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub channels: Option<i64>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub size_bytes: Option<i64>,
    pub cache_key: String,
    #[serde(flatten)]
    pub extra: Extra,
}

/// The waveform sent to the phone: at most 1600 blocks.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkPeaks {
    #[serde(deserialize_with = "int")]
    pub block_size: i64,
    pub sample_rate: f64,
    pub top: f32,
    pub mins: Vec<f32>,
    pub maxs: Vec<f32>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl LinkPeaks {
    pub const MAX_BINS: usize = 1600;

    pub fn downsample(peaks: &Peaks, sample_rate: f64, max_bins: usize) -> LinkPeaks {
        let count = peaks.mins.len();
        if !(count > max_bins && max_bins > 0) {
            return LinkPeaks {
                block_size: peaks.block_size as i64,
                sample_rate,
                top: peaks.top,
                mins: peaks.mins.clone(),
                maxs: peaks.maxs.clone(),
                extra: Extra::new(),
            };
        }
        let step = count.div_ceil(max_bins);
        let mut mins = Vec::with_capacity(count.div_ceil(step));
        let mut maxs = Vec::with_capacity(count.div_ceil(step));
        let mut i = 0;
        while i < count {
            let end = count.min(i + step);
            mins.push(peaks.mins[i..end].iter().copied().fold(f32::MAX, f32::min));
            maxs.push(peaks.maxs[i..end].iter().copied().fold(f32::MIN, f32::max));
            i = end;
        }
        LinkPeaks { block_size: (peaks.block_size * step) as i64, sample_rate, top: peaks.top, mins, maxs, extra: Extra::new() }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkProjectState {
    #[serde(deserialize_with = "int")]
    pub schema_version: i64,
    pub revision: String,
    pub project: ProjectMeta,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lyrics: Option<LyricsFile>,
    pub lyrics_offset: f64,
    pub marks: Vec<Mark>,
    pub candidates: Vec<Candidate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub master: Option<MasterFile>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codec: Option<CodecFile>,
    pub assets: Vec<LinkAsset>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peaks: Option<LinkPeaks>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LinkOpType {
    AddMark,
    UpdateMark,
    DeleteMark,
    ChooseCandidate,
    ReopenMark,
    /// 보관: put a fixed version (`candidate_id` of `mark_id`) away. The chosen one is refused.
    ArchiveCandidate,
    #[serde(rename = "request_ai")]
    RequestAI,
    TriggerRender,
    TriggerMaster,
}

/// One thing the phone asks the desktop app to do. `op_id` makes it safe to send twice.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkOp {
    pub op_id: String,
    #[serde(rename = "type")]
    pub op_type: LinkOpType,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<MarkKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub amount: Option<MarkAmount>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmin: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fmax: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clear_band: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep_original: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub requested: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created: Option<String>,
    /// choose_candidate: the `cache_key` of the fix the phone heard. A fix made again since (another file
    /// version) is refused with `candidate_version_changed`; none (an older phone) passes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_cache_key: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkOpBatchRequest {
    pub client_id: String,
    pub ops: Vec<LinkOp>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkOpReceipt {
    pub op_id: String,
    /// "applied" | "duplicate" | "rejected"
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkOpBatchResponse {
    pub receipts: Vec<LinkOpReceipt>,
    pub revision: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LinkEvent {
    /// "changed" | "hello" | "ping"
    pub event: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slug: Option<String>,
    pub at: String,
    #[serde(flatten)]
    pub extra: Extra,
}

/// The app's receipts for the phone's ops (so one applied twice is answered "duplicate").
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MobileReceiptsFile {
    #[serde(deserialize_with = "int")]
    pub schema_version: i64,
    pub applied_ops: BTreeMap<String, String>,
    /// Oldest first. Older clients only wrote the lookup map.
    #[serde(default, skip_serializing_if = "VecDeque::is_empty")]
    pub applied_order: VecDeque<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl Default for MobileReceiptsFile {
    fn default() -> Self {
        MobileReceiptsFile { schema_version: SCHEMA_VERSION, applied_ops: BTreeMap::new(), applied_order: VecDeque::new(), extra: Extra::new() }
    }
}

/// What the pairing QR code says: `aftertake-link://pair?host=…&port=…&pin=…[&name=…]`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinkPairingPayload {
    pub host: String,
    pub port: u16,
    pub pin: String,
    pub name: Option<String>,
}

impl LinkPairingPayload {
    pub fn url_string(&self) -> String {
        let mut s = format!(
            "aftertake-link://pair?host={}&port={}&pin={}",
            percent_encode(&self.host),
            self.port,
            percent_encode(&self.pin)
        );
        if let Some(name) = self.name.as_deref().filter(|n| !n.is_empty()) {
            s.push_str("&name=");
            s.push_str(&percent_encode(name));
        }
        s
    }

    pub fn parse(url: &str) -> Option<LinkPairingPayload> {
        let (scheme, rest) = url.split_once("://")?;
        if !scheme.eq_ignore_ascii_case("aftertake-link") {
            return None;
        }
        let (host, query) = rest.split_once('?')?;
        if !host.trim_end_matches('/').eq_ignore_ascii_case("pair") {
            return None;
        }
        let query = query.split('#').next().unwrap_or("");
        let value = |k: &str| {
            query.split('&').find_map(|item| {
                let (name, v) = item.split_once('=').unwrap_or((item, ""));
                (percent_decode(name)? == k).then(|| percent_decode(v)).flatten()
            })
        };
        let host = value("host").filter(|h| !h.is_empty())?;
        let port: u16 = value("port")?.parse().ok().filter(|p| *p > 0)?;
        let pin = value("pin").filter(|p| !p.is_empty())?;
        Some(LinkPairingPayload { host, port, pin, name: value("name") })
    }
}

/// Percent-encodes what a URL query value may not hold (`URLComponents` leaves these alone: letters, digits
/// and `-._~!$'()*+,;:@/?`; `&` and `=` would end the value, so they are encoded here).
fn percent_encode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        let keep = b.is_ascii_alphanumeric() || b"-._~!$'()*,;:@/?".contains(&b);
        if keep {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn percent_decode(s: &str) -> Option<String> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = s.get(i + 1..i + 3)?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn round3(v: f64) -> f64 {
    (v * 1000.0).round() / 1000.0
}

/// The lyric word a time sits on: the word it is inside, else the next one within 1.5 s, else the last one
/// before it, else the first word. None without words.
pub fn anchor_for(t: f64, lyrics: Option<&LyricsFile>, offset: f64) -> Option<Anchor> {
    struct Flat<'a> {
        line: i64,
        index: i64,
        text: &'a str,
        s: f64,
        e: f64,
        est: bool,
    }
    let mut words = Vec::new();
    for (li, line) in lyrics?.lines.iter().enumerate() {
        for (wi, w) in line.words.iter().enumerate() {
            words.push(Flat { line: li as i64 + 1, index: wi as i64, text: &w.w, s: w.s + offset, e: w.e + offset, est: w.est });
        }
    }
    let chosen = words
        .iter()
        .find(|w| t >= w.s && t <= w.e)
        .or_else(|| words.iter().find(|w| w.s >= t && w.s - t <= 1.5))
        .or_else(|| words.iter().rev().find(|w| w.e <= t))
        .or(words.first())?;
    Some(Anchor {
        line: chosen.line,
        word: chosen.index,
        text: chosen.text.to_string(),
        word_start: round3(chosen.s),
        offset: round3(t - chosen.s),
        est: chosen.est,
        extra: Extra::new(),
    })
}

/// Incremental WHATWG SSE parser working on raw bytes, so blank-line event delimiters are never skipped.
/// Lines and events past 64 KiB are dropped to keep memory bounded.
#[derive(Debug, Default, Clone)]
pub struct SseFrameParser {
    line: Vec<u8>,
    discarding_long_line: bool,
    data_lines: Vec<String>,
    data_bytes: usize,
}

impl SseFrameParser {
    const MAX_LINE_BYTES: usize = 64 * 1024;
    const MAX_EVENT_BYTES: usize = 64 * 1024;

    pub fn new() -> Self {
        Self::default()
    }

    /// Feeds bytes; returns the payload of every event they complete.
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<String> {
        bytes.iter().filter_map(|b| self.feed_byte(*b)).collect()
    }

    pub fn feed_byte(&mut self, byte: u8) -> Option<String> {
        if byte == b'\n' {
            if self.line.last() == Some(&b'\r') {
                self.line.pop();
            }
            let discarded = std::mem::replace(&mut self.discarding_long_line, false);
            let line = String::from_utf8_lossy(&std::mem::take(&mut self.line)).into_owned();
            return if discarded { None } else { self.process_line(&line) };
        }
        if !self.discarding_long_line {
            if self.line.len() < Self::MAX_LINE_BYTES {
                self.line.push(byte);
            } else {
                self.discarding_long_line = true;
                self.line.clear();
            }
        }
        None
    }

    fn process_line(&mut self, line: &str) -> Option<String> {
        if line.is_empty() {
            if self.data_lines.is_empty() {
                return None;
            }
            self.data_bytes = 0;
            return Some(std::mem::take(&mut self.data_lines).join("\n"));
        }
        if line.starts_with(':') {
            return None;
        }
        let (field, value) = match line.split_once(':') {
            Some((f, rest)) => (f, rest.strip_prefix(' ').unwrap_or(rest)),
            None => (line, ""),
        };
        if field == "data" {
            if self.data_bytes + value.len() <= Self::MAX_EVENT_BYTES {
                self.data_lines.push(value.to_string());
                self.data_bytes += value.len();
            } else {
                self.data_lines.clear();
                self.data_bytes = 0;
            }
        }
        None
    }
}

/// A mark id the phone may send: 1 to 32 of `a-z 0-9 _ -`, starting with a letter or a digit.
pub fn is_valid_mark_id(id: &str) -> bool {
    let lower = |c: char| c.is_ascii_lowercase() || c.is_ascii_digit();
    let mut chars = id.chars();
    let count = id.chars().count();
    (1..=32).contains(&count) && chars.next().is_some_and(lower) && chars.all(|c| lower(c) || c == '_' || c == '-')
}

fn bare_host(raw: &str) -> String {
    let mut host = raw.trim().to_lowercase();
    if host.starts_with('[') && host.ends_with(']') {
        host = host[1..host.len() - 1].to_string();
    }
    if let Some(at) = host.find('%') {
        host.truncate(at);
    }
    host
}

fn octets(host: &str) -> Option<[u8; 4]> {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() != 4 {
        return None;
    }
    let mut out = [0u8; 4];
    for (i, p) in parts.iter().enumerate() {
        // Swift's UInt8("…"): digits only (a leading + is taken, as there)
        let digits = p.strip_prefix('+').unwrap_or(p);
        if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        out[i] = digits.parse().ok()?;
    }
    Some(out)
}

/// A Tailscale address: IPv4 inside 100.64.0.0/10 (CGNAT, what a tailnet hands out) or IPv6 inside
/// Tailscale's ULA prefix fd7a:115c:a1e0::/48. Brackets and a zone suffix are accepted.
pub fn is_tailscale_host(raw: &str) -> bool {
    let host = bare_host(raw);
    if host.is_empty() {
        return false;
    }
    if host.split('.').count() == 4 {
        return octets(&host).is_some_and(|o| o[0] == 100 && (64..=127).contains(&o[1]));
    }
    let groups: Vec<&str> = host.split(':').collect();
    if !(4..=8).contains(&groups.len()) {
        return false;
    }
    let head: Vec<Option<u16>> = groups[..3].iter().map(|g| u16::from_str_radix(g, 16).ok()).collect();
    head == [Some(0xfd7a), Some(0x115c), Some(0xa1e0)]
}

/// A host the Link server may be reached at: this machine, the local network, or a tailnet. Never a public
/// address.
pub fn is_allowed_local_host(raw: &str) -> bool {
    let host = bare_host(raw);
    if host.is_empty() {
        return false;
    }
    if host == "localhost" || host.ends_with(".local") {
        return true;
    }
    if let Some([a, b, _, _]) = octets(&host) {
        return a == 127
            || a == 10
            || (a == 172 && (16..=31).contains(&b))
            || (a == 192 && b == 168)
            || (a == 169 && b == 254)
            || (a == 100 && (64..=127).contains(&b));
    }
    if host == "::1" || host == "0:0:0:0:0:0:0:1" {
        return true;
    }
    if host.starts_with("fe80:") || host.starts_with("fc") || host.starts_with("fd") {
        return host.contains(':');
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn lyrics() -> LyricsFile {
        serde_json::from_value(json!({"lines": [
            {"text": "가 나", "start": 1.0, "end": 3.0, "words": [
                {"w": "가", "s": 1.0, "e": 1.5, "est": false}, {"w": "나", "s": 2.0, "e": 3.0, "est": true}]},
            {"text": "다", "start": 10.0, "end": 11.0, "words": [{"w": "다", "s": 10.0, "e": 11.0, "est": false}]}]})).unwrap()
    }

    #[test]
    fn a_time_is_anchored_to_the_word_it_is_on() {
        let l = lyrics();
        let at = |t: f64| anchor_for(t, Some(&l), 0.0).map(|a| (a.line, a.word, a.text, a.offset));
        assert_eq!(at(1.2), Some((1, 0, "가".into(), 0.2)));          // inside a word
        assert_eq!(at(1.7), Some((1, 1, "나".into(), -0.3)));         // between words: the next one, if near
        assert_eq!(at(5.0), Some((1, 1, "나".into(), 3.0)));          // far from the next: the last one before
        assert_eq!(at(0.2), Some((1, 0, "가".into(), -0.8)));         // before everything, within 1.5 s
        assert_eq!(at(30.0), Some((2, 0, "다".into(), 20.0)));
        let moved = anchor_for(1.2, Some(&l), -0.5).unwrap();          // lyrics_offset moves the words
        assert_eq!((moved.word, moved.word_start, moved.offset), (1, 1.5, -0.3));   // 가 is now 0.5–1.0, 나 1.5–2.5
        assert!(anchor_for(1.0, None, 0.0).is_none());
        let empty: LyricsFile = serde_json::from_value(json!({"lines": [{"text": "", "start": 0, "end": 1, "words": []}]})).unwrap();
        assert!(anchor_for(1.0, Some(&empty), 0.0).is_none());
    }

    #[test]
    fn the_pairing_link_reads_back() {
        let p = LinkPairingPayload { host: "100.101.102.103".into(), port: 47811, pin: "428913".into(), name: Some("내 PC & 1".into()) };
        let url = p.url_string();
        assert!(url.starts_with("aftertake-link://pair?host=100.101.102.103&port=47811&pin=428913&name="));
        assert_eq!(LinkPairingPayload::parse(&url), Some(p));
        let bare = LinkPairingPayload::parse("AfterTake-Link://PAIR?pin=1&port=80&host=h").unwrap();
        assert_eq!((bare.host.as_str(), bare.port, bare.name), ("h", 80, None));
        for bad in ["http://pair?host=h&port=80&pin=1", "aftertake-link://join?host=h&port=80&pin=1",
                    "aftertake-link://pair?host=&port=80&pin=1", "aftertake-link://pair?host=h&port=0&pin=1",
                    "aftertake-link://pair?host=h&port=65536&pin=1", "aftertake-link://pair?host=h&port=80",
                    "aftertake-link://pair", "nonsense"] {
            assert_eq!(LinkPairingPayload::parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn sse_events_end_at_a_blank_line() {
        let mut p = SseFrameParser::new();
        assert_eq!(p.feed(b"data: {\"event\":\"hello\"}\n"), Vec::<String>::new());
        assert_eq!(p.feed(b"\n"), ["{\"event\":\"hello\"}"]);
        // split across reads, CRLF, a comment, a field without a value, and two data lines in one event
        assert!(p.feed(b": keep-alive\r\nevent: x\r\ndata:a\r\nda").is_empty());
        assert_eq!(p.feed(b"ta: b\r\nretry\r\n\r\n\r\n"), ["a\nb"]);
        assert!(p.feed(b"\n\n").is_empty());                     // nothing collected: no event
        let long = vec![b'x'; 70 * 1024];
        p.feed(b"data: ");
        p.feed(&long);
        assert!(p.feed(b"\n\n").is_empty());                     // a line past 64 KiB is dropped whole
        assert_eq!(p.feed(b"data: ok\n\n"), ["ok"]);
    }

    #[test]
    fn mark_ids_and_hosts_are_checked_as_on_the_mac() {
        for ok in ["m3f9a2c", "0", "a_b-c", &"a".repeat(32)] {
            assert!(is_valid_mark_id(ok), "{ok}");
        }
        for bad in ["", "M1", "_a", "-a", "a b", "가", "a.b", &"a".repeat(33)] {
            assert!(!is_valid_mark_id(bad), "{bad}");
        }
        for ok in ["100.64.0.1", "100.127.255.255", " [fd7a:115c:a1e0::1] ", "fd7a:115c:a1e0:ab12::1%en0", "FD7A:115C:A1E0::9"] {
            assert!(is_tailscale_host(ok), "{ok}");
        }
        for bad in ["100.63.0.1", "100.128.0.1", "10.0.0.1", "fd7a:115c:a1e1::1", "fd7a:115c", "", "100.64.0", "100.64.0.x"] {
            assert!(!is_tailscale_host(bad), "{bad}");
        }
        for ok in ["localhost", "studio.local", "127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.9.9", "192.168.0.7",
                   "169.254.1.1", "100.100.1.1", "::1", "[::1]", "fe80::1%en0", "fd00::1", "fc00::1"] {
            assert!(is_allowed_local_host(ok), "{ok}");
        }
        for bad in ["8.8.8.8", "172.32.0.1", "192.169.0.1", "example.com", "", "fd", "2001:db8::1", "256.1.1.1"] {
            assert!(!is_allowed_local_host(bad), "{bad}");
        }
    }

    #[test]
    fn peaks_are_thinned_for_the_phone() {
        let peaks = Peaks { frames: 640, block_size: 64, mins: (0..10).map(|i| -(i as f32)).collect(),
                            maxs: (0..10).map(|i| i as f32).collect(), top: 9.0 };
        let all = LinkPeaks::downsample(&peaks, 48000.0, 10);
        assert_eq!((all.block_size, all.mins.len()), (64, 10));
        let thin = LinkPeaks::downsample(&peaks, 48000.0, 4);       // step 3: 0-2, 3-5, 6-8, 9
        assert_eq!(thin.block_size, 192);
        assert_eq!(thin.mins, [-2.0, -5.0, -8.0, -9.0]);
        assert_eq!(thin.maxs, [2.0, 5.0, 8.0, 9.0]);
        assert_eq!(thin.top, 9.0);
        assert_eq!(LinkPeaks::downsample(&peaks, 48000.0, 0).mins.len(), 10);
    }

    #[test]
    fn an_op_of_a_kind_this_build_does_not_know_is_refused() {
        let op = json!({"op_id": "1", "type": "request_ai", "mark_id": "m1"});
        assert_eq!(serde_json::from_value::<LinkOp>(op).unwrap().op_type, LinkOpType::RequestAI);
        assert!(serde_json::from_value::<LinkOp>(json!({"op_id": "1", "type": "erase_all"})).is_err());
        assert_eq!(serde_json::to_value(LinkOpType::ArchiveCandidate).unwrap(), json!("archive_candidate"));
    }
}
