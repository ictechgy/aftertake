# The file contract, as files

The Mac app (Swift), the engine (Python) and the Windows core (Rust) share state only through the files of a
project folder (DESIGN.md). This folder holds one made-up example of each of those files, and each side has
a test that reads them with its own code:

| side | test | what it checks |
|---|---|---|
| engine | `engine/tests/test_contract_fixtures.py` | every fixture goes through `read_json` / `write_json` unchanged; whole numbers are read however written; **every field the engine writes today is in the fixture** |
| Mac app | `app/Tests/AfterTakeTests/ContractFixtureTests.swift` | each fixture decodes with the app's types; the app's own files (`marks`, `app`, `session`) come back whole; of the engine's files, what the app writes back is a part of the fixture |
| Windows core | `windows/core/tests/contract_fixtures.rs` | each fixture decodes with the core's types and comes back whole, fields it has no name for included |

Run them all:

```sh
cd engine && uv run pytest tests/test_contract_fixtures.py
swift test --package-path app --filter 'ContractFixtureTests|LinkPolicyTests|BeatScheduleContractTests'
cargo test --manifest-path windows/Cargo.toml
```

## What is here

- `fixtures/` — the examples. One per project file (`project-song.json`, `marks.json`, `candidates.json`, …)
  and `link-messages.json`, an object with one example of every AfterTake Link message. `project-beat.json`
  is a beat's `project.json`; `project-song-from-beat.json` a song made from a beat. `beat.json` has every field
  the beat screen writes, the Mac-only ones included (the Windows core keeps what it cannot play);
  `beat_proposals.json` is what an AI proposed for that beat.
- `product/` — what the app does, in JSON that `scripts/harness.py tier0` holds to the source (CI: every push to `main` and
  `agent/**`, and every pull request):
  `features.json` (each feature, on the Mac and on Windows: shipped, beta, or a gap; `harness.py parity-table`
  prints it), `ui-ids.json` (the Windows app's AutomationIds), `invariants.json` (what must stay true, the commit
  that fixed it, and the tests that prove it) and `gates.json` (what is checked when, and every `AFTERTAKE_*` name).
  Two more say when a change is done. `completion-policy.json` puts every file of the repository in a class, and
  says which gates each class asks for (`harness.py plan`, `harness.py verify-done`). A file in no class fails
  tier 0, and a change is held to the policy it started from as well as to its own. `acks.json` holds the owner's
  answers to the soft gates: looked at (`harness.py ack`), or put off until a day (`harness.py waive`). An answer that comes from the owner's Windows PC
  has the hashes of its `qa-result.json` and of the app, the commit and what was counted (`harness.py ack GATE --file`), and
  nothing else of that file: this one is public.
- `cases/paths.json` — where each side puts the user's folders (cache, projects), by platform. The engine and
  the Windows core must agree: the app reads files the engine writes there.
- `golden/analysis.json` — what the Mac app's own waveform and spectrogram code gives for a fixed test
  signal, and its colour ramp. Written by the Swift test (`AFTERTAKE_WRITE_GOLDEN=1`); the Windows core
  computes the same with its own FFT and compares.

## Shared behavior

- `cases/language-resolution.json` is the language both apps show for a system language or a list of preferred
  ones, and what they show when they have none of them. Swift `LanguageTests` and C# `UiLogicTests` run it.
- `cases/link-http.json` covers peer admission, raw HTTP requests, hosts allowed in pairing links and the
  32-stream limit. Swift `LinkPolicyTests` and Rust `link_sync` run the cases against loopback servers.
  Rust checks synthetic peer addresses directly with the server's `peer_allowed` function.
- `golden/beat-schedule.json` records a two-bar pattern and replacement fill after a one-bar intro.
  Pattern and fill steps are local. Expected events use absolute sixteenth-note steps and frames at 48 kHz.
  Section boundaries include the end. Swift `BeatScheduleContractTests`, Rust `beat_schedule` and Python
  `test_contract_fixtures.py` compare timings and canonical row mixes. Python checks the exported MIDI.
- `schemas/core-commands.json` gives one minimal JSON example per tag, grouped by Rust command enum.
  Rust `command_schema` decodes each example and checks coverage of the enums and all WinUI client files.

## Rules

- **Everything here is invented.** No title, lyric, id, path or number comes from a real project. Do not copy
  from `projects/` or `exports/`. The Python test fails on a real home folder name or an e-mail address.
- The fixtures are written as the engine writes JSON (2-space indent, UTF-8, LF, a final newline), except
  where a value is odd on purpose: `candidates.json` has `3.0` and `2e0` where whole numbers belong, because
  all three sides must read those as 3 and 2.
- When a file gains a field: add it to the fixture first. The engine test tells you when the engine writes a
  field the fixture lacks; the Swift and Rust tests then show whether the apps keep it.
- A new fixture file must be added to all three tests (each has a "every fixture is covered" test that fails
  until it is).
