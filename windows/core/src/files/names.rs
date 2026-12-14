//! Names both systems accept, compared composed.
//!
//! A Mac hands out file names decomposed (NFD: 한 as ㅎㅏㄴ) and finds either form; Windows keeps the two
//! apart. So a name is stored and compared composed (NFC), as the engine does (`_os.nfc`).

use unicode_normalization::UnicodeNormalization;

/// Composed Unicode.
pub fn nfc(s: &str) -> String {
    s.nfc().collect()
}

/// The same name, however it was composed.
pub fn same_name(a: &str, b: &str) -> bool {
    a.nfc().eq(b.nfc())
}

const RESERVED: [&str; 6] = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"];
const FORBIDDEN: &str = "<>:\"/\\|?*";

/// A Windows device name (CON, NUL, COM1…), with or without an extension: `nul.wav` opens the device.
pub fn reserved_name(name: &str) -> bool {
    let stem = name.split('.').next().unwrap_or("").trim_end_matches(' ').to_uppercase();
    if RESERVED.contains(&stem.as_str()) {
        return true;
    }
    ["COM", "LPT"].iter().any(|dev| {
        stem.strip_prefix(dev).is_some_and(|n| n.len() == 1 && matches!(n.as_bytes()[0], b'1'..=b'9'))
    })
}

/// Whether one path component names the same file on macOS and Windows: no character Windows forbids, no
/// control character, no trailing dot or space (Windows drops them), not a device name.
pub fn portable_name(name: &str) -> bool {
    if name.is_empty() || name.ends_with(['.', ' ']) || name.chars().any(|c| FORBIDDEN.contains(c) || (c as u32) < 32) {
        return false;
    }
    !reserved_name(name)
}

/// Why a name relative to a project folder cannot be written, or None when it can: every component must be
/// portable, and none may climb out of the folder.
pub fn refuse_relative(name: &str) -> Option<&'static str> {
    if name.is_empty() {
        return Some("empty");
    }
    if name.starts_with(['/', '\\']) || name.chars().nth(1) == Some(':') {
        return Some("not relative to the project folder");
    }
    for part in name.split('/') {
        if part == ".." || part == "." {
            return Some("climbs out of the project folder");
        }
        if !portable_name(part) {
            return Some("a name Windows cannot hold");
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_are_compared_composed() {
        let nfd = "\u{1112}\u{1161}\u{11ab}.wav"; // 한 as ㅎ ㅏ ㄴ
        assert_ne!(nfd, "한.wav");
        assert_eq!(nfc(nfd), "한.wav");
        assert!(same_name(nfd, "한.wav"));
        assert!(!same_name("한.wav", "힌.wav"));
        assert_eq!(nfc("cafe\u{301}"), "café");
    }

    #[test]
    fn windows_device_names_are_refused_with_any_extension() {
        for bad in ["CON", "nul", "nul.wav", "Aux.tar.gz", "COM1", "lpt9.txt", "con ", "CONIN$", "prn.json"] {
            assert!(reserved_name(bad), "{bad}");
        }
        for ok in ["console", "COM0", "COM10", "nulls.wav", "a.nul", "LPT", "한"] {
            assert!(!reserved_name(ok), "{ok}");
        }
    }

    #[test]
    fn a_portable_name_is_one_windows_keeps_as_written() {
        for ok in ["marks.json", "가상의-노래", "a b", ".cache", "c2a7f31-soft.wav", "곡 (2)"] {
            assert!(portable_name(ok), "{ok}");
        }
        for bad in ["", "a.", "a ", "a:b", "a/b", "a\\b", "a?b", "a*b", "a<b", "a>b", "a|b", "a\"b", "a\tb", "a\u{0}b", "nul.wav"] {
            assert!(!portable_name(bad), "{bad:?}");
        }
    }

    #[test]
    fn a_project_file_name_stays_inside_the_folder() {
        for ok in ["marks.json", "candidates/c1.wav", ".cache/stems/v.f32", "work/a/b.npz"] {
            assert_eq!(refuse_relative(ok), None, "{ok}");
        }
        for bad in ["", "../marks.json", "a/../b", "/etc/passwd", "C:/x", "\\\\server\\x", "a//b", "a/nul.wav", "a/b.", "./a"] {
            assert!(refuse_relative(bad).is_some(), "{bad}");
        }
    }
}
