# SongStudio

A macOS app for refining songs made with Suno. Point at the exact spot to fix on a timeline that shows the waveform, the spectrogram and the sung words. Then compare the original with Claude's processed candidates instantly, using the number keys. Claude Code reads what you marked over MCP and adds candidates.

It handles the "refine" step of songpipe (plan → Suno → lyric video → upload). It works only on copies of song folders and never changes the original folder. The design is in [DESIGN.md](DESIGN.md).

```
songstudio/
  app/       SwiftUI + AppKit app (playback, timeline, marks)
  engine/    Python engine: song import, candidate registration, MCP server (uses songpipe code)
  projects/  per-song working copies (not in git)
  scripts/   build-app.sh
```

## Install

```bash
cd ~/aftertake
(cd engine && uv sync)            # engine (installs songpipe read-only as a path dependency)
scripts/build-app.sh --open       # build/SongStudio.app
```

- The first launch asks for "Desktop folder" access. Allow it once. The build is signed with a development certificate, so rebuilding won't ask again.
- Needs macOS 15 or later and Xcode (Swift 6).

## Bring in a song

From the app's **File → songpipe 곡 가져오기… (⌘I)**, pick a songpipe song folder. Or use the terminal:

```bash
uv run --project engine songstudio-engine import ../songpipe/songs/<song-folder> [--suno-words alignment.json]
```

- The audio is copied as-is into `projects/<slug>/audio.wav`. The app's time axis follows this file. The Suno Studio clock was off by about 2.3 seconds, but here the file and the screen use the same clock.
- Word timings come from Suno's lyric alignment if you have it (`--suno-words`, from the `audio-lyrics-alignment` result). Otherwise they come from songpipe's Whisper words and `lyrics.lrc`. Estimated words are shown dimmed.

## Using the app

| Action | How |
|---|---|
| Play/pause | `Space` |
| Move | Click. Click a word to jump to it; double-click a word to select and loop that word |
| Select a range | Drag |
| Mark | `M`. With a selection it marks a range; without one, a point at the cursor. Set kind, strength, what to keep and a note in the right panel |
| Move a mark | Select it, then `←`/`→` moves 10 ms (`Shift` for 1 ms). You can also drag it or its edges |
| Loop | `L`. Loops the selection, or the selected mark (a point mark loops 0.2 s on each side) |
| Switch sound | `0` original, `1`–`9` candidates, `` ` `` back and forth between the original and the last candidate. Switching uses a 5 ms crossfade at the same position |
| Loudness match | "음량 맞춤" button. Matches each candidate's loudness to the original over the loop range, so a quieter version doesn't lose the comparison just for being quieter |
| Zoom | Pinch, `⌘`+scroll, `=`/`-`. `F` fits the whole song |
| Lyric timing | **가사** menu: `⌘[` / `⌘]` move by 0.01 s (`⇧` for 0.1 s) |
| Choose | "이걸로" next to a candidate. The mark records the chosen candidate and is marked resolved |

## Connect Claude Code (MCP)

```bash
claude mcp add -s user songstudio -- uv run --project ~/aftertake/engine songstudio-engine mcp
```

If you run Claude from another settings folder (for example the Orca app), register it there too.

What Claude Code can do:
- `get_marks` / `get_project`: read the marks, with the words inside and around each one
- `get_selection`: what you are listening to in the app now. When the app is closed, this reports `app_running: false`
- `extract_region`: cut a mark's range to a WAV for processing
- `add_candidate`: register a processed file as a candidate. Delays such as afftdn's 1200 samples are found and corrected automatically. A region file is laid into the original with crossfades. To stack fixes, pass `base_candidate_id`
- `remove_candidate`, `import_song`, `get_lyrics`, `list_projects`

Example flow: mark spots in the app, then tell Claude "고쳐 줘" (fix them). Claude reads the marks and adds three candidates in different strengths. You compare them with `1`/`2`/`3` and press "이걸로" on the one you like.

## Tests

```bash
(cd engine && uv run pytest -q)
(cd app && swift test)
```

The app tests check playback offline: switching between sources has no step larger than the crossfade allows, the loop seam doesn't click, and a source shorter than the others is silent past its end.

## Debugging

Pass environment variables at launch and the app saves its own window as an image (this needs no screen-recording permission).

```bash
open --env SONGSTUDIO_SNAPSHOT=/tmp/shot.png --env SONGSTUDIO_VIEW=29.2,31.2 --env SONGSTUDIO_ACTIVE=1 build/SongStudio.app
```

You can also use `SONGSTUDIO_CURSOR=<seconds>`, `SONGSTUDIO_SELECT=a,b`, `SONGSTUDIO_MARK=1` (creates a mark) and `SONGSTUDIO_SNAPSHOT_DELAY=<seconds>`.

## Rules

- Never automate the suno.com website. Use only the official MCP/API.
- Suno calls that spend credits (generation, stem separation, downloads) are confirmed with the user every time.
- songpipe song folders are only read. All work happens on the copy in `projects/`.
