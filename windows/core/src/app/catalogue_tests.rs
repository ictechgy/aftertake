//! Every text the song screen hands the shell is a key of the Mac app's catalogue (`app/Localizable.xcstrings`),
//! which `scripts/export-winui-strings.py` turns into the WinUI `.resw` files: a key missing there would show
//! the Korean to everyone.
//!
//! Two looks, so neither a key built at run time nor one in a branch no test reaches is missed: every Korean
//! string literal in the module's own code (its tests and helpers left out), and every key of the texts the
//! module gives for a song with something in every state. The one Windows-only text
//! ([`WINDOWS_AAC_NOTE`]) must be in `windows/i18n/extra.py` and not in the catalogue.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use serde_json::{json, Value};

use super::checklist::{CheckState, WINDOWS_AAC_NOTE};
use super::easy::{easy_short, easy_text, note_keys, EasySound};
use super::test_support::*;
use crate::model::text::Text;
use crate::model::{CardKind, Finding};

/// Korean literals in the code that are not texts shown: they match what the engine wrote.
const NOT_SHOWN: [&str; 1] = [
    "모두 꺼서", // render's output when every card was off
];

fn catalogue() -> serde_json::Map<String, Value> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../app/Localizable.xcstrings");
    let v: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    v["strings"].as_object().unwrap().clone()
}

fn assert_in_catalogue(strings: &serde_json::Map<String, Value>, key: &str, from: &str) {
    if key == WINDOWS_AAC_NOTE {
        return;
    }
    let entry = strings.get(key).unwrap_or_else(|| panic!("not in Localizable.xcstrings ({from}): {key:?}"));
    assert_ne!(entry["extractionState"], json!("stale"), "{key}");
}

fn is_korean(s: &str) -> bool {
    s.chars().any(|c| ('\u{AC00}'..='\u{D7A3}').contains(&c) || ('\u{3131}'..='\u{318E}').contains(&c))
}

/// The string literals of a Rust file, unescaped, comments skipped.
fn literals(src: &str) -> Vec<String> {
    let c: Vec<char> = src.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < c.len() {
        match c[i] {
            '/' if c.get(i + 1) == Some(&'/') => {
                while i < c.len() && c[i] != '\n' {
                    i += 1;
                }
            }
            '/' if c.get(i + 1) == Some(&'*') => {
                i += 2;
                while i + 1 < c.len() && !(c[i] == '*' && c[i + 1] == '/') {
                    i += 1;
                }
                i += 2;
            }
            'r' if c.get(i + 1) == Some(&'#') || (c.get(i + 1) == Some(&'"') && (i == 0 || !c[i - 1].is_alphanumeric())) => {
                // a raw string: r"…" or r#"…"#
                let mut j = i + 1;
                let mut hashes = 0;
                while c.get(j) == Some(&'#') {
                    hashes += 1;
                    j += 1;
                }
                if c.get(j) != Some(&'"') {
                    i += 1;
                    continue;
                }
                j += 1;
                let start = j;
                loop {
                    if j >= c.len() {
                        break;
                    }
                    if c[j] == '"' && (0..hashes).all(|h| c.get(j + 1 + h) == Some(&'#')) {
                        break;
                    }
                    j += 1;
                }
                out.push(c[start..j.min(c.len())].iter().collect());
                i = j + 1 + hashes;
            }
            '"' => {
                let mut s = String::new();
                i += 1;
                while i < c.len() && c[i] != '"' {
                    if c[i] == '\\' {
                        i += 1;
                        match c.get(i) {
                            Some('n') => s.push('\n'),
                            Some('t') => s.push('\t'),
                            Some('\n') => {
                                // a line continuation: the next line's leading spaces go too
                                while c.get(i + 1).is_some_and(|x| x.is_whitespace()) {
                                    i += 1;
                                }
                            }
                            Some(x) => s.push(*x),
                            None => {}
                        }
                    } else {
                        s.push(c[i]);
                    }
                    i += 1;
                }
                out.push(s);
                i += 1;
            }
            '\'' => {
                // a char literal ('x', '\n') or a lifetime ('static)
                if c.get(i + 1) == Some(&'\\') {
                    i += 1;
                    while i < c.len() && c[i] != '\'' {
                        i += 1;
                    }
                    i += 1;
                } else if c.get(i + 2) == Some(&'\'') {
                    i += 3;
                } else {
                    i += 1;
                }
            }
            _ => i += 1,
        }
    }
    out
}

fn app_sources() -> Vec<PathBuf> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/app");
    let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|e| e == "rs"))
        .filter(|p| {
            let name = p.file_name().unwrap().to_string_lossy();
            !name.ends_with("_tests.rs") && name != "test_support.rs"
        })
        .collect();
    files.sort();
    files
}

#[test]
fn every_korean_literal_of_the_song_screen_is_a_catalogue_key() {
    let strings = catalogue();
    let mut seen = BTreeSet::new();
    let mut missing = Vec::new();
    for file in app_sources() {
        let name = file.file_name().unwrap().to_string_lossy().into_owned();
        for lit in literals(&std::fs::read_to_string(&file).unwrap()) {
            if is_korean(&lit) && !NOT_SHOWN.contains(&lit.as_str()) {
                if lit != WINDOWS_AAC_NOTE && strings.get(&lit).is_none_or(|e| e["extractionState"] == json!("stale")) {
                    missing.push(format!("{name}: {lit:?}"));
                }
                seen.insert(lit);
            }
        }
    }
    assert!(missing.is_empty(), "not in Localizable.xcstrings:\n{}", missing.join("\n"));
    // the scan found them: the files it reads are the module's (a moved folder would pass with none)
    assert!(seen.len() > 150, "{}", seen.len());
    for key in ["마커 삭제", "%lld번 수정본을 읽는 중이에요", "AfterTake 「%@」의 %lld번 마커를 수정해 줘.\n", "\"스\", \"시\" 같은 발음이 귀를 찌르는 편이에요."] {
        assert!(seen.contains(key), "{key:?} was not read: the literal scan misses a form");
    }
}

#[test]
fn every_text_the_song_screen_gives_is_in_the_catalogue() {
    let strings = catalogue();
    let mut texts: Vec<Text> = Vec::new();
    for s in EasySound::ALL {
        texts.push(s.label());
        texts.extend(s.short());
    }
    for k in CardKind::ALL {
        texts.push(EasySound::made(k));
    }
    for st in [CheckState::Checked, CheckState::Review, CheckState::Pending] {
        texts.push(st.label());
    }
    for check in ["sibilance", "resonance", "clipping", "level", "stereo", "top", "ending", "pitch"] {
        for scope in ["song", "place"] {
            let f: Finding = serde_json::from_value(json!({"id": check, "check": check, "scope": scope, "start": 0.1, "end": 0.2, "kind": "other", "title": "t", "detail": "d"})).unwrap();
            if let Some((t, d)) = easy_text(&f) {
                texts.push(t);
                texts.push(d);
            }
            texts.extend(easy_short(&f));
        }
    }
    // a song with a marker in every state, a found place, fixes and a 완성본 with its previews
    let d = make_project("catalogue");
    d.write(
        "lyrics.json",
        r#"{"lines":[{"text":"a b","start":0.0,"end":0.9,"section":"1절","words":[{"w":"a","s":0.2,"e":0.4,"est":false},{"w":"b","s":0.5,"e":0.7,"est":false}]}]}"#,
    );
    write_marks(
        &d,
        &[
            mark_row("m1", 0.1, 0.1),
            mark_row_with("m2", 0.2, 0.3, r#","fmin":2000,"fmax":6000,"requested":"2026-11-22T10:00:00.000+09:00","harmonics":"partials""#),
            mark_row_with("m3", 0.3, 0.3, r#","status":"resolved","chosen_candidate_id":"original""#),
            mark_row_with("m4", 0.4, 0.5, r#","status":"resolved","chosen_candidate_id":"gone""#),
            mark_row_with("m5", 0.5, 0.6, r#","status":"resolved","chosen_candidate_id":"c5""#),
            mark_row("m6", 0.6, 0.7),
        ],
    );
    write_fixes(&d, &[("c5", Some(1), Some("m5")), ("c6", Some(1), Some("m6")), ("c7", Some(2), Some("m6"))]);
    d.write(
        "checkup.json",
        r#"{"schema_version":1,"checks":[],"findings":[{"id":"s1","check":"sibilance","scope":"place","start":0.8,"end":0.9,"kind":"noise","title":"t","detail":"d"}]}"#,
    );
    d.write(
        "suggestions.json",
        r#"{"schema_version":1,"searches":[{"mark_id":"m6","suggestions":[{"id":"m6@850","start":0.85,"end":0.9,"score":0.9}]}]}"#,
    );
    d.write(
        "donors.json",
        r#"{"schema_version":1,"searches":[{"mark_id":"m6","mark":[0.6,0.7],"lyrics_offset":0,"donors":[{"id":"m6@L1","line":1,"start":0.1,"end":0.2,"offset":-0.5},{"id":"m6@L2","line":1,"section":"후렴","start":0.3,"end":0.4,"offset":-0.3}]}]}"#,
    );
    let mut model = Model::new();
    model.open(&d);
    let app = &mut model.app;
    for (_, s) in app.all_suggestions() {
        texts.push(app.describe_range(s.start, s.end));
    }
    for ds in app.donor_searches() {
        for donor in &ds.donors {
            texts.push(app.donor_label(donor));
        }
    }
    for m in app.marks().to_vec() {
        texts.push(app.mark_name(&m));
        texts.push(app.describe(&m));
        texts.push(app.easy_state(&m).text);
        texts.extend(app.request_text(&m.id));
    }
    for p in app.easy_places() {
        texts.push(p.label);
        texts.push(p.title);
    }
    for c in app.candidates().to_vec() {
        texts.push(app.title_of(&c));
    }
    for r in app.release_checklist_rows(Some(1)) {
        texts.push(r.title);
        texts.push(r.state.label());
        texts.push(r.detail);
        texts.extend(r.caution);
    }
    model.select(Some("m6"));
    texts.push(model.app.takes_group_title());
    texts.extend(model.app.take_labels().into_iter().flat_map(|l| [Some(l.name), l.sub]).flatten());
    texts.push(model.app.fixed_label());
    texts.push(model.app.active_label());
    texts.extend(model.app.status().cloned());
    let mut keys: BTreeSet<&str> = texts.iter().flat_map(Text::keys).collect();
    for k in note_keys() {
        keys.insert(k);
    }
    assert!(keys.len() > 60, "{}", keys.len());
    for key in keys {
        assert_in_catalogue(&strings, key, "a text given");
    }
}

#[test]
fn the_windows_only_text_is_in_extra_py_and_not_in_the_catalogue() {
    assert!(!catalogue().contains_key(WINDOWS_AAC_NOTE));
    let extra = std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("../i18n/extra.py")).unwrap();
    assert!(extra.contains(&format!("\"{WINDOWS_AAC_NOTE}\"")));
}
