# SongStudio

A macOS app for refining songs made with Suno. Point at the exact spot to fix on a timeline that shows the waveform, the spectrogram and the sung words. Then compare the original with an AI's processed candidates instantly, using the number keys. An AI coding tool (Claude Code, Codex, Grok, Antigravity, OpenCode, Devin) reads what you marked over MCP and adds candidates.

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
- The app is in Korean, English, Japanese and Chinese (Simplified) and follows the Mac's language (System Settings › General › Language & Region, or per app). Other languages get English.

### Translations

Korean text in the code is the key. After adding or changing text, run `scripts/sync-strings.sh` (adds new keys to `app/Localizable.xcstrings`), add the English, Japanese and Chinese to `app/translations.py`, then `scripts/apply-translations.py` (writes them in and checks the placeholders). `build-app.sh` runs the sync and warns about anything untranslated.

## Bring in a song

From the app's **File → songpipe 곡 가져오기… (⌘I)**, pick a songpipe song folder. Or use the terminal:

```bash
uv run --project engine songstudio-engine import ../songpipe/songs/<song-folder> [--suno-words alignment.json]
```

- The audio is copied as-is into `projects/<slug>/audio.wav`. The app's time axis follows this file. The Suno Studio clock was off by about 2.3 seconds, but here the file and the screen use the same clock.
- Word timings come from Suno's lyric alignment if you have it (`--suno-words`, from the `audio-lyrics-alignment` result). Otherwise they come from songpipe's Whisper words and `lyrics.lrc`. Estimated words are shown dimmed. Whisper times run early (up to a second), so for a project that already exists, fetch the alignment (free) for the confirmed take and run `songstudio-engine lyrics <project> --suno <file>`, or ask the AI to use `retime_lyrics`. Lines also get their section (1절, 후렴 …) from song.md's tags.

## Using the app

| Action | How |
|---|---|
| Play/pause | `Space` |
| Move | Click (the open mark stays open). Click a word to jump to it; double-click a word to select and loop that word |
| Select a range | Drag |
| Mark | **짚기** button or `M`. With a selection it marks a range; without one, a point at the cursor. The mark opens in the right panel: 문제 (kind), a note, then 고치기 with two ways (AI에게 부탁 with 얼마나, or 카드로 고치기) |
| Move a mark | Select it, then `←`/`→` moves 10 ms (`Shift` for 1 ms). You can also drag it or its edges |
| Loop | `L`. Loops the selection, or the selected mark (a point mark loops 0.2 s on each side) |
| Switch sound | Click a row under 들어 보기, or `0` original, `1`–`9` candidates. The **지금 원본 \| 고친 소리** switch in the top bar (or `` ` ``) flips between the original and the last candidate. Switching uses a 5 ms crossfade at the same position |
| Loudness match | On by default (보기 menu). Matches each candidate's loudness to the original over the loop range, so a quieter version doesn't lose the comparison just for being quieter |
| Zoom | 전체 / − / + in the top bar, pinch, `⌘`+scroll, `=`/`-`. `F` fits the whole song |
| Lyric timing | **가사** menu: `⌘[` / `⌘]` move by 0.01 s (`⇧` for 0.1 s) |
| Ask an AI | **고쳐 달라고 하기** puts the mark on the request list; then tell any connected AI "부탁한 곳 고쳐 줘". Or **보낼 말 복사** and paste the sentence into it |
| Strengths | A fix made at three strengths shows as one row with **약하게 \| 보통 \| 세게**. Click one to switch to it at the same spot |
| What a fix removed | While a fixed version plays, **뺀 소리 듣기** (or `R`) plays only what it took out (original minus the fix). If you hear voice or instruments in it, the fix is too strong. `R` again, or **고친 소리 듣기**, goes back |
| Frequency band | With the frequency view on (`⌘2`), drag a box on it and press `M`: the mark keeps that band too. In the mark's detail, **이 높이만 듣기** (or `B`) plays only that band, original and fixes alike |
| Melody check | A fixed version whose notes changed shows **멜로디가 달라졌을 수 있어요** in red, with the times; while you hear it, a red dotted line sits under those lyrics |
| Instruments | **악기별 소리** splits the song into parts with Suno's stems (vocals + instrumental for 10 credits, or 12 parts for 50). The app never calls Suno: the buttons copy a request for your AI, which asks before spending credits and brings the files in with `songstudio-engine stems`. Each part gets a lane under the waveform; **만 듣기** / **빼기** play Suno's own parts. In a mark's cards, **어느 소리에서** picks one instrument: the 클릭·칙, 치찰음 and 쉬머 cards then change only that instrument in the song (e.g. a harsh ㅅ without the hi-hat). Suno's stems are made anew, not cut from the song, so the engine lines them up piece by piece and refuses a spot where the part does not follow the song |
| Notes | **음표** on a part shows its notes as a piano roll between the waveform and the instrument lanes. Notes come from Suno's MIDI of that stem (free for stems on Premier, chords too), or, without it, the engine measures the vocal and bass pitch itself. The vocal also shows its sung pitch as a thin line. Click a note to select it (M marks it), double-click to mark it right away: the mark remembers the note (`pitch`, `pitch_part`) and, on an instrument that can be fixed, is fixed on that instrument |
| Song checkup | **곡 점검 → 점검하기** at the top of the right panel measures problems common in AI songs over the whole song: harsh ㅅ·ㅈ·ㅊ, a ring that runs through the song, a section louder or quieter than its repeats, lows cancelling between left and right, clipping, a cut-off top end, an abrupt ending, and (once the song has stems and notes) a vocal note held steadily off its pitch. Each result is a suggestion: click it to hear the spot, **짚기** to make it a mark (with the right band and cards, rendered right away) or **아니에요**. Nothing is changed until you choose. An empty result means only that these checks found nothing |
| Fix it yourself | In a mark's detail, **고치기 → 카드로 고치기** has six cards in a fixed order: 클릭·칙, 고정음, 바탕 잡음, 치찰음, 쇳소리, EQ. Switch one on or move its 세기 slider, and when you let go the app makes **카드로 고친 소리** (one per mark, same key each time) and plays it if you were listening to the original there. A fix an AI drafted with cards has **카드로 열기** to take its settings as a starting point |
| Find similar spots | In a mark's detail, open **같은 소리 찾기** and press **곡 전체에서 찾기** looks for the same sound elsewhere (marks up to 1 s). Each place is a suggestion (a grey hollow diamond on the ruler while that mark is open): click it to hear it, then **짚기** to mark it like the original or **아니에요** to drop it. **모두 짚기** can be undone once |
| Choose | **고르기** next to a sound. On 원본 it means "leave it as is". Click **골랐어요** again to undo |

## Connect an AI (MCP)

The engine is a stdio MCP server, so any tool that speaks MCP can use it. Register it once per tool:

```bash
UV=$(command -v uv); E=~/aftertake/engine
claude mcp add -s user songstudio -- $UV run --project $E songstudio-engine mcp       # Claude Code
codex mcp add songstudio -- $UV run --project $E songstudio-engine mcp                # Codex
grok mcp add -s user songstudio -- $UV run --project $E songstudio-engine mcp         # Grok
agy mcp add songstudio $UV run --project $E songstudio-engine mcp                     # Antigravity
opencode mcp add --global songstudio -- $UV run --project $E songstudio-engine mcp    # OpenCode
```

- Use the full path to `uv`: a tool started from the Dock may not have your shell's `PATH`.
- Devin reads Claude Code's `~/.claude.json`, so it needs nothing extra.
- If you run Claude from another settings folder (for example the Orca app), register it there too.
- For Codex, add `tool_timeout_sec = 600` under `[mcp_servers.songstudio]` in `~/.codex/config.toml`. The default 60 seconds can be too short for `import_song`.
- A session that was already open sees the server, or a new tool, only after a restart.

What the AI can do:
- `get_requests`: the marks you asked to have fixed (고쳐 달라고 하기), across all projects
- `get_marks` / `get_project`: read the marks, with the words inside and around each one
- `get_selection`: what you are listening to in the app now. When the app is closed, this reports `app_running: false`
- `extract_region`: cut a mark's range to a WAV for processing
- `add_candidate`: register a processed file as a candidate. Delays such as afftdn's 1200 samples are found and corrected automatically. A region file is laid into the original with crossfades. To stack fixes, pass `base_candidate_id`
  Pass `group` and `strength` (`soft`/`normal`/`hard`) to make one fix at three strengths. Each candidate comes back with `melody`: `kept: false` means the notes changed, at the times in `differs`
- `check_candidates`: run the melody check on candidates made before it existed
- `render_chain`: draft a fix with the app's cards (`declick`, `tonal`, `denoise`, `deess`, `deshimmer`, `eq`, each with an amount 0-1). The user can open the draft as cards and adjust it
- `import_stems`: bring Suno stem files (`vocals-1.wav`, `instrumental-2.wav` ...) into a project, lined up with the original. Make them with the Suno MCP `audio-stems-create` only after the user agrees to the cost
- `import_midi`: bring Suno MIDI transcriptions of the kept stems (`vocals.mid`, `keyboard.mid` ...) in for the piano-roll view. `audio-midi` on a Get Stems stem is free on Premier; without MIDI the engine measures the vocal and bass notes itself
- `checkup`: the whole-song checkup (same as the app's 점검하기). Findings are suggestions for the user
- `find_similar`: search the song for sounds like a mark's. The results show up in the app as suggestions for the user to accept or drop
- Marks with `fmin`/`fmax` (Hz) have a frequency band: `extract_region` also returns `band_path` (that band only); process it and add it with `add_candidate(..., band_only=true)`, and nothing outside the band changes
- `retime_lyrics`: replace word timings with Suno's own alignment (refuses one that matches under 60% of the words)
- `remove_candidate`, `import_song`, `get_lyrics`, `list_projects`

Example flow: mark spots in the app and press 고쳐 달라고 하기 on each, then tell the AI "부탁한 곳 고쳐 줘". It reads the requests and adds one fix at three strengths. You click the row under 들어 보기, switch 약하게 / 보통 / 세게, press `R` to hear what each one removed, and press 고르기 on the one you like.

## Tests

```bash
(cd engine && uv run pytest -q)
(cd app && swift test)
```

`LocalizationTests` fails if any text is missing a language.

The app tests check playback offline: switching between sources has no step larger than the crossfade allows, the loop seam doesn't click, and a source shorter than the others is silent past its end.

## Debugging

Pass environment variables at launch and the app saves its own window as an image (this needs no screen-recording permission).

```bash
open --env SONGSTUDIO_SNAPSHOT=/tmp/shot.png --env SONGSTUDIO_VIEW=29.2,31.2 --env SONGSTUDIO_ACTIVE=1 build/SongStudio.app
```

You can also use `SONGSTUDIO_CURSOR=<seconds>`, `SONGSTUDIO_SELECT=a,b`, `SONGSTUDIO_MARK=1` (creates a mark), `SONGSTUDIO_SELECT_MARK=<id>`, `SONGSTUDIO_REMOVED=1` (hear what the active candidate removed), `SONGSTUDIO_SPECTRUM=1` (frequency view on), `SONGSTUDIO_RENDER=1` (render the selected mark's cards), `SONGSTUDIO_ACCEPT_FINDING=<id>` (accept a 곡 점검 finding from checkup.json), `SONGSTUDIO_SOLO=<part>` / `SONGSTUDIO_MUTE=<part>` (악기별 소리 만 듣기 / 빼기), `SONGSTUDIO_NOTES=<part>` (음표 줄에 그 악기, 빈 값이면 숨김), `SONGSTUDIO_PICK=<seconds>` (음표 줄에서 그 시각의 음을 고름, `SONGSTUDIO_MARK=1`과 함께면 짚음), `SONGSTUDIO_HINTS=1` (show the one-time bubbles in a screenshot run), `SONGSTUDIO_BAND=lo,hi` (Hz, a box with `SONGSTUDIO_SELECT`), `SONGSTUDIO_APPEARANCE=light|dark`, `SONGSTUDIO_OPEN=<project folder>` (opens that folder without remembering it) and `SONGSTUDIO_SNAPSHOT_DELAY=<seconds>`. To see another language, add `--args -AppleLanguages "(en)"` (or `ja`, `zh-Hans`) after the app path.

## Rules

- Never automate the suno.com website. Use only the official MCP/API.
- Suno calls that spend credits (generation, stem separation, downloads) are confirmed with the user every time.
- songpipe song folders are only read. All work happens on the copy in `projects/`.
