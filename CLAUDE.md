# SongStudio

macOS app for refining Suno songs (SwiftUI + AppKit in `app/`, Python engine + stdio MCP server in `engine/`). The app and the engine share state only through files in `projects/<slug>/`. The contract is in DESIGN.md; keep DESIGN.md, the Swift `Models.swift` and the engine in step when it changes. Talk to the user in Korean.

## Build and test
- Engine: `cd engine && uv run pytest -q`
- App: `cd app && swift test`; bundle with `scripts/build-app.sh [--open]`
- To check the UI without screen-recording permission, use the snapshot env vars in README "디버그".

## Rules
- songpipe (`../songpipe`) is read-only from here. Ask the user before changing songpipe code. Use song data only for songs the user names, and work on copies (`import` copies audio into `projects/`).
- Never automate suno.com. Use only the official Suno MCP/API. Ask before every call that spends credits (generate, stems, download). Don't change a Suno song's visibility or likes unless the user asks.
- Don't print `.secrets` contents. Don't authenticate or upload without the user's consent.
- Subagents must not open `songpipe/songs/`, `<private-secrets-dir>/` or `<local-media-dir>`.
- Single writer per file: the app writes `marks.json`, `app.json`, `session.json`; the engine writes `project.json`, `lyrics.json`, `candidates.json`, `candidates/`, `work/`. Writes are temp file + rename; candidate WAV before JSON.
- For design discussions and reviews, consult the external models (codex/agy/grok via `omc ask`, devin/glm/deepseek/qwen via packet-review) and report where they agree and disagree.
