//! Every schema entry is a complete wire example. Decode it without executing the command.
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

use aftertake_core::ffi::core::{BeatCommand, Command};
use aftertake_core::ffi::song::SongCommand;
use serde_json::Value;

fn schema() -> BTreeMap<String, Vec<Value>> {
    serde_json::from_str(include_str!("../../../contract/schemas/core-commands.json")).unwrap()
}

// The three enums currently use their Rust variant names as tags. Check the reverse direction
// too, so adding a Rust command without a wire example fails even before WinUI uses it.
fn variants<'a>(source: &'a str, name: &str) -> BTreeSet<&'a str> {
    let start = format!("pub enum {name} {{");
    let (_, body) = source.split_once(&start).unwrap();
    let (body, _) = body.split_once("\n}").unwrap();
    body.lines()
        .map(str::trim)
        .filter(|line| line.starts_with(|c: char| c.is_ascii_uppercase()))
        .filter(|line| !line.starts_with("Song(SongCommand)")) // untagged forwarding variant
        .map(|line| line.split([' ', '{', ',']).next().unwrap())
        .collect()
}

#[test]
fn schema_matches_the_serde_commands() {
    let groups = schema();
    let sources = [
        ("Command", include_str!("../src/ffi/core/commands/mod.rs")),
        (
            "BeatCommand",
            include_str!("../src/ffi/core/commands/beat.rs"),
        ),
        ("SongCommand", include_str!("../src/ffi/song.rs")),
    ];
    assert_eq!(groups.len(), sources.len());
    let mut all = BTreeSet::new();
    for (name, source) in sources {
        let mut tags = BTreeSet::new();
        for example in &groups[name] {
            let tag = example["type"].as_str().expect("a command tag");
            assert!(all.insert(tag), "duplicate command {tag}");
            tags.insert(tag);
            // Core::command routes these tags to BeatCommand and everything else to Command.
            if tag == "GetBeatState" || tag.starts_with("Beat") {
                assert_eq!(name, "BeatCommand", "{tag}");
                serde_json::from_value::<BeatCommand>(example.clone())
                    .unwrap_or_else(|e| panic!("{tag}: {e}"));
            } else {
                let command = serde_json::from_value::<Command>(example.clone())
                    .unwrap_or_else(|e| panic!("{tag}: {e}"));
                if tag == "SaveStemRunner" {
                    aftertake_core::files::runners::validate_runner_value(&example["runner"], None)
                        .unwrap_or_else(|e| panic!("SaveStemRunner schema example invalid: {e}"));
                }
                if matches!(command, Command::Song(_)) {
                    assert_eq!(name, "SongCommand", "{tag}");
                    serde_json::from_value::<SongCommand>(example.clone())
                        .unwrap_or_else(|e| panic!("{tag}: {e}"));
                } else {
                    assert_eq!(name, "Command", "{tag}");
                }
            }
        }
        assert_eq!(tags, variants(source, name), "{name}");
    }
}

#[test]
fn every_winui_command_is_in_the_schema() {
    let groups = schema();
    let tags: BTreeSet<_> = groups
        .values()
        .flatten()
        .map(|v| v["type"].as_str().unwrap())
        .collect();
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../WinUI/Core");
    let mut total = 0;
    for entry in fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        let name = path.file_name().unwrap().to_str().unwrap();
        if !name.starts_with("AfterTakeCoreClient") || !name.ends_with(".cs") {
            continue;
        }
        // Include multiline anonymous objects and both sync and async calls. Ignore doc examples.
        let source = fs::read_to_string(&path).unwrap();
        let code = source
            .lines()
            .map(|s| s.split("//").next().unwrap())
            .collect::<Vec<_>>()
            .join("\n");
        let mut found = 0;
        for (index, _) in code.match_indices("type") {
            if code[..index].ends_with(|c: char| c.is_alphanumeric() || c == '_') {
                continue;
            }
            let Some(value) = code[index + 4..].trim_start().strip_prefix('=') else {
                continue;
            };
            let (tag, _) = value
                .trim_start()
                .strip_prefix('"')
                .and_then(|s| s.split_once('"'))
                .unwrap_or_else(|| panic!("{name}: expected a literal command type"));
            assert!(
                tags.contains(tag),
                "{name} sends an undeclared command: {tag}"
            );
            found += 1;
        }
        let compact: String = code.split_whitespace().collect();
        let calls =
            compact.matches("Command(new{").count() + compact.matches("CommandAsync(new{").count();
        assert_eq!(found, calls, "{name}: expected one type per command");
        total += found;
    }
    assert!(total > 0, "no WinUI commands found");
}
