# AfterTake

macOS app for refining Suno songs (SwiftUI + AppKit in `app/`, Python engine + stdio MCP server in `engine/`). The app and the engine share state only through files in `projects/<slug>/`. The contract is in DESIGN.md; keep DESIGN.md, the Swift `Models.swift` and the engine in step when it changes.

## Build and test
- Engine: `cd engine && uv run pytest -q`
- App: `cd app && swift test`; bundle with `scripts/build-app.sh [--open]`
- To check the UI without screen-recording permission, use the snapshot env vars in README "Debugging".

## Rules
- Song folders are read-only. Use song data only for songs the user names, and work on copies (`import` copies audio into `projects/`).
- Never automate suno.com. Use only the official Suno MCP/API. Ask before every call that spends credits (generate, stems, download). Don't change a Suno song's visibility or likes unless the user asks.
- Never print credentials or secret files. Don't authenticate or upload without the user's consent.
- Single writer per file: the app writes `marks.json`, `app.json`, `session.json`, and in a beat project `beat.json` and `bases/`; the engine writes `project.json` (also a beat's, via `new-beat`), `lyrics.json`, `candidates.json`, `candidates/`, `work/`, `ai_marks.json`. Writes are temp file + rename; WAV before JSON.
- When Swift text changes: `scripts/sync-strings.sh`, add the translations to `app/translations.py`, then `scripts/apply-translations.py`.
