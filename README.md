# AfterTake

A macOS app for refining songs made with Suno. Point at the exact spot to fix on a timeline that shows the waveform, the spectrogram and the sung words. Then compare the original with an AI's processed candidates instantly, using the number keys. An AI coding tool (Claude Code, Codex, Grok, Antigravity, OpenCode, Devin) reads what you marked over MCP and adds candidates.

You can also start from a beat: lay down drums, chords and bass section by section, save the beat, and have your AI make songs on it with Suno (see [Start from a beat](#start-from-a-beat)).

It works only on copies of song folders and never changes the original folder. The design notes (in Korean) are in [DESIGN.md](DESIGN.md).

AfterTake is an independent project. It is not made by, affiliated with or endorsed by Suno. It uses only Suno's official MCP server/API, through your own AI tool and your own Suno account.

```
aftertake/
  app/       SwiftUI + AppKit app (playback, timeline, marks)
  engine/    Python engine: song import, processing, candidates, MCP server
  projects/  per-song working copies (not in git)
  scripts/   build and translation scripts
```

## Requirements

- **A Mac with Apple Silicon (M1 or later) and macOS 15.0 or later.** Intel Macs are not supported (the DMG's engine, its ffmpeg and the MLX stem split are arm64 only).
- Download the notarized Apple Silicon DMG from the [latest GitHub release](https://github.com/ictechgy/aftertake/releases/latest), or build `build/AfterTake.app` yourself inside the clone (next to `engine/`) and make a self-contained DMG with `scripts/package-dmg.sh` (see [Self-contained DMG](#self-contained-dmg)).
- Xcode with Swift 6 (for `swift build` and `xcstringstool`)
- [uv](https://docs.astral.sh/uv/) for the Python engine (Python 3.12+ and ffmpeg come with it). The app looks for `uv` in `~/.local/bin` (the official installer), `/opt/homebrew/bin`, `/usr/local/bin` and `~/.cargo/bin`, because an app started from the Dock does not get your shell's `PATH`
- Optional: an AI coding tool with MCP support, and the Suno MCP server for stems, MIDI and lyric alignment

## Install

```bash
git clone https://github.com/ictechgy/aftertake.git
cd aftertake
(cd engine && uv sync)            # minimal core engine (+mido, +python-stretch)
# Optional local AI extras (downloaded models stay outside repo in ~/Library/Caches/AfterTake/models/):
# (cd engine && uv sync --extra ml-onnx)   # SwiftF0, RMVPE, Basic Pitch, Beat This!, CLAP
# (cd engine && uv sync --extra ml-mlx)    # Apple Silicon MLX stems (Kim MelBand / SubRoformer / SCNet / HTDemucs)
scripts/build-app.sh --open       # builds build/AfterTake.app and opens it
```

- The app finds the engine by walking up from `build/AfterTake.app` to the folder with `engine/pyproject.toml`, so keep the app inside the clone.
- If the clone is under Desktop or Documents, the first launch asks for access to that folder. Allow it once. `build-app.sh` signs with your Apple Development certificate if you have one (set `AFTERTAKE_SIGN` to choose another), so rebuilding won't ask again; without one it signs ad hoc.
- A source build's bundle ID is `com.coden.AfterTake.dev` and its name **AfterTake Dev**, so it never replaces or shares settings with the DMG's `com.coden.AfterTake` (`AFTERTAKE_BUNDLE_ID` changes it; `AFTERTAKE_VERSION` and `AFTERTAKE_BUILD` set the version, default `0.1.0` and `1`). Its first launch copies the settings of the earlier IDs (`com.coden.AfterTake`, `local.aftertake.app`, `local.songstudio.app`) once, but macOS asks for folder and microphone access once more: privacy permissions belong to a bundle ID, so a prompt after an ID change is normal.
- The app is in Korean, English, Japanese and Chinese (Simplified). By default it follows the Mac's language (System Settings › General › Language & Region, or per app); other languages get English. The first launch asks for a language, and it can be changed later under 설정 › 언어, from the globe button on the start screen, or in the View menu. A change takes effect when the app is reopened (it offers 지금 다시 열기, which saves your edits first).

### Translations

Korean text in the code is the key. After adding or changing text, run `scripts/sync-strings.sh` (adds new keys to `app/Localizable.xcstrings`), add the English, Japanese and Chinese to `app/translations.py`, then `scripts/apply-translations.py` (writes them in and checks the placeholders). `build-app.sh` runs the sync and warns about anything untranslated.

### Installing the DMG

1. Open `AfterTake-<version>-arm64.dmg` and **drag AfterTake into Applications**, then start it from there. Started from the disk image or from Downloads, macOS runs it from a randomized read-only copy (App Translocation): the app shows a banner asking you to move it, and the engine's files cannot be trusted there.
2. The first launch asks for access to folders you open (Desktop, Documents, Downloads) and, for vocal recording, the microphone. These prompts come again whenever the app's bundle ID changes (for example between a source build, AfterTake Dev, and the DMG's AfterTake); that is normal macOS behaviour.
3. Projects live in `~/AfterTake/Projects`. Projects you made with a source build elsewhere still open (파일 → 프로젝트 열기…); the start screen points to the last one.

- **Updates:** a release DMG built with a Sparkle key checks for a new version once a day with [Sparkle 2](https://sparkle-project.org) (MIT): it reads the GitHub release's `appcast.xml`, sends no system profile, asks before downloading, and installs only an update whose EdDSA signature and code signature match. 설정 → 업데이트 turns the automatic check off; AfterTake → 업데이트 확인… (or 도움말 → 업데이트 확인…) checks now. A source build, or a DMG built without a key, never checks: 업데이트 확인… opens the [releases page](https://github.com/ictechgy/aftertake/releases), and you update by quitting AfterTake and replacing the app in Applications. Projects and settings stay either way.
- **Bug reports:** 도움말 → 문제 제보… opens [the issue tracker](https://github.com/ictechgy/aftertake/issues). Say the version from 도움말 → 이용 안내 (`v0.1.0 (build 5)`) and what you did; don't attach songs you can't share.
- **Rolling back:** keep the previous DMG. Quit AfterTake, drag the older app from its DMG into Applications (replace), and start it. Projects stay in `~/AfterTake/Projects`; a project file written by a newer version may need that version again.

### Self-contained DMG

```bash
scripts/build-lgpl-ffmpeg-mac.sh           # once: build/ffmpeg-lgpl-arm64/bin/ffmpeg (LGPL-2.1+, from source)
AFTERTAKE_BUILD=6 scripts/package-dmg.sh --version 0.2.0 \
    --ffmpeg build/ffmpeg-lgpl-arm64/bin/ffmpeg --require-custom-ffmpeg   # build/AfterTake-0.2.0-arm64.dmg
```

Update checks (Sparkle 2) need one EdDSA key pair, made once; the private key stays in your login keychain:

```bash
scripts/make-appcast.sh --init-key          # prints the public key only (back the private key up in Keychain Access)
scripts/package-dmg.sh --version 0.2.0 --build 6 --ffmpeg build/ffmpeg-lgpl-arm64/bin/ffmpeg --require-custom-ffmpeg \
    --sparkle-public-key <public key> --notarize --keychain-profile <profile>
scripts/make-appcast.sh --dmg build/AfterTake-0.2.0-arm64.dmg \
    --download-url-prefix https://github.com/ictechgy/aftertake/releases/download/v0.2.0/ \
    --release-notes build/release-notes-0.2.0.md --out build/appcast.xml
```

`generate_appcast` signs only a DMG whose app carries the matching `SUPublicEDKey`, so a DMG built without `--sparkle-public-key` gets no appcast (`make-appcast.sh` stops and says so). Upload the DMG and `appcast.xml` to the same GitHub release: the app reads `releases/latest/download/appcast.xml` (`--sparkle-feed-url` changes it). Every build embeds `Sparkle.framework` in `Contents/Frameworks` (`build-app.sh` copies it with `ditto`, adds the `@executable_path/../Frameworks` rpath, drops the build folder's, and checks `otool -L`); Info.plist gets `SUFeedURL`, `SUPublicEDKey` (32-byte Base64, checked), `SUEnableAutomaticChecks`, `SUScheduledCheckInterval` 86400 and `SUEnableSystemProfile` false only when `AFTERTAKE_SPARKLE_FEED_URL` and `AFTERTAKE_SPARKLE_PUBLIC_KEY` are both set. `package-dmg.sh` signs Sparkle inside out (Downloader.xpc, Installer.xpc, Autoupdate, Updater.app, the framework) with the Developer ID, hardened runtime and timestamp, checks each one's TeamIdentifier, and checks that the `/tmp` copy loads Sparkle from its own bundle. `--notarize` refuses `--allow-dirty`, `--allow-gpl-ffmpeg`, `--allow-dev-sign`, `--skip-smoke` and a missing Sparkle key (`--allow-no-sparkle-key` for a release without update checks).

The DMG's app needs no clone, no uv and no Xcode: `Contents/Resources/engine` holds a Python of its own (python-build-standalone 3.12) with the engine and the `all-ml` extra installed from `engine/uv.lock` (arm64 wheels, hashes checked), one ffmpeg, the native stretch library built ahead of time and the launchers `aftertake-engine` / `aftertake-mcp` (the MCP setup sheet shows the second one's path). Projects go to `~/AfterTake/Projects` (`AFTERTAKE_PROJECTS` changes it). The script builds the release app, bundles the engine (`scripts/bundle-mac-engine.py`), signs every Mach-O file inside out with your Developer ID (hardened runtime, timestamp, `app/Resources/AfterTake.entitlements`), writes the engine's manifest again from the signed bytes, signs the app, runs `codesign --verify --deep --strict`, smoke-tests a copy in `/tmp` with no uv on `PATH`, then makes and signs the DMG. `--ml-extra ml-mlx|ml-onnx|none` makes a smaller one; `--skip-smoke` skips the smoke test.

- The release app is put together in a temporary folder; `build/AfterTake.app` (the dev build) is never touched. The script refuses a signer other than "Developer ID Application" (`--allow-dev-sign` for a local test), a working tree with uncommitted changes (`--allow-dirty`), and any ffmpeg but an LGPL-2.1+ build with its licence texts (`--allow-gpl-ffmpeg` for a local test). `--build N` (or `AFTERTAKE_BUILD`) sets `CFBundleVersion`. The engine's manifest records the git commit, the ffmpeg version, licence and SHA-256.
- Notarizing is a separate, explicit step: `--notarize (--keychain-profile <profile> | --notary-key <AuthKey.p8> --notary-key-id <id> [--notary-issuer <uuid>])`. The API key options replace only `notarytool`'s Keychain profile lookup (Developer ID code signing still uses the keychain); `--notary-issuer` is required for Team App Store Connect API keys and omitted for Individual API keys where supported by Apple's Notary API. It notarizes and staples the app, checks it with `spctl -t exec`, then makes, signs, notarizes and staples the DMG and checks it with `spctl -t open`; any refusal stops the script and prints the notary log. Until then Gatekeeper refuses the DMG on another Mac.
- FFmpeg: `scripts/build-lgpl-ffmpeg-mac.sh` downloads the official FFmpeg, libogg, libvorbis and opus source tarballs (pinned SHA-256), builds a static arm64 ffmpeg with `--disable-gpl --disable-nonfree --disable-version3` linking only system libraries, and checks it (`otool -L`, `-version`, the encoders, filters and decoders the engine uses, a round trip through every container). imageio-ffmpeg's own build (`--enable-gpl`, libx264, libx265) is for development only and never ships.
- `python3 scripts/bundle-mac-engine.py --verify <engine folder> --run-smoke` checks a bundle on its own; `--help` lists the rest.

## Bring in a song

A song folder holds the audio and a small `song.md` with the title and the lyrics:

```
my-song/
  audio.wav          # or audio.flac, audio.mp3, audio.m4a
  song.md
  lyrics.lrc         # optional: hand-checked line times
  build/transcript.json   # optional: Whisper words {"words": [{"w", "s", "e"}, ...]}
```

```markdown
---
title: "My Song"
instrumental: false
---

## Lyrics
[Verse 1]
first line of the lyrics
second line

[Chorus]
...
```

Only `title`, `instrumental` and the `## Lyrics` (or `## 가사`) section are read; other keys are ignored. The lyrics run from that heading to a `## Description` heading or the end of the file, so put any other notes above it. Section tags like `[Verse 1]` or `[Chorus]` name the lines in the app.

From the app's **File → 곡 또는 ZIP 가져오기… (⌘I)**, pick a song folder or a Suno `.zip` export archive (safely importing audio and any bundled stems). Or use the terminal:

```bash
uv run --project engine aftertake-engine import path/to/my-song-or-zip [--suno-words alignment.json]
```

- The audio is copied as-is into `projects/<slug>/audio.wav`. The app's time axis follows this file. The Suno Studio clock was off by about 2.3 seconds, but here the file and the screen use the same clock.
- Word timings come from Suno's lyric alignment if you have it (`--suno-words`, the saved `audio-lyrics-alignment` result from the Suno MCP). Otherwise they come from `build/transcript.json` and `lyrics.lrc`. Without any of these the song is imported without lyric timings. Estimated words are shown dimmed. Whisper times run early (up to a second), so for a project that already exists, fetch the alignment (free) for the confirmed take and run `aftertake-engine lyrics <project> --suno <file>`, or ask the AI to use `retime_lyrics`.

## Start from a beat

**새 비트…** (`⌘N`, or **새 비트** when no song is open) asks for a name and opens a six-card vibe picker where you can listen to each style's chorus right away before entering **쉽게 만들기** (Easy mode, the default) or switching to **자세히 고치기** (Detailed mode) at the top.

| Action | How |
|---|---|
| Play, to the start, loop | `Space`, **전체 듣기**, **처음으로** (`Home`), **이 구간만 계속 듣기** (`L`, with a visible loop status pill and **전체 듣기** reset) |
| Easy mode (default) | Pick a song **스타일** (6 styles), **빠르기** (**느리게 \| 보통 \| 빠르게** or **두드려 맞추기**), and **분위기** (warm, wistful, bright, dark, and more). **노래 흐름** shows each section's fullness (bar height) and approximate duration; click a block to set its **소리 세기** (**조용히 \| 보통 \| 꽉 차게**) and **길이** (**조금 짧게 \| 조금 길게**), or **+ 구간 추가**. Undo with **되돌리기** or `⌘Z` |
| Detailed mode (**자세히 고치기**) | Switch at the top bar for the full bar ruler, 6-lane timeline (sections, chords, drums, keys, bass), edge-drag resizing, named drum cards + 16-step **드럼 직접 고치기** grid (with per-row solo/mute/sound), chord progression cards + per-bar chords (1–8 bar cycles, **앞 코드 그대로**, **쉬기 (N.C.)**), BPM, key, and **곡 전체 설정** (swing, humanize, keys/bass rhythms and levels) |
| Export for Suno | **반주 파일 만들기** (or **비트 저장** in Detailed mode) writes `bases/beat-<id>.wav` (48 kHz, 24-bit, exactly as heard) and a copy of the beat it was made from. Once ready, click **AI에 보낼 말 복사** and paste it into your AI chat |
| AI beat creation & edits | Ask your AI to draft a beat from scratch (`create_beat` — a notification banner lets you open it right away) or suggest revisions to an open beat (`propose_beat`). Compare **내 비트 \| AI 제안** live with `` ` `` and click **적용하기** (undoable with `⌘Z`) or **버리기** |

The built-in synth voices (**808**, **EP**, 7 drums) are 100% deterministic, and you can switch keys and bass to real **macOS DLS** instruments (`piano`, `rhodes`, `pad`, `acoustic-guitar`, `finger-bass`, `synth-bass`, `upright-bass`) or drop custom `.sf2` SoundFont files into `~/Library/Application Support/AfterTake/soundfonts/` (**TinySoundFont**, MIT), plus export multi-track **MIDI** (`beat-midi`). Nothing clips: a smooth limiter turns peaks down. Then tell your AI "이 비트로 곡 뽑아 줘": with `get_beat` it reads the sections, bars and chords, uploads the saved beat with the official Suno MCP and makes the song with your lyrics, style and voice. **커버** plays the beat again in that style (tempo and form stay, the sound is new), **연장** keeps the beat as it is up to a section and continues from there, **악기 추가** keeps the beat's own audio under a new layer of voice and instruments. Suno calls cost credits and the AI asks first.

## Using the app

A song opens on one screen with two stages. The simple stage on top shows the whole song as one waveform with the places to look at marked on it (red while a choice is waiting, grey once done); the app scans the song when you open it and lists places that may bother you in plain words in the right panel (**마커 N · 곡 점검 · 완성본**). Drag over the part that bothers you, pick what the sound is like (hiss, click, ringing tone, harsh "s", metallic) and the app makes one fix, which you compare against the original, set to 약하게 / 알맞게 / 세게, and keep or drop with **이걸로 선택** / **원본 유지**. Lyrics, pronunciation and melody are said to be Suno's to remake, with a note you can copy. **정밀 보기** (`⌘0`, the button at the left of the stage bar, or the 보기 menu) opens the detailed stage under it on the same markers and fixes: fix lanes (`⌘1`), the spectrogram (`⌘2`), notes (`⌘3`) and stem lanes (`⌘4`), with the full workbench described below. There is no separate easy/detailed mode and no first-run question; **화면 테마** (보기 menu) follows the system or stays light or dark. **‹ 곡 목록** at the left of the bar closes the song and goes back to the start screen with your recent work; nothing is lost. **도움말 › 안내 말풍선 다시 보기** replays the guide bubbles (on the start screen too).

| Action | How |
|---|---|
| Play/pause | `Space` |
| Go to the start | **처음으로** (the button left of play) or `Home` (`fn`+`←` on a laptop): back to 0:00, with the timeline scrolled there at the same zoom. A loop that doesn't hold 0:00 ends, as with any move outside it |
| Move | Click (the open mark stays open). Click a word to jump to it; double-click a word to select and loop that word |
| Select a range | Drag |
| Marker | **마커 추가** button or `M`. With a selection it marks a range; without one, a point at the cursor. The top bar spells out the range ("구간 0:30.00–0:32.00 2.00초", or "마커 3 …") and so does the ruler. Markers take their type's colour. The marker opens in the right panel: 유형, 구간, a note, 비교 듣기, then 수정 with two ways (AI 요청 with 강도, or 직접 수정) |
| Move a marker | Select it, then `←`/`→` moves 10 ms (`Shift` for 1 ms). You can also drag it or its edges |
| Loop | **구간 반복** or `L` (blue when on). Loops the selection, or the selected marker (a point loops 0.2 s on each side) |
| Speed | **속도** 0.25× / 0.5× / 0.75× / 1× in the top bar, or `[` / `]`. The pitch stays |
| Switch sound | Click a row under 비교 듣기, or `0` original, `1`–`9` the open marker's fixes. Fix numbers count from 1 on each marker ("3번 수정본" is fix 3 of that marker) and never change; a key plays the open marker's fix with that number, as soon as it has loaded if it is still loading. With no marker open, `1`–`9` play nothing and say how they work. The **원본 \| 수정본** switch in the top bar (or `` ` ``) flips between the original and the last fix. Switching uses a 5 ms crossfade at the same position. Fixes numbered 10 and up, fixes without a marker and fixes of deleted markers play when you click their row. Going to a fix turns stem solo and mute off, since they play the original's stems |
| Put away | While a fix plays, **보관** (or right-click) folds a fix you won't use under **보관한 수정본 N개**; **꺼내기** brings it back. It keeps its number and its key |
| Loudness match | On by default (보기 menu). Matches each candidate's loudness to the original over the loop range, so a quieter version doesn't lose the comparison just for being quieter |
| Zoom | The three icons in the top bar, pinch, `⌘`+scroll, `=`/`-`. `F` fits the whole song |
| Lyric timing | **가사** menu: `⌘[` / `⌘]` move by 0.01 s (`⇧` for 0.1 s) |
| Ask an AI | Under **AI에게 맡기기**, **요청 목록에 추가** puts the marker on the request list (nothing is sent from the app); then tell any connected AI "요청한 곳 고쳐 줘". Or **요청문 복사** and paste it. The 메모 goes with the request |
| Strengths | A fix made at three strengths shows as one row with **약하게 \| 보통 \| 세게**. Click one to switch to it at the same spot |
| What a fix removed | While a fix plays, **차이 듣기** (or `R`) plays only what it changed (original minus the fix). If you hear voice or instruments in it, the fix is too strong. `R` again, or **수정본 듣기**, goes back |
| Frequency band | With the frequency view on (`⌘2`), drag a box on it and press `M`: the marker keeps that band too. In the marker's detail, **이 대역만 듣기** (or `B`) plays only that band, original and fixes alike |
| Melody check | A fix whose notes changed shows **멜로디가 바뀌었을 수 있어요** in red, with the times; while you hear it, a red dotted line sits under those lyrics. A fix that only took a pitched sound out (a stray note, an instrument coming in) shows **원본에 있던 소리가 빠졌어요** in gray instead: fine if that was the point, and 차이 듣기 lets you hear what went |
| Stems | Split the song locally on your Mac without credits: **보컬 · 반주** (Kim MelBand RoFormer), **4스템** (SubRoformer 48k, SCNet Base, Kim + SCNet-large hybrid, or HTDemucs), or **6스템** (**HTDemucs-6s**, MLX research-only). Licences differ by model and are shown before a split: Kim, SubRoformer and SCNet weights are published under MIT, but their authors trained them on research datasets (MUSDB18 / MoisesDB), so the app marks them `dataset_notice` (open weights, review before a commercial release); **HTDemucs** / **HTDemucs-6s** carry the `#327` research-only notice (and Meta internal `CC-BY-NC` data for guitar/piano) and need your confirmation. Optional external CLI runners (**DeFormer-M/S** 12 stems `CC-BY-NC-4.0`, **audio-separator** MIT, **Demucs CLI** with research-only `htdemucs` weights) are **not** bundled in the DMG; in the free open-source build you can optionally install them on demand into `~/Library/Application Support/AfterTake/runners/` after consenting to each licence (pinned versions: `audio-separator[cpu]==0.49.1`, `demucs==4.1.0`, CPython 3.12.13 and a PyPI cutoff date, all recorded in the install receipt; audio-separator needs the Xcode command line tools). DeFormer and Demucs CLI outputs stay permanently tagged `author_restricted`, even under another name. DeFormer brings its 12 sounds in as up to 10 lanes for listening and comparing only: they do not add up to the song sample for sample, so no retake or pitch edit, and on macOS it runs on the CPU. A runner you registered yourself is never overwritten or removed by an install or uninstall; a half-finished install shows **복구·재설치…** and **잔여 파일 정리…**. For a commercial release, the safe route is to split in a tool whose terms you have cleared and bring the lossless WAV stems in with **외부 스템 가져오기…**. Suno stems can be requested through your AI; their credit cost is set by Suno, so check it with your AI or on Suno before it runs. Local splits sum back to the original cleanly (`residual < -100 dB`, 14 parts including **other**), unlocking the **음정/박자** card for sample-locked single-note pitch/timing shifts (`python-stretch`). Each part gets a lane under the waveform with **음표 · 솔로 · 뮤트** controls in the left gutter |
| Notes | **♪** on a stem shows its notes as a piano roll between the waveform and instrument lanes. Import Suno stem MIDI (`audio-midi`), drop in a single multi-track `.mid` export (e.g., from external NeuralNote v2 — kept external because `MuScriptor` weights are `CC-BY-NC-4.0`), or run local **Basic Pitch** (`transcribe`) and **SwiftF0** pitch tracking (`melody --backend auto`). Clicking a note selects it (`pitch`, `pitch_part`) |
| Song checkup | **곡 점검 → 점검 시작** measures problems common in AI songs over the whole song: harsh ㅅ·ㅈ·ㅊ, a continuous ring, section level differences, low-end phase cancellation, clipping, cut-off highs, abrupt endings, and out-of-tune vocal notes (using stem notes or optional **RMVPE** mix estimation when stems aren't split yet). Results remain suggestions until you click **+ 마커** or **제외** |
| Beat map & Search | Analyze bars, beats, BPM, and musical key (`aftertake-engine beats` / **Beat This! ONNX**) to overlay bar gridlines on the timeline, verify beat-to-song alignment (`verify_beat_alignment`), or run free-text audio search (`search-audio` / **LAION CLAP ONNX**) |
| Fix it yourself | In a marker's detail, **수정 → 직접 수정** runs up to eight effects in order: 클릭 제거, 고정음 제거, 기준만큼 줄이기, 노이즈 제거, 디에서, 쇳소리 제거 (transient/f0-protected), EQ, and **음정/박자** (on local `pitch_ok` stems). Switch an effect on or adjust its slider to render **이펙트 수정본** automatically |
| Finished song & Export | **완성본** mixes chosen fixes, optional whole-song denoise/soften, and either plain-gain or **2-pass EBU R128 Dynamic** loudness (with LRA target). **코덱 미리듣기** reports true peak, headroom margin, and one-click ceiling recommendations. **내보내기…** writes WAV, TXT/LRC/TTML lyrics, and notes, and **REAPER로 내보내기…** adds a `.rpp` session with muted stems |
| Spectral repair | **고정음 제거** finds tones that stay at one pitch while the music moves (a hum, a whine, Suno's whistle) and cuts each only where it sticks out. Without a band it leaves a tone it can't tell from a sung partial and names it; to take it, draw a box at that pitch (a new marker with a band) and switch 고정음 제거 on there. **기준만큼 줄이기** turns down only what stands above a reference: **앞뒤** (the sound just before and after the marker; needs a band) or **다른 반복** (the same lyrics sung again elsewhere: listen to each and press **기준으로**; at first the best match is used). **배음 제한** keeps the other effects on the note's partials (**배음만**, with a picked note or the vocal's notes) or between them (**배음 사이**, e.g. breath and hiss between a held note's partials) |
| Find similar spots | In a marker's detail, open **비슷한 곳 찾기** and press **곡 전체에서 찾기** to look for the same sound elsewhere (markers up to 1 s). With 고정음 제거 on, it looks for the same pitch instead (any length). Each place is a suggestion (a grey hollow diamond on the ruler while that marker is open): click it to hear it, then **+ 마커** to mark it like the original, with the same band, effects and 수정 대상 (made right away), or **제외** to drop it. **모두 마커 추가** copies the effects without making them, and can be undone once |
| Choose | The row playing under 비교 듣기 offers **이걸로 선택** (on 원본, **원본 유지**: keep the original). The chosen row then shows ✓ 선택됨 (or ✓ 원본 유지); **선택 취소** next to 비교 듣기 undoes it |
| Finished song | **완성본** (under 스템) puts the fix chosen on each marker into one song, then an optional whole-song pass (**노이즈 줄이기** `afftdn nr=18`, **고역 부드럽게** −4.5 dB above 7.5 kHz) and loudness (**−14 LUFS로 맞추기**: plain gain, stopped at −1 dBTP true peak, no limiter). **완성본 만들기** takes a few seconds; click its row to hear it, and `` ` `` flips between it and the original. A fix made on top of another marker's fix brings only its own change, so each marker ends up as you chose; places two fixes both change, markers left unchosen, and the like are listed. After a choice or a switch changes, it says so until you make it again |
| Codec preview | Under the 완성본 row, **코덱 미리듣기 → 만들기** encodes the finished song the way streaming services do and decodes it back (a few seconds): **Apple Music · AAC 256** (Apple's own encoder, `afconvert`; ffmpeg's AAC where it can't), **YouTube · Opus 128** and **Spotify · Vorbis 96** (Spotify's normal quality; high and lossless are cleaner). Click a row to hear it at the same spot: the top switch becomes `[완성본 \| YouTube · Opus 128]`, `` ` `` flips between them and **R** plays the difference (the whole song faintly is normal). Each row shows the decoded true peak; places where a decode goes over 0 dBFS are listed in the accent colour, and clicking one loops it. Nothing in the finished song changes, and a new finished song removes the preview |
| Export | **내보내기…** in 완성본 asks for a folder and makes `<title>-<date>/` in it: the WAV (24-bit), `lyrics.txt` (stanzas, no tags), `lyrics.lrc`, `lyrics.ttml`, and `README.md` / `aftertake.json` saying which fixes, processing and loudness made it (and the codec preview's peaks, when one was made from that finished song). Tempo correction, cover art and the distributor's form are not done here |

## Connect an AI (MCP)

The engine is a stdio MCP server, so any tool that speaks MCP can use it. Register it once per tool:

```bash
UV=$(command -v uv); E=/path/to/aftertake/engine
claude mcp add -s user aftertake -- $UV run --project $E aftertake-engine mcp       # Full toolset (default)
# Optional scoped profiles (`full`, `core`, `beat`, `studio`):
# claude mcp add -s user aftertake -- $UV run --project $E aftertake-engine mcp --profile core
codex mcp add aftertake -- $UV run --project $E aftertake-engine mcp                # Codex
grok mcp add -s user aftertake -- $UV run --project $E aftertake-engine mcp         # Grok
agy mcp add aftertake $UV run --project $E aftertake-engine mcp                     # Antigravity
opencode mcp add --global aftertake -- $UV run --project $E aftertake-engine mcp    # OpenCode
```

- Use the full path to `uv`: a tool started from the Dock may not have your shell's `PATH`.
- Devin reads Claude Code's `~/.claude.json`, so it needs nothing extra.
- If you run Claude from another settings folder (for example the Orca app), register it there too.
- For Codex, add `tool_timeout_sec = 600` under `[mcp_servers.aftertake]` in `~/.codex/config.toml`. The default 60 seconds can be too short for `import_song`.
- A session that was already open sees the server, or a new tool, only after a restart. Its MCP server keeps running the code it started with, so restart the AI session (Claude Code or another tool) after updating AfterTake. A server started before `add_marks` doesn't have it, and the fixes it adds still get the old project-wide key (`slot`) instead of a per-marker `number` (the engine and the app number them afterwards). Rebuild the app too: an older build doesn't take AI markers, and `add_marks` says so.

What the AI can do:
- `get_requests`: the marks you asked to have fixed (고쳐 달라고 하기), across all projects
- `get_marks` / `get_project`: read the marks, with the words inside and around each one. Each has its `number` (the 마커 N the user says: its place in the list, which moves when a mark is added earlier) and `source` (`"ai"` for one made with `add_marks`); AI markers the app hasn't taken yet come last with `pending: true`. `get_project` also lists the candidates with their fix `number`
- `get_selection`: what you are listening to in the app now, and the open marker (`open_mark`, with `open_mark_number`): a bare "3번 수정본" means fix 3 of that marker. When the app is closed, this reports `app_running: false`
- `extract_region`: cut a mark's range to a WAV for processing
- `add_candidate`: register a processed file as a candidate. Delays such as afftdn's 1200 samples are found and corrected automatically. A region file is laid into the original with crossfades. To stack fixes, pass `base_candidate_id`
  Pass `group` and `strength` (`soft`/`normal`/`hard`) to make one fix at three strengths. Each candidate comes back with `melody`: `kept: false` means the notes changed (or a sound was added), at the times in `differs`; `removed` lists where a pitched sound was taken out without moving notes. `seams` lists places where the candidate jumps or drops suddenly and the original does not (a missing crossfade, for example). Both are hints for listening, not verdicts
  Each candidate gets a fix `number`, counted from 1 per marker (candidates without a marker count on their own). A number never changes and is never given again, even after the candidate is removed; while its marker is open, keys `1`–`9` play fixes 1–9. `mark_id` can also be an id from `add_marks`, even while it is pending
- `add_marks`: make markers when the user asks you to mark spots, or to fix a spot that has no marker (what you find unasked stays a suggestion). Up to 20 per call, each with `start`, `end` (left out: a point), `kind`, `note` (its first line is the marker's name in the app) and optionally `fmin`/`fmax` and `stem`. A spot already marked (start and end within 10 ms, same band and stem) comes back as `exists`. When the app has the song open, it takes them within about a second (`added`, with the 마커 N) and shows them with a grey **AI** tag, without moving what you hear; otherwise they are `pending` and come in when the app next opens the song. The returned id works at once with `add_candidate`, `render_chain`, `extract_region`, `find_similar` and `find_donors`
- `check_candidates`: run the melody and seam checks on candidates made before they existed
- `render_chain`: draft a fix with the app's cards (`declick`, `tonal`, `attenuate`, `denoise`, `deess`, `deshimmer`, `eq`, each with an amount 0-1; `attenuate` also takes `ref` `near`/`repeat` and an `offset`). The user can open the draft as cards and adjust it. A mark's `harmonics` keeps the change of the other cards (not `declick` and `tonal`) on the note's partials or between them. On a `stem` mark only `declick`, `deess` and `deshimmer` run
- `find_donors`: the places where a mark's lyric line is sung again, lined up with the mark, as references for `attenuate` with `ref: "repeat"` (the user listens and picks in the app)
- `import_stems`: bring Suno stem files (`vocals-1.wav`, `instrumental-2.wav` ...) into a project, lined up with the original. Make them with the Suno MCP `audio-stems-create` only after the user agrees to the cost
- `import_midi`: bring Suno MIDI transcriptions of the kept stems (`vocals.mid`, `keyboard.mid` ...) in for the piano-roll view. `audio-midi` on a Get Stems stem is free on Premier; without MIDI the engine measures the vocal and bass notes itself
- `checkup`: the whole-song checkup (same as the app's 점검하기). Findings are suggestions for the user
- `find_similar`: search the song for sounds like a mark's (for a mark with `tonal` on, the same pitch). The results show up in the app as suggestions for the user to accept or drop
- Marks with `fmin`/`fmax` (Hz) have a frequency band: `extract_region` also returns `band_path` (that band only); process it and add it with `add_candidate(..., band_only=true)`, and nothing outside the band changes
- `retime_lyrics`: replace word timings with Suno's own alignment (refuses one that matches under 60% of the words)
- `make_master`: make the finished song (완성본) with the settings you chose in the app, and export it when you name a folder. `get_project` reports whether one exists, whether it is out of date, and its notes
- `codec_preview`: the codec preview (AAC 256, Opus 128, Vorbis 96) of the finished song, for the user to hear in the app; returns each decode's true peak and any samples over full scale with their times
- `get_beat`: a beat project (made in the app or by the AI): tempo, key, sections with their ids, bars, times, patterns and chords, pending AI proposals, and the saved beat files to upload. Its description says how to make a song from it; song tools refuse a beat
- `create_beat` / `propose_beat`: make a brand-new beat project from a vibe, key, mood, or custom section patterns/chords (`create_beat`), or propose edits (`tempo`, `key`, `mood`, `vibe`, full `sections`, or targeted `section_edits`) to an existing beat in `beat_proposals.json` so the user can A/B compare with `` ` `` and apply in one undoable step without overwriting `beat.json` directly
- `remove_candidate`, `import_song`, `get_lyrics`, `list_projects` (each with its `kind`: `song` or `beat`)
- Studio & local ML tools: `separate_local_stems` (free local MLX/ONNX split; MIT vocal default, `#327` confirmation for Demucs, `quality` fast/precise; the stems it replaces are kept in `stems/.backup`), `restore_stems_backup` (bring the kept stems back; CLI `stems-restore`), `transcribe_local` (Basic Pitch ONNX chord stems), `transcribe_to_beat` (hum → beat sketch), `analyze_beats` (Beat This! / DP tempo & key map), `verify_beat_alignment`, `search_audio` (CLAP semantic audio search), `export_beat_midi`, `make_master(..., export_daw="reaper")`

Example flow: add markers in the app and press 요청 목록에 추가 on each, then tell the AI "요청한 곳 고쳐 줘". It reads the requests and adds one fix at three strengths. You click the row under 비교 듣기, switch 약하게 / 보통 / 세게, press `R` to hear what each one changed, and press 이걸로 선택 on the one you like.

## Tests

```bash
(cd engine && uv run pytest -q)
(cd app && swift test)
python3 scripts/harness.py tier0     # everything that needs no build, in seconds; CI runs it for every push to main and agent/**, and every pull request
python3 scripts/mac-ui-smoke.py      # builds the app with its test hooks and walks through it on made-up songs
```

`scripts/harness.py tier1` runs all the suites in a folder of their own and writes what passed for which commit (`--evidence-out`); `scripts/harness.py report --evidence FILE` reads it back. What is checked, and which features each platform has, is in `contract/product/`.

Whether a change is done is one command, and one screen of answer:

```bash
python3 scripts/harness.py plan                            # what this change has to show, and where that is run
python3 scripts/harness.py verify-done --run               # runs what is missing here, and writes the receipt
git config core.hooksPath .githooks                        # optional: before a push, the receipt of what is checked out; a FAIL stops it
```

`contract/product/completion-policy.json` says which files ask for which gates. A hard gate (tests, a build, the real window, a review of anything that touches the file contract, the sound, signing, packaging or what judges a change: `scripts/harness.py` and its parts, the policy, the workflows, the hook) holds a change back and cannot be waived. A soft one is shown and is the owner's to answer: `harness.py ack GATE --note "..."` after listening or looking, or `harness.py waive GATE --reason "..." --days N` (14 days at most). A change to the other checks (the script tests, the walks through the windows) is a warning, `checks-changed`. A change that takes away a test, a check, an expected result or a rule says so under 약해진 것 and needs a review. The first line is `READY` at best on a computer (the rest is left to CI by name), and `DONE` only from the `completion` job of `.github/workflows/ci.yml`, which runs for every push to `main` and `agent/**` and for every pull request.

A reviewer (never the one who wrote the change) runs `harness.py review --verdict approve --by ID --author ID` and puts the line it prints, `Reviewed-Tree: <tree> approve by=ID author=ID`, into a commit message on the branch. Who wrote the change is what git says of its commits: author, committer and `Co-authored-by`. A reviewer who asks for changes has to come back and approve the very tree the change is by then: an approval of an older one does not take that back, and neither does anybody else's. When something they turned down is put back later, what they said of it is back too. A reviewer who has written some of the change meanwhile takes back what they said the same way, and another one still has to approve it.

A release asks for the owner's answers since the last release of the same platform, and for none that was put off: `harness.py verify-done --stage release --platform mac|windows --base <prev-release-sha>` (`scripts/package-dmg.sh --notarize` and `windows-release.yml` run it). Without `--base` it is refused. `harness.py previous-release --platform mac|windows --repository ictechgy/aftertake` says which commit that is: it asks GitHub for the last published release that has that platform's app, and never goes by a tag of this clone. Without `--platform` it is the older of the two. What both platforms share (the sound, the engine, a review) is asked for by both.

`LocalizationTests` fails if a text in the catalogue is missing a language. A text in the sources that the catalogue does not have fails CI's `strings-synced` job (`scripts/sync-strings.sh`).

The app tests check playback offline: nothing starts or stops dead (play, pause, a jump, a loop change, new audio, the end of a source), fades that overlap keep the level, switching between sources has no step larger than the crossfade allows, the loop seam doesn't click, and a source shorter than the others is silent past its end.

## Debugging

Pass environment variables at launch and the app saves its own window as an image (this needs no screen-recording permission). These hooks are in debug builds (`swift build`, `swift run`) and in a release bundle built with `scripts/build-app.sh --test-hooks`; a plain `build-app.sh` bundle and the DMG have none of them.

```bash
open --env AFTERTAKE_SNAPSHOT=/tmp/shot.png --env AFTERTAKE_VIEW=29.2,31.2 \
     --env AFTERTAKE_SELECT_MARK=m1a2b3c --env AFTERTAKE_ACTIVE=1 build/AfterTake.app
```

Here `m1a2b3c` stands for a mark id from the project's `marks.json`. You can also use `AFTERTAKE_CURSOR=<seconds>`, `AFTERTAKE_SELECT=a,b`, `AFTERTAKE_MARK=1` (creates a mark), `AFTERTAKE_SELECT_MARK=<id>` (opens that marker; with `AFTERTAKE_REVEAL=1` the timeline zooms onto it, as a click in the list does), `AFTERTAKE_ACTIVE=<n>` (`1`–`9` press that number key after `AFTERTAKE_SELECT_MARK`, so the opened marker's fix with that number plays, once it has loaded; with no marker open they only show the hint. `0` plays the original; `11` and `12`–`14` as below), `AFTERTAKE_DELETE_MARK=<id>` (deletes it, showing 되돌리기; only with `AFTERTAKE_OPEN` on a copy, since the deletion is saved), `AFTERTAKE_REMOVED=1` (hear what the active candidate removed), `AFTERTAKE_SPECTRUM=1` (frequency view on), `AFTERTAKE_TAKES=all|one` (after `AFTERTAKE_SELECT_MARK`: every fix of the opened marker gets its lane, or the lanes are folded to the one compared; unsaid, a marker with four or more opens folded; a marker with one fix has nothing to fold), `AFTERTAKE_STEMS=0` (the stem rows folded to their header row), `AFTERTAKE_RENDER=1` (render the selected mark's cards), `AFTERTAKE_ACCEPT_FINDING=<id>` (accept a 곡 점검 finding from checkup.json), `AFTERTAKE_SOLO=<part>` / `AFTERTAKE_MUTE=<part>` (스템 솔로 / 뮤트), `AFTERTAKE_LOOP=1` (구간 반복 on), `AFTERTAKE_SPEED=0.5` (재생 속도), `AFTERTAKE_WINDOW=w,h` (창 크기), `AFTERTAKE_NOTES=<part>` (음표 줄에 그 악기, 빈 값이면 머리 한 줄로 접힘), `AFTERTAKE_PICK=<seconds>` (음표 줄에서 그 시각의 음을 선택, `AFTERTAKE_MARK=1`과 함께면 마커 추가), `AFTERTAKE_MASTER=1` (완성본 section open; `AFTERTAKE_ACTIVE=11` plays the 완성본; `AFTERTAKE_BUILD_MASTER=1` presses 완성본 만들기; `AFTERTAKE_ACTIVE=12`–`14` plays a codec preview version), `AFTERTAKE_HINTS=1` (show the one-time bubbles in a screenshot run), `AFTERTAKE_BAND=lo,hi` (Hz, a box with `AFTERTAKE_SELECT`), `AFTERTAKE_APPEARANCE=light|dark`, `AFTERTAKE_DETAIL=1|0` (정밀 보기 open or closed at start; a screenshot run opens it unless this says otherwise; the older `AFTERTAKE_EASY=1` still means closed), `AFTERTAKE_OPEN=<project folder>` (opens that folder without remembering it; a beat folder opens the beat screen, where `AFTERTAKE_BEAT_SECTION=<n>` selects section n from 0, `AFTERTAKE_LOOP=1` loops it, `AFTERTAKE_BEAT_PICKER=1` opens the vibe picker, `AFTERTAKE_BEAT_DETAILED=1` opens Detailed mode, `AFTERTAKE_BEAT_OPEN=1` opens Detailed mode with 드럼 직접 고치기 and 곡 전체 설정, `AFTERTAKE_BEAT_PREVIEW_PROPOSAL=1` previews the first pending AI beat proposal, `AFTERTAKE_BEAT_EXPORT=1` exports the beat WAV and `AFTERTAKE_BEAT_BENCH=1` prints how long a whole build and an export take), `AFTERTAKE_BEAT_TAB=section|piano|tracks|mixer` (the detailed mode's editor tab), `AFTERTAKE_BEAT_MIXER_ROW=<row id or master>` (the strip the mixer's panel shows), `AFTERTAKE_BEAT_AUTOMATION=1`, `AFTERTAKE_SNAPSHOT_DELAY=<seconds>` and `AFTERTAKE_SNAPSHOT_SETTLE=<seconds>` (how long before the image these settings are applied, default 1.5; a marker's fix lanes and spectrograms need longer in a debug build). To see another language, add `--args -AppleLanguages "(en)"` (or `ja`, `zh-Hans`) after the app path.

In debug builds only (`swift build`, `swift run`; the release bundle from `scripts/build-app.sh` has none of it unless built with `--test-hooks`, which passes `-Xswiftc -DAFTERTAKE_TESTHOOKS`): `AFTERTAKE_SCRIPT=<file>` plays a list of clicks, drags and keys into the app's own windows and saves what it shows, so a whole pass through the app can be checked without permission to control or record the screen. The events go into the app's own event queue: with `AFTERTAKE_SCRIPT_BACKGROUND=1` the app stays behind whatever you are doing, and `AFTERTAKE_SILENT=1` plays with nothing coming out of the speakers (the playhead and the meters still move). One step per line: `wait 0.5`, `window 1440 900`, `shot /path.png` (every visible window, sheets and popovers included), `state /path.json` (project, markers, fixed versions, what plays, the folds as `takes_folded`, `stems_shown` and `notes_part`; a beat's sections and tempo), `tree /path.txt` (what accessibility sees; AppKit parts only), `click x y [cmd,shift]`, `dclick`, `rclick`, `drag x1 y1 x2 y2 [seconds]`, `scroll x y dx dy`, `key space|return|esc|left|…|<character> [cmd,shift]`, `type text`, `undo` (the top bar's ↩), `import /folder`, `open /project`, `export /folder`, `newbeat name` (what the file panels and the name box would have handed over), `until candidates=1 [30]` (waits, 30 s if not given, until a value of `state` is that: a list by its count, text by what it holds; a miss is logged as `FAILED: until …`, as a picture or a file that could not be written is), `log words`, `quit`. Points count from the main window's top left (an image's pixels / 2). `AFTERTAKE_SOUNDFONTS=<folder>` stands in for `~/Library/Application Support/AfterTake/soundfonts`, so a test run neither lists nor plays your own SoundFonts. `AFTERTAKE_SCRIPT_LOG=<file>` takes the log, `AFTERTAKE_SCRIPT_VERBOSE=1` adds the view each click lands on. Limits: ⌘ shortcuts do not reach the menu bar while the app is in the background, file panels are skipped by the steps above, nothing is heard, and a first click on a window in the background cannot be tested (for the run, the classes it clicks on are made to take that click; they are handed back when the last step is done). The comment at the top of `app/Sources/AfterTake/DebugScript.swift` lists the steps.

The iPhone app has the same kind of help in Debug builds only: launch it in a simulator with `AFTERTAKE_DEMO=<folder of sample projects>` and it fills its library from those folders with no Mac paired. `AFTERTAKE_DEMO_SCREEN=library|player|list|marker|info|pairing` picks the screen, `AFTERTAKE_DEMO_MARK=<id>` the marker, `AFTERTAKE_DEMO_TIME=<seconds>` the playhead, `AFTERTAKE_DEMO_HEAR=<n>` the fixed version to hear and `AFTERTAKE_DEMO_ARCHIVE=<n>` puts that fixed version away (as 보관 does). With `xcrun simctl launch`, pass each as `SIMCTL_CHILD_<NAME>`.

## Rules

- Never automate the suno.com website. Use only the official MCP/API.
- Suno calls that spend credits (generation, stem separation, downloads) are confirmed with the user every time.
- Song folders are only read. All work happens on the copy in `projects/`.

## License

AfterTake's own code is [MIT](LICENSE). The DMG's app also carries open-source components under their own licences (CPython, Python packages, an LGPL-2.1+ FFmpeg): see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for license boundaries and attribution covering `CTinySoundFont`, `mido`, `python-stretch`, `FFmpeg`, macOS DLS, the bundled Python runtime and on-demand cached AI model weights, and `engine/THIRD_PARTY_PYTHON.md` inside the app for every bundled package.
