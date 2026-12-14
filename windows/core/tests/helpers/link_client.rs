//! A small HTTP/1.1 client over a plain socket, for the Link tests (`link_sync.rs`, `link_server.rs`): what
//! the iPhone app sends, byte for byte, and the whole answer back (the server closes every connection).

#![allow(dead_code)]

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::{Duration, Instant};

use aftertake_core::model::link::SseFrameParser;
use serde_json::Value;

#[derive(Debug)]
pub struct Response {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Response {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }

    pub fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap_or_else(|e| panic!("not JSON ({e}): {}", String::from_utf8_lossy(&self.body)))
    }
}

type Headers = Vec<(String, String)>;

/// The status, the headers, and where the body starts.
fn split_head(raw: &[u8]) -> Option<(u16, Headers, usize)> {
    let end = raw.windows(4).position(|w| w == b"\r\n\r\n")?;
    let head = std::str::from_utf8(&raw[..end]).ok()?;
    let mut lines = head.split("\r\n");
    let status = lines.next()?.split(' ').nth(1)?.parse().ok()?;
    let headers = lines.filter_map(|l| l.split_once(':')).map(|(k, v)| (k.trim().to_string(), v.trim().to_string())).collect();
    Some((status, headers, end + 4))
}

/// Sends what is given as it is (no header added but `Host` when `host` is given) and reads to the end.
pub fn raw(addr: SocketAddr, bytes: &[u8]) -> Option<Response> {
    let mut s = TcpStream::connect_timeout(&addr, Duration::from_secs(5)).ok()?;
    s.set_read_timeout(Some(Duration::from_secs(180))).ok()?;
    s.write_all(bytes).ok()?;
    let mut out = Vec::new();
    let mut chunk = [0u8; 64 * 1024];
    loop {
        match s.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => out.extend_from_slice(&chunk[..n]),
            Err(_) => break, // a reset after the answer: the answer is what came
        }
    }
    let (status, headers, at) = split_head(&out)?;
    Some(Response { status, headers, body: out[at..].to_vec() })
}

pub fn request(addr: SocketAddr, method: &str, path: &str, headers: &[(&str, &str)], body: Option<&[u8]>) -> Response {
    let mut text = format!("{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\n", addr.port());
    for (k, v) in headers {
        text.push_str(&format!("{k}: {v}\r\n"));
    }
    if let Some(b) = body {
        text.push_str(&format!("Content-Length: {}\r\n", b.len()));
    }
    text.push_str("\r\n");
    let mut bytes = text.into_bytes();
    if let Some(b) = body {
        bytes.extend_from_slice(b);
    }
    raw(addr, &bytes).unwrap_or_else(|| panic!("no answer to {method} {path}"))
}

fn auth(token: Option<&str>) -> Option<String> {
    token.map(|t| format!("Bearer {t}"))
}

pub fn get(addr: SocketAddr, path: &str, token: Option<&str>, extra: &[(&str, &str)]) -> Response {
    let bearer = auth(token);
    let mut headers: Vec<(&str, &str)> = extra.to_vec();
    if let Some(b) = &bearer {
        headers.push(("Authorization", b));
    }
    request(addr, "GET", path, &headers, None)
}

pub fn post_json(addr: SocketAddr, path: &str, token: Option<&str>, value: &Value) -> Response {
    let bearer = auth(token);
    let mut headers: Vec<(&str, &str)> = vec![("Content-Type", "application/json")];
    if let Some(b) = &bearer {
        headers.push(("Authorization", b));
    }
    request(addr, "POST", path, &headers, Some(value.to_string().as_bytes()))
}

/// Pairs as the phone does; the token.
pub fn pair(addr: SocketAddr, pin: &str, device_id: &str) -> Response {
    post_json(addr, "/api/v1/pair", None, &serde_json::json!({"pin": pin, "device_name": "가상의 iPhone", "device_id": device_id}))
}

/// An open event stream.
pub struct Events {
    stream: TcpStream,
    parser: SseFrameParser,
    pub status: u16,
    pub headers: Vec<(String, String)>,
    /// every byte of the stream after its head
    pub seen: Vec<u8>,
    ready: Vec<String>,
}

impl Events {
    pub fn open(addr: SocketAddr, token: &str) -> Events {
        let mut s = TcpStream::connect_timeout(&addr, Duration::from_secs(5)).unwrap();
        let req = format!("GET /api/v1/events HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {token}\r\nAccept: text/event-stream\r\n\r\n", addr.port());
        s.write_all(req.as_bytes()).unwrap();
        s.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        let began = Instant::now();
        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        let (status, headers, at) = loop {
            assert!(began.elapsed() < Duration::from_secs(5), "no head: {}", String::from_utf8_lossy(&buf));
            match s.read(&mut chunk) {
                Ok(0) => break split_head(&buf).expect("a head before the end"),
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
                Err(_) => {}
            }
            if let Some(h) = split_head(&buf) {
                break h;
            }
        };
        let mut events = Events { stream: s, parser: SseFrameParser::new(), status, headers, seen: Vec::new(), ready: Vec::new() };
        let rest = buf[at..].to_vec();
        events.take(&rest);
        events
    }

    fn take(&mut self, bytes: &[u8]) {
        self.seen.extend_from_slice(bytes);
        let frames = self.parser.feed(bytes);
        self.ready.extend(frames);
    }

    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }

    /// The next event's data, as JSON; None when none came in time or the stream ended.
    pub fn next(&mut self, within: Duration) -> Option<Value> {
        let began = Instant::now();
        let mut chunk = [0u8; 4096];
        loop {
            if !self.ready.is_empty() {
                let data = self.ready.remove(0);
                return Some(serde_json::from_str(&data).unwrap_or_else(|e| panic!("event data not JSON ({e}): {data}")));
            }
            if began.elapsed() >= within {
                return None;
            }
            match self.stream.read(&mut chunk) {
                Ok(0) => return None,
                Ok(n) => {
                    let bytes = chunk[..n].to_vec();
                    self.take(&bytes);
                }
                Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {}
                Err(_) => return None,
            }
        }
    }

    /// The next event named `name`, the others passed over.
    pub fn next_named(&mut self, name: &str, within: Duration) -> Option<Value> {
        let began = Instant::now();
        while began.elapsed() < within {
            match self.next(within.saturating_sub(began.elapsed())) {
                Some(e) if e["event"] == name => return Some(e),
                Some(_) => {}
                None => return None,
            }
        }
        None
    }

    /// Whether the server closes the stream within the time (what comes meanwhile is kept).
    pub fn closed_within(&mut self, within: Duration) -> bool {
        let began = Instant::now();
        let mut chunk = [0u8; 4096];
        while began.elapsed() < within {
            match self.stream.read(&mut chunk) {
                Ok(0) => return true,
                Ok(n) => {
                    let bytes = chunk[..n].to_vec();
                    self.take(&bytes);
                }
                Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {}
                Err(_) => return true,
            }
        }
        false
    }
}
