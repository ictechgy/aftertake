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
