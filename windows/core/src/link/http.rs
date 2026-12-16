//! The HTTP/1.1 the Link server speaks, and no more: one request per connection, a body only with a
//! `Content-Length` (no chunked uploads), every response closes. A port of `AfterTakeLinkServer.parseHTTP`
//! and its response helpers, with the same limits and the same refusals.

use std::collections::BTreeMap;
use std::io::{self, Write};

/// Headers past this are refused (431).
pub const MAX_HEADER_BYTES: usize = 32 * 1024;
/// A body past this is refused (413): an ops batch is a few KB.
pub const MAX_BODY_BYTES: usize = 2 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq)]
pub struct Request {
    pub method: String,
    pub raw_target: String,
    /// the target before `?`, still percent-encoded
    pub path: String,
    pub query: Vec<(String, String)>,
    /// lower-case names; a name given twice keeps its last value (Content-Length twice is refused)
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
}

impl Request {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).map(String::as_str)
    }

    pub fn query(&self, name: &str) -> Option<&str> {
        self.query.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }

    /// `Authorization: Bearer <token>` (the scheme in any case). A token in the query is never read.
    pub fn bearer_token(&self) -> Option<&str> {
        let auth = self.header("authorization")?;
        let mut parts = auth.splitn(2, ' ').filter(|p| !p.is_empty());
        let (scheme, token) = (parts.next()?, parts.next()?);
        scheme.eq_ignore_ascii_case("bearer").then(|| token.trim_start_matches(' '))
    }

    /// The media type of `Content-Type`, lower case, without its parameters.
    pub fn content_type(&self) -> Option<String> {
        let ct = self.header("content-type")?;
        Some(ct.split(';').next().unwrap_or("").trim().to_ascii_lowercase())
    }

    /// The path's segments, each percent-decoded; None when one does not decode (400).
    pub fn segments(&self) -> Option<Vec<String>> {
        self.path.split('/').filter(|s| !s.is_empty()).map(percent_decode).collect()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Parse {
    /// more bytes are needed
    Incomplete,
    Complete(Request),
    /// refused: the status and its reason
    Error(u16, &'static str),
}

/// Parses what has arrived so far.
pub fn parse(buffer: &[u8]) -> Parse {
    let Some(header_end) = find(buffer, b"\r\n\r\n") else {
        return if buffer.len() > MAX_HEADER_BYTES { Parse::Error(431, "Request Header Fields Too Large") } else { Parse::Incomplete };
    };
    if header_end > MAX_HEADER_BYTES {
        return Parse::Error(431, "Request Header Fields Too Large");
    }
    let Ok(head) = std::str::from_utf8(&buffer[..header_end]) else {
        return Parse::Error(400, "Invalid header encoding");
    };
    let mut lines = head.split("\r\n");
    let request_line = lines.next().unwrap_or("");
    if request_line.is_empty() {
        return Parse::Error(400, "Empty request line");
    }
    let parts: Vec<&str> = request_line.split(' ').collect();
    if parts.len() != 3 || parts[0].is_empty() || !parts[1].starts_with('/') {
        return Parse::Error(400, "Malformed request line");
    }
    let method = parts[0].to_ascii_uppercase();
    let raw_target = parts[1].to_string();
    let version = parts[2].to_ascii_uppercase();
    if version != "HTTP/1.1" && version != "HTTP/1.0" {
        return Parse::Error(400, "Unsupported HTTP version");
    }

    let mut headers = BTreeMap::new();
    for line in lines {
        let Some(colon) = line.find(':') else { return Parse::Error(400, "Malformed header line") };
        let name = line[..colon].trim_matches([' ', '\t']).to_ascii_lowercase();
        if name.is_empty() || name.contains(' ') {
            return Parse::Error(400, "Malformed header name");
        }
        let value = line[colon + 1..].trim_matches([' ', '\t']).to_string();
        if name == "content-length" && headers.contains_key("content-length") {
            return Parse::Error(400, "Duplicate Content-Length");
        }
        if name == "host" && headers.contains_key("host") {
            return Parse::Error(400, "Duplicate Host");
        }
        headers.insert(name, value);
    }
    if headers.contains_key("transfer-encoding") {
        return Parse::Error(400, "Transfer-Encoding not supported");
    }
    let mut content_length = 0usize;
    if let Some(text) = headers.get("content-length") {
        if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
            return Parse::Error(400, "Invalid Content-Length");
        }
        match text.parse::<usize>() {
            Ok(n) if n > MAX_BODY_BYTES => return Parse::Error(413, "Payload Too Large"),
            Ok(n) => content_length = n,
            // more digits than a usize holds: too large, whatever it says
            Err(_) => return Parse::Error(413, "Payload Too Large"),
        }
    }
    if version == "HTTP/1.1" && headers.get("host").is_none_or(String::is_empty) {
        return Parse::Error(400, "Missing Host");
    }
    let body_start = header_end + 4;
    if buffer.len() - body_start < content_length {
        return Parse::Incomplete;
    }
    let body = buffer[body_start..body_start + content_length].to_vec();

    // a target with a byte a URL may not hold, or a query that does not decode, is refused
    if !raw_target.bytes().all(|b| (0x21..0x7f).contains(&b)) {
        return Parse::Error(400, "Malformed request target");
    }
    let (path, query_text) = match raw_target.split_once('?') {
        Some((p, q)) => (p.to_string(), Some(q)),
        None => (raw_target.clone(), None),
    };
    let query_text = query_text.map(|q| q.split('#').next().unwrap_or(""));
    let path = path.split('#').next().unwrap_or("").to_string();
    let mut query = Vec::new();
    for item in query_text.into_iter().flat_map(|q| q.split('&')).filter(|i| !i.is_empty()) {
        let (k, v) = item.split_once('=').unwrap_or((item, ""));
        match (percent_decode(k), percent_decode(v)) {
            (Some(k), Some(v)) => query.push((k, v)),
            _ => return Parse::Error(400, "Malformed request target"),
        }
    }
    Parse::Complete(Request { method, raw_target, path, query, headers, body })
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

/// `%XX` decoded (a `+` stays a `+`, as `removingPercentEncoding` leaves it); None for a bad escape or bytes
/// that are not UTF-8.
pub fn percent_decode(s: &str) -> Option<String> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = s.get(i + 1..i + 3)?;
            if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                return None;
            }
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// The host of a `Host` header without its port (`[::1]:80` → `::1`).
pub fn host_without_port(value: &str) -> &str {
    let v = value.trim();
    if let Some(rest) = v.strip_prefix('[') {
        return rest.find(']').map_or("", |close| &rest[..close]);
    }
    v.split(':').next().unwrap_or("")
}

/// A byte range of a file of `total` bytes (`parseByteRange`): `bytes=a-b`, `bytes=a-`, `bytes=-n`. One range
/// only; None when it cannot be served (416).
pub fn byte_range(header: &str, total: u64) -> Option<(u64, u64)> {
    if total == 0 {
        return None;
    }
    let h = header.trim();
    if h.len() < 6 || !h[..6].eq_ignore_ascii_case("bytes=") {
        return None;
    }
    let spec = &h[6..];
    if spec.contains(',') {
        return None;
    }
    let (lo, hi) = spec.split_once('-')?;
    let (lo, hi) = (lo.trim(), hi.trim());
    let number = |s: &str| (!s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse::<u64>().ok()).flatten();
    if lo.is_empty() {
        let suffix = number(hi).filter(|n| *n > 0)?;
        return Some((total.saturating_sub(suffix), total - 1));
    }
    let start = number(lo).filter(|s| *s < total)?;
    if hi.is_empty() {
        return Some((start, total - 1));
    }
    let end = number(hi).filter(|e| *e >= start)?;
    Some((start, end.min(total - 1)))
}

/// Whether an `If-None-Match` list names this ETag (or is `*`); a weak `W/` tag compares as its value.
pub fn etag_matches(header: &str, etag: &str) -> bool {
    let h = header.trim();
    h == "*" || h.split(',').map(str::trim).any(|t| t.strip_prefix("W/").unwrap_or(t) == etag)
}

pub fn mime_type(path: &std::path::Path) -> &'static str {
    match path.extension().and_then(|e| e.to_str()).map(str::to_ascii_lowercase).as_deref() {
        Some("wav") => "audio/wav",
        Some("m4a") => "audio/mp4",
        Some("mp3") => "audio/mpeg",
        Some("flac") => "audio/flac",
        Some("aac") => "audio/aac",
        Some("aiff") | Some("aif") => "audio/aiff",
        _ => "application/octet-stream",
    }
}

pub fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        206 => "Partial Content",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        408 => "Request Timeout",
        413 => "Payload Too Large",
        415 => "Unsupported Media Type",
        416 => "Range Not Satisfiable",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        503 => "Service Unavailable",
        _ => "Internal Server Error",
    }
}

/// The status line and headers, then the blank line.
pub fn head(status: u16, headers: &[(&str, String)]) -> Vec<u8> {
    let mut s = format!("HTTP/1.1 {status} {}\r\n", reason(status));
    for (k, v) in headers {
        s.push_str(k);
        s.push_str(": ");
        s.push_str(v);
        s.push_str("\r\n");
    }
    s.push_str("\r\n");
    s.into_bytes()
}

/// A whole response with its body; the connection closes after it.
pub fn write_response(out: &mut impl Write, status: u16, mut headers: Vec<(&str, String)>, body: &[u8]) -> io::Result<()> {
    headers.push(("Content-Length", body.len().to_string()));
    headers.push(("Connection", "close".to_string()));
    let mut packet = head(status, &headers);
    packet.extend_from_slice(body);
    out.write_all(&packet)?;
    out.flush()
}

/// JSON, as the Mac app sends it (`application/json; charset=utf-8`).
pub fn write_json(out: &mut impl Write, status: u16, value: &impl serde::Serialize) -> io::Result<()> {
    match serde_json::to_vec(value) {
        Ok(body) => write_response(out, status, vec![("Content-Type", "application/json; charset=utf-8".into())], &body),
        Err(_) => write_error(out, 500, "Encoding error", &[]),
    }
}

/// `{"error": "<text>"}` with the status; `extra` headers added (`WWW-Authenticate`, `Retry-After`).
pub fn write_error(out: &mut impl Write, status: u16, text: &str, extra: &[(&str, &str)]) -> io::Result<()> {
    let body = serde_json::json!({ "error": text }).to_string();
    let mut headers = vec![("Content-Type", "application/json; charset=utf-8".to_string())];
    headers.extend(extra.iter().map(|(k, v)| (*k, v.to_string())));
    write_response(out, status, headers, body.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn complete(text: &str) -> Request {
        match parse(text.as_bytes()) {
            Parse::Complete(r) => r,
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn a_request_is_read_as_the_mac_reads_it() {
        let r = complete("get /api/v1/projects/%EA%B0%80%20%EB%82%98/assets/cand%3Ac1?format=alac&x=%2B HTTP/1.1\r\nHost: 100.64.0.1:48120\r\nAuthorization: bearer abc\r\nX-Twice: 1\r\nx-twice: 2\r\n\r\n");
        assert_eq!(r.method, "GET");
        assert_eq!(r.path, "/api/v1/projects/%EA%B0%80%20%EB%82%98/assets/cand%3Ac1");
        assert_eq!(r.segments().unwrap(), ["api", "v1", "projects", "가 나", "assets", "cand:c1"]);
        assert_eq!(r.query("format"), Some("alac"));
        assert_eq!(r.query("x"), Some("+"));
        assert_eq!(r.bearer_token(), Some("abc"));
        assert_eq!(r.header("x-twice"), Some("2"));
        assert_eq!(host_without_port(r.header("host").unwrap()), "100.64.0.1");
        assert_eq!(host_without_port("[fd7a:115c:a1e0::1]:48120"), "fd7a:115c:a1e0::1");
        assert_eq!(host_without_port("localhost"), "localhost");

        let post = "POST /api/v1/pair HTTP/1.1\r\nHost: localhost\r\nContent-Type: Application/JSON; charset=utf-8\r\nContent-Length: 4\r\n\r\n{}";
        assert_eq!(parse(post.as_bytes()), Parse::Incomplete);                     // two of four body bytes
        let r = complete(&format!("{post}  "));
        assert_eq!((r.body.as_slice(), r.content_type().as_deref()), (&b"{}  "[..], Some("application/json")));
        assert_eq!(parse(b"GET / HTTP/1.1\r\nHost: x"), Parse::Incomplete);
    }

    #[test]
    fn what_the_mac_refuses_is_refused() {
        let bad = |text: &str| match parse(text.as_bytes()) {
            Parse::Error(status, _) => status,
            other => panic!("{text:?}: {other:?}"),
        };
        assert_eq!(bad("\r\n\r\n"), 400);
        assert_eq!(bad("GET /x\r\n\r\n"), 400);
        assert_eq!(bad("GET  /x HTTP/1.1\r\n\r\n"), 400);
        assert_eq!(bad("GET x HTTP/1.1\r\n\r\n"), 400);
        assert_eq!(bad("GET /x HTTP/2\r\n\r\n"), 400);
        assert_eq!(bad("GET /x HTTP/1.1\r\nno colon\r\n\r\n"), 400);
        assert_eq!(bad("GET /x HTTP/1.1\r\nBad Name: 1\r\n\r\n"), 400);
        assert_eq!(bad("POST /x HTTP/1.1\r\nContent-Length: 1\r\ncontent-length: 1\r\n\r\nab"), 400);
        assert_eq!(bad("POST /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"), 400);
        assert_eq!(bad("POST /x HTTP/1.1\r\nContent-Length: -1\r\n\r\n"), 400);
        assert_eq!(bad("POST /x HTTP/1.1\r\nContent-Length: 1e3\r\n\r\n"), 400);
        assert_eq!(bad(&format!("POST /x HTTP/1.1\r\nContent-Length: {}\r\n\r\n", MAX_BODY_BYTES + 1)), 413);
        assert_eq!(bad("POST /x HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n"), 413);
        assert_eq!(bad("GET /x?a=%zz HTTP/1.1\r\n\r\n"), 400);
        assert_eq!(bad("GET /\u{ac00} HTTP/1.1\r\n\r\n"), 400);
        let mut huge = b"GET /x HTTP/1.1\r\nX: ".to_vec();
        huge.extend(std::iter::repeat_n(b'a', MAX_HEADER_BYTES + 1));
        assert_eq!(parse(&huge), Parse::Error(431, "Request Header Fields Too Large"));
        let mut bad_utf8 = b"GET /x HTTP/1.1\r\nX: ".to_vec();
        bad_utf8.extend([0xff, b'\r', b'\n', b'\r', b'\n']);
        assert_eq!(parse(&bad_utf8), Parse::Error(400, "Invalid header encoding"));
        // a segment that does not decode
        assert_eq!(complete("GET /a/%E0%A4 HTTP/1.1\r\nHost: localhost\r\n\r\n").segments(), None);
        assert_eq!(complete("GET /x HTTP/1.0\r\nAuthorization: Basic abc\r\n\r\n").bearer_token(), None);
    }

    #[test]
    fn ranges_and_etags_are_read_as_on_the_mac() {
        assert_eq!(byte_range("bytes=0-1023", 4096), Some((0, 1023)));
        assert_eq!(byte_range("Bytes=100-", 4096), Some((100, 4095)));
        assert_eq!(byte_range("bytes=-100", 4096), Some((3996, 4095)));
        assert_eq!(byte_range("bytes=-9999", 4096), Some((0, 4095)));
        assert_eq!(byte_range("bytes=4000-9999", 4096), Some((4000, 4095)));
        for bad in ["bytes=4096-", "bytes=5-4", "bytes=-0", "bytes=0-1,4-5", "items=0-1", "bytes=a-b", "bytes=", "bytes=1"] {
            assert_eq!(byte_range(bad, 4096), None, "{bad}");
        }
        assert_eq!(byte_range("bytes=0-0", 0), None);
        assert!(etag_matches("\"1-2\"", "\"1-2\""));
        assert!(etag_matches("W/\"1-2\", \"x\"", "\"1-2\""));
        assert!(etag_matches(" * ", "\"1-2\""));
        assert!(!etag_matches("\"1-3\"", "\"1-2\""));
        let mut out = Vec::new();
        write_error(&mut out, 401, "Unauthorized", &[("WWW-Authenticate", "Bearer realm=\"AfterTakeLink\"")]).unwrap();
        let text = String::from_utf8(out).unwrap();
        assert!(text.starts_with("HTTP/1.1 401 Unauthorized\r\n"));
        assert!(text.contains("WWW-Authenticate: Bearer realm=\"AfterTakeLink\"\r\n") && text.contains("Connection: close\r\n"));
        assert!(text.ends_with("\r\n\r\n{\"error\":\"Unauthorized\"}"));
        assert_eq!(mime_type(std::path::Path::new("a/b.M4A")), "audio/mp4");
    }
}
