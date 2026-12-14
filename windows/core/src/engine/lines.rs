//! The engine's output as lines.
//!
//! The engine prints what it is doing line by line; a progress bar rewrites its line with `\r`. Both end a
//! line here, as in the Mac app.

/// Cuts a byte stream into lines at `\n` or `\r`, whatever the chunks it arrives in (a chunk may end in the
/// middle of a Korean character: bytes are joined before they are read as text).
#[derive(Debug, Default)]
pub struct LineSplitter {
    pending: Vec<u8>,
}

impl LineSplitter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Feeds bytes; returns the lines they complete, without their line ends (empty lines included).
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<String> {
        let mut out = Vec::new();
        for b in bytes {
            if *b == b'\n' || *b == b'\r' {
                out.push(String::from_utf8_lossy(&std::mem::take(&mut self.pending)).into_owned());
            } else {
                self.pending.push(*b);
            }
        }
        out
    }

    /// What is left when the stream ends without a line end.
    pub fn finish(&mut self) -> Option<String> {
        if self.pending.is_empty() {
            return None;
        }
        Some(String::from_utf8_lossy(&std::mem::take(&mut self.pending)).into_owned())
    }
}

/// Reads one byte stream as UTF-8 text whatever the chunks it arrives in: a character cut by a chunk edge
/// waits here for its other bytes, so the text given back always ends on a whole character.
///
/// This is what lets two streams (stdout and stderr) be joined chunk by chunk in the order they arrived:
/// joined as raw bytes, a chunk of one landing between the bytes of a Korean character of the other turns
/// that character into U+FFFD (3 bytes of "가" become one replacement and the rest goes wrong with it).
/// Joined as text decoded per stream, each stream's characters stay whole. Bytes that are not UTF-8 at all
/// still come out as U+FFFD, as `String::from_utf8_lossy` gives them.
#[derive(Debug, Default)]
pub struct Utf8Stream {
    pending: Vec<u8>,
}

impl Utf8Stream {
    pub fn new() -> Self {
        Self::default()
    }

    /// Feeds bytes; returns the text they complete (possibly empty), up to the last whole character.
    pub fn feed(&mut self, bytes: &[u8]) -> String {
        self.pending.extend_from_slice(bytes);
        let cut = self.pending.len() - incomplete_tail(&self.pending);
        let text = String::from_utf8_lossy(&self.pending[..cut]).into_owned();
        self.pending.drain(..cut);
        text
    }

    /// What is left when the stream ends (a character never finished comes out as U+FFFD).
    pub fn finish(&mut self) -> String {
        String::from_utf8_lossy(&std::mem::take(&mut self.pending)).into_owned()
    }
}

/// How many bytes at the end begin a character whose other bytes have not arrived yet (0 to 3). A complete
/// sequence, ASCII, or bytes that cannot start a character are not held back.
fn incomplete_tail(bytes: &[u8]) -> usize {
    for back in 1..=bytes.len().min(3) {
        let b = bytes[bytes.len() - back];
        if b & 0xC0 == 0x80 {
            continue; // a continuation byte: its lead is further back
        }
        let needs = match b {
            0xC2..=0xDF => 2,
            0xE0..=0xEF => 3,
            0xF0..=0xF4 => 4,
            _ => 1, // ASCII, or a byte no character starts with
        };
        return if needs > back { back } else { 0 };
    }
    0
}

/// What a line shows as progress, or None when it is not for showing: an empty line, and the two lines that
/// only name a path (`프로젝트: …`, `내보냄: …`). A failure's `✗ ` mark is dropped (the UI has its own).
pub fn progress_line(raw: &str) -> Option<String> {
    let line = raw.trim();
    if line.is_empty() || line.starts_with("프로젝트: ") || line.starts_with("내보냄: ") {
        return None;
    }
    Some(line.strip_prefix("✗ ").unwrap_or(line).to_string())
}

/// Whether a command's whole output is its result (JSON, or a preview's report), so none of it is progress.
pub fn output_is_result(args: &[String]) -> bool {
    args.iter().any(|a| a == "--json" || a == "--preview")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_end_at_either_line_end_and_survive_any_chunking() {
        let text = "스템 나누는 중 10%\r스템 나누는 중 55%\r\n끝\n마지막";
        let bytes = text.as_bytes();
        let whole = {
            let mut s = LineSplitter::new();
            let mut lines = s.feed(bytes);
            lines.extend(s.finish());
            lines
        };
        assert_eq!(whole, ["스템 나누는 중 10%", "스템 나누는 중 55%", "", "끝", "마지막"]);
        for size in [1, 2, 3, 5, 7] {
            let mut s = LineSplitter::new();
            let mut lines: Vec<String> = bytes.chunks(size).flat_map(|c| s.feed(c)).collect();
            lines.extend(s.finish());
            assert_eq!(lines, whole, "chunks of {size}");       // a chunk edge inside 스 (3 bytes) changes nothing
        }
        let mut s = LineSplitter::new();
        assert_eq!(s.feed(b"a\n"), ["a"]);
        assert_eq!(s.finish(), None);
        assert_eq!(s.feed(&[0xff, b'\n']), ["\u{fffd}"]);        // bytes that are not UTF-8 are shown, not dropped
    }

    #[test]
    fn a_character_cut_by_a_chunk_edge_waits_for_its_other_bytes() {
        // 1, 2, 3 and 4 bytes a character, and bytes that are not UTF-8
        let text = "a가é🎵日本 끝\n";
        let bytes = text.as_bytes();
        for size in 1..=9 {
            let mut s = Utf8Stream::new();
            let mut out = String::new();
            for chunk in bytes.chunks(size) {
                let piece = s.feed(chunk);
                assert!(!piece.contains('\u{fffd}'), "chunks of {size}: {piece:?}");
                out.push_str(&piece);
            }
            out.push_str(&s.finish());
            assert_eq!(out, text, "chunks of {size}");
        }
        // two streams joined chunk by chunk: each keeps its characters whole, whatever comes between
        let (mut a, mut b, mut joined) = (Utf8Stream::new(), Utf8Stream::new(), String::new());
        for (x, y) in "가나다".as_bytes().chunks(2).zip("라마바".as_bytes().chunks(2)) {
            joined.push_str(&a.feed(x));
            joined.push_str(&b.feed(y));
        }
        joined.push_str(&a.finish());
        joined.push_str(&b.finish());
        assert!(!joined.contains('\u{fffd}'));
        assert_eq!(joined.len(), "가나다라마바".len());
        // what is not UTF-8 is shown, not dropped or held forever
        let mut s = Utf8Stream::new();
        assert_eq!(s.feed(&[0xff, b'a', 0x80]), "\u{fffd}a\u{fffd}");
        assert_eq!(s.feed(&[0xea, 0xb0]), "");                     // the first two bytes of 가
        assert_eq!(s.finish(), "\u{fffd}");                          // never finished
        assert_eq!(s.feed(&[0xea, 0xb0, 0x80]), "가");
        assert_eq!(incomplete_tail(&[0xf0, 0x9f, 0x8e]), 3);
        assert_eq!(incomplete_tail(&[0xf0, 0x9f, 0x8e, 0xb5]), 0);
        assert_eq!(incomplete_tail(b"abc"), 0);
        assert_eq!(incomplete_tail(&[]), 0);
    }

    #[test]
    fn progress_is_what_the_mac_app_shows() {
        assert_eq!(progress_line("  음정 재는 중 3/12  "), Some("음정 재는 중 3/12".into()));
        assert_eq!(progress_line("✗ 곡을 찾지 못했어요"), Some("곡을 찾지 못했어요".into()));
        assert_eq!(progress_line("프로젝트: /p/가상의-노래"), None);
        assert_eq!(progress_line("내보냄: /p/x.wav"), None);
        assert_eq!(progress_line("프로젝트:이름"), Some("프로젝트:이름".into()));
        assert_eq!(progress_line(" \t "), None);
        assert_eq!(progress_line(""), None);
    }

    #[test]
    fn a_json_or_preview_command_has_no_progress() {
        let args = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(output_is_result(&args(&["checkup", "곡", "--json"])));
        assert!(output_is_result(&args(&["master", "--preview", "곡"])));
        assert!(!output_is_result(&args(&["stems", "곡", "--json-out"])));
        assert!(!output_is_result(&[]));
    }
}
