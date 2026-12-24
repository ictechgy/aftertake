# AfterTake for Windows

The Windows app is a WinUI 3 (C#) front end on a Rust core. This folder holds the Rust core, its C ABI, the
C# binding layer, and the WinUI 3 desktop project (`AfterTake.csproj`; see "WinUI 3 desktop app" below).

```
windows/
  Cargo.toml          the workspace
  core/               aftertake-core: no UI in it; a Rust library and aftertake_core.dll
    src/model/        the file contract (Models.swift, LinkProtocol.swift), field for field
    src/files/        folders by platform, atomic writes, change detection, cache copies
    src/analysis/     waveform peaks, the spectrogram in texture-sized tiles, its colours
    src/engine/       starting, following and stopping the Python engine
    src/audio/        the player: pcm, render (sample-locked slots), dsp (speed, band, rate), output, transport
    src/beat/         deterministic beat scheduler, procedural voices, fixed mixer, bounce and song export
    src/layout.rs     where the timeline's lanes are and what stretch of the song is in view
    src/app/          the song screen without its drawing (AppModel, AppModel+Easy, ReleaseChecklist):
                      markers, the 15 slots, folds, 쉽게 다듬기, the release checklist, the AI, undo
    src/link/         AfterTake Link: the iPhone app's HTTP/1.1 + event-stream server over Tailscale
                      (AfterTakeLinkServer.swift, AppModel+Link.swift), standard library only
    src/ffi/          the C ABI (core/: the handle and the transport; song.rs: the song screen's commands)
      core/           mod.rs (Core, the command entry), inner.rs (the state behind the lock), events.rs,
                      jobs.rs (engine and app jobs), open.rs, poll.rs, link_host.rs, and commands/
                      (project, transport, analysis, engine, link, retake, beat): one file per group
    include/          aftertake_core.h
    native/           player_stretch.cpp (Signalsmith Stretch, compiled into the library)
    tests/            the contract fixtures, a real engine process, the C ABI, 0 allocations, the licences
  i18n/extra.py       text only the Windows app shows
  WinUI/              the WinUI 3 project (AfterTake.csproj, MainWindow.cs, BeatWorkbenchView.cs, SelfCheck.cs)
    State/            EventPump.cs (the 16 ms tick, one refresh at a time), EngineJobs.cs (the job followed)
    Input/            Shortcuts.cs (the window's keys; a key typed into a text field is never one)
    Views/            TimelineCanvas.cs (Win2D), SidePanel.cs, Ui.cs, IWorkbench.cs, and Dialogs/
                      (RetakeDialog, LinkDialog, StemsDialog, ChecklistDialog, NoticesDialog)
    Core/             NativeCore.cs, AfterTakeCoreClient.cs (+ .Song, .Beat, .Link, .Retake), Strings.cs,
                      TimelineLayout.cs (where the lanes are), TimelineData.cs (what they show)
                      (in git; no WinUI type in them)
    Core.Tests/       a .NET 8 console program that runs Core/*.cs against the built library (no NuGet)
    Strings/, Themes/ThemeResources.xaml, Assets/     generated, not in git
  dist/AfterTake-win-x64/   what scripts/build-win.ps1 makes (not in git): see "Packaging"
```

## Build and test

Any machine with Rust (stable), a C++ compiler (Xcode's clang on a Mac, MSVC on Windows) and Python 3.9+.
A Mac is fine: no test needs Windows or an audio device (the player's tests drive a headless output).

```sh
cargo test   --manifest-path windows/Cargo.toml --locked            # everything below
cargo clippy --manifest-path windows/Cargo.toml --locked --all-targets -- -D warnings
cargo build  --config windows/.cargo/config.toml --manifest-path windows/Cargo.toml --locked --release  # target/release/aftertake_core.dll on Windows
python3 scripts/check-core-exports.py windows/target/release/libaftertake_core.dylib   # or ...\aftertake_core.dll
python3 scripts/export-winui-strings.py --check          # the .resw files from app/Localizable.xcstrings
python3 scripts/export-winui-theme.py --check            # ThemeResources.xaml from Theme.swift
python3 scripts/export-winui-icons.py --check            # AppIcon.ico and the tile PNGs from AppIcon.icns
python3 scripts/bundle-win-engine.py --check-exports     # engine/uv.lock exports for ml-onnx, ml-win, none
python3 scripts/harness.py tier0                         # these generators, the WinUI linter, contract/product, privacy
```

What `cargo test` runs: the unit tests (the Mac app's player tests among them, name for name:
`audio/render_tests.rs`, `audio/player_tests.rs`, `transport_tests.rs`; and the song screen's:
`app/easy_tests.rs` from EasyTests, `app/fold_tests.rs` from TimelineFoldTests, `app/checklist_tests.rs`
from ReleaseChecklistTests, `app/model_state_tests.rs` from ModelStateTests' state, slot, marker and undo
tests, and `app/catalogue_tests.rs`: every text the song screen gives is a key of
`app/Localizable.xcstrings`, Windows-only text is in `i18n/extra.py`), the contract fixtures, a real
engine process, the C ABI walked through its `extern "C"` functions (`tests/ffi_smoke.rs`), the audio
callback path counted for heap allocations (`tests/render_no_alloc.rs`: 0), every crate's licence, and
AfterTake Link: the Mac app's eight `LinkSyncTests` test for test (`tests/link_sync.rs`) and a loopback
HTTP/event-stream client against the server started through the handle (`tests/link_server.rs`: pairing,
the PIN lockout, tokens, revoking, projects, the revision, byte ranges, the `.m4a` copy, the phone's ops).

Without `--check` the three scripts write `windows/WinUI/Strings/<locale>/Resources.resw`,
`windows/WinUI/Strings/strings.manifest.json`, `windows/WinUI/Themes/ThemeResources.xaml` and
`windows/WinUI/Assets/`. Those are not in git: they are made from the Mac app's sources at build time.

To type-check the Windows-only code on a Mac: `rustup target add x86_64-pc-windows-msvc`, then
`cargo check --manifest-path windows/Cargo.toml --locked --target x86_64-pc-windows-msvc --tests`. The C++
part is not compiled for that target on a Mac (no MSVC headers): the build script says so and goes on, which
is enough for `cargo check` and not for a build. The DLL itself is built on Windows.

CI: `.github/workflows/windows-core.yml` (macOS and Windows; `ci.yml` calls it when a change needs it): tier 0, test, clippy, the release library, its
export table against the header, the icon generator. The Windows run uploads `aftertake_core.dll` and
`aftertake_core.h` as the artifact `aftertake-core-win-x64`. A second job (`winui-binding`, windows-latest,
.NET 8) builds the library, writes the strings, and runs `WinUI/Core.Tests` against them (see "Checking
the binding without the UI"). A third (`windows-bundle`) builds the whole bundle and runs it (see
"Packaging").

## The C ABI

`core/include/aftertake_core.h` is the whole surface; `aftertake_core.dll` exports exactly these.

| Function | What it does |
|---|---|
| `aftertake_core_abi_version` | The ABI the library speaks (1). Checked first. |
| `aftertake_core_transport_snapshot_size` | `sizeof(AfterTakeTransportSnapshot)` (96), for the caller to compare with its own struct. |
| `aftertake_core_create` / `_destroy` | A handle: one open project at most, its player, the engine, the events. |
| `aftertake_core_command` | One JSON command, one JSON reply (`{"ok":true,…}` or `{"ok":false,"error":{"code","message"}}`). |
| `aftertake_core_transport_snapshot` | The transport as numbers, for every frame: no JSON, one short lock. |
| `aftertake_core_poll_events` | What happened since the last call: `files_changed`, `engine_progress`, `engine_done`, `playing_changed`, `link_changed`, `mobile_ops_applied`. |
| `aftertake_core_copy_peaks` | Waveform peaks of a slot into the caller's arrays. |
| `aftertake_core_copy_spectrogram_tile` | A spectrogram tile as RGBA or BGRA (`B8G8R8A8`) pixels into the caller's buffer. |
| `aftertake_core_last_error` | Why the last number-returning call on this thread failed. |
| `aftertake_core_free_string` | Gives back a string the library returned. |

The rules: no callbacks (the caller asks and polls), no panic crosses the boundary (it becomes the error
`internal`), strings are UTF-8 and freed by the library, a handle may be used from several threads at once.
The commands are listed in the header; error codes are `CoreError::code()` (`core/src/error.rs`).

The song screen's commands (`AddMark`, `SelectMark`, `Choose`, `PressDigit`, `ToggleTakesFold`,
`EasyAccept`, `Undo`, `ReleaseChecklist`, …, and `GetAppState`) go through the same
`aftertake_core_command`: they are new JSON commands, not new functions, so the ABI is still 1 and the
snapshot still 96 bytes. `GetAppState` is the whole screen as JSON; every text in it is a catalogue key
with its arguments (`{"key":"%lld번 수정본을 읽는 중이에요","args":[3],"ko":"…"}`), which `Strings.Render`
turns into the app's language. The audio a command asks for (a marker's fixes, the 완성본) is read before
it answers; the card renders and 곡 점검 it asks for run in the engine, and their `engine_done` events
carry `"app": "render"` or `"app": "checkup"`. The screen takes in what another process wrote (new fixes,
AI markers) before `files_changed` is returned, and its own writes (marks.json, app.json, session.json)
are no event. A shell showing the song screen sends these commands, not the transport's `Seek` /
`SetSelection` / `SetActive`, which leave the screen's state behind (`SongSeek`, `SongSetSelection`,
`SetActiveSlot` are the screen's).

Local stem separation (로컬 스템 분리) is handled through three commands on the same ABI:
`SeparateLocalStems{mode?,quality?,model?,accept_research_weights?}` runs the engine's `stems-local`,
`RestoreStemsBackup` runs `stems-restore`, and `ImportStems` imports an external lossless WAV folder with
tool and provenance tracking. Only one stem job runs at a time (a second is refused with `invalid_argument`, as
are a mode other than `vocals` / `4stems` / `6stems`, a quality other than `fast` / `precise`, `model` outside
`4stems`, an unknown `model`, and any local split without `accept_research_weights: true` after consent). All
local split modes (`vocals`, `4stems`, `6stems`) require `accept_research_weights: true` once the person agrees
to the per-model weights/dataset notice. The engine picks ONNX Runtime here (`[ml-onnx]`, or DirectML with
`[ml-win]`): `vocals` runs Kim MelBand RoFormer (`dataset_notice`); `4stems` accepts optional `model` =
`subroformer` (48 kHz native, ONNX/DirectML), `scnet` (13 MB fast SCNet Base ONNX), or `hybrid` (Kim vocals +
SCNet-large drums/bass), and refuses `htdemucs` (Mac MLX only); `6stems` is refused on Windows (Mac MLX only).
Split progress arrives as `engine_progress` (`보컬 분리 중… N% (i/n)`, `드럼·베이스 분리 중… N% (i/n)`, or
model-specific progress lines), and completion arrives as `engine_done` with `"app": "stems"` (or
`"stems_restore"`), after which the screen reloads `stems.json` and `melody.json`. `GetAppState`'s `stems`
reports where the stems came from and what can be done: `running` (`split` / `restore` / null), `provider`,
`mode`, `model`, `weights_license`, `license_tier` (`commercial_cleared`, `dataset_notice`,
`author_restricted`, `unverified`), `is_local_split`, `is_research_weights`, `sample_locked`, `quality`,
`can_restore_backup`, and `backup` (the set a local split kept in `stems/.backup`). On the CPU a 16 s song at
48 kHz took about 32 s for the hybrid (Kim ~14 s, SCNet-large ~15 s) with a peak of about 5 GB (Apple
silicon, onnxruntime 1.32, 2026-12-14); expect the Windows numbers to differ.

A change to a signature or to the snapshot's layout raises `ABI_VERSION` (`core/src/ffi/mod.rs`), the
header's `AFTERTAKE_CORE_ABI_VERSION` and `NativeCore.AbiVersion` together. A test in `ffi/mod.rs` reads
the header and `NativeCore.cs` and fails when one of the three says something else.

## AfterTake Link (the iPhone app)

Phone Link is gated in the Windows UI for 0.1.0. Both entry points show a localized coming-soon
notice. The dialog, server, loopback tests and headless `--self-check` remain available for development.

The iPhone companion talks to the desktop app over Tailscale (100.64.0.0/10) through a small HTTP/1.1 +
Server-Sent Events server: the Mac app's `AfterTakeLinkServer.swift`, here `core/src/link/`, with no crate
beyond the standard library (SHA-256 is in `link/crypto.rs`; the random bytes are `BCryptGenRandom` on
Windows, `getentropy` on a Mac; the addresses `GetAdaptersAddresses` / `getifaddrs`). No Bonjour. The
shell drives it with JSON commands on the same handle (the ABI is still 1, the snapshot 96 bytes):

| Command | What it does |
|---|---|
| `StartLink{bind_host?,port?,token_store_path?,cache_dir?,server_name?,pairing_seconds?,keepalive_seconds?,transcoder?}` | Listens (every address, port 48120, any free one when it is taken), opens the pairing window (300 s), answers the status. |
| `GetLinkStatus` | `running`, `port`, `pin`, `pairing_open`, `pairing_seconds_left`, `connected` (phones with the event stream open), `devices`, `tailscale_addresses` / `local_addresses` (`{name, ip}`, Tailscale's adapter first), `tailscale_connected`, `pairing_uri` (`aftertake-link://pair?host=…&port=…&pin=…&name=…`, for the QR code; its host is the Tailscale address, which the iPhone requires) and `pairing_host_is_tailscale`. |
| `RotateLinkPin{pairing_seconds?}` / `OpenLinkPairing{seconds?}` / `CloseLinkPairing` | A new PIN (and the window open again); the window alone. |
| `RevokeLinkDevices{device_id?}` | One phone's pairing ends, or every phone's; every open session ends with it. |
| `StopLink` | Every connection closes. |

Events: `link_changed` (`what`: started, stopped, clients, pin, devices, pairing: read `GetLinkStatus`) and
`mobile_ops_applied` (the phone changed a project: `slug`, `open`, `applied`, `receipts`; for the open one,
read `GetAppState`). `AfterTakeCoreClient` has a method for each command.

What the server keeps, as on the Mac:

- **Pairing.** Only `GET /api/v1/info` and `POST /api/v1/pair` need no token. The PIN (6 digits, from the
  system's random numbers) pairs while the window is open; 5 wrong ones from one address or 10 in all within
  60 s are answered 429, and after 5 in a row the PIN changes; a pairing that works changes it too. The token
  is 32 random bytes; only its SHA-256 is kept, in `%APPDATA%\AfterTake\link.json` (`token_store_path` in
  tests), and a token is compared in constant time.
- **Sessions.** Every other route wants `Authorization: Bearer <token>` (not a query parameter), checked
  against the session it was read in: `StopLink` and every revoke end the session, and the open event
  streams close at once.
- **Limits.** A request has 10 s to arrive whole (head 32 KiB, body 2 MiB); 32 requests at once and 8 from
  one address, then 503; a `Host` header must be this machine, the LAN or a tailnet (DNS rebinding); a POST
  must be `application/json`.
- **Routes.** `GET /api/v1/events` (`text/event-stream; charset=utf-8`: `hello`, then `changed` with the
  project, coalesced over 250 ms, and `: keepalive` every 20 s); `GET /api/v1/projects`;
  `GET /api/v1/projects/<slug>/state` (also `/manifest`: the revision is made of the files' real stamps,
  path, size and mtime, so a fix made again under the same name is a new revision);
  `GET /api/v1/projects/<slug>/assets/<asset_id>` (also `/audio/<asset_id>`: `original`, `master`,
  `cand:<id>`, `codec:<preset>`, looked up in the project's own files and kept inside its folder; byte
  ranges with 206 and 416, `ETag` / `If-None-Match` / `If-Range`; `?format=alac` or `aac` serves an `.m4a`
  made once into the user cache folder by FFmpeg, the one beside the app or the engine's, or afconvert on
  a Mac, and the original when there is none); `POST /api/v1/projects/<slug>/ops`.
- **The phone's changes.** For the project open in the app they go through the song screen (its undo, its
  writes); for the others into their files. `.mobile_receipts.json` answers an op sent twice `duplicate`.
  A `marks.json` that is there and does not read refuses the batch and is never written over.
  `trigger_master` on the open project makes the 완성본 at the next `poll_events` (`engine_done` with
  `"app": "master"`).

The iPhone app asks for `/state` and `/assets/<id>?format=alac`; `/manifest` and `/audio/<id>` are the same
routes under the names the Windows plan used.

## Packaging

`scripts/build-win.ps1` (Windows PowerShell 5.1 or PowerShell 7, in a "Developer PowerShell for VS 2022")
produces a portable x64 folder at `windows\dist\AfterTake-win-x64\`:

```
AfterTake-win-x64\
  AfterTake.exe ...           dotnet publish of WinUI\AfterTake.csproj
  aftertake_core.dll          the core
  Strings\  Themes\ThemeResources.xaml  Assets\        the generated WinUI resources
  engine\python\python.exe    a relocatable CPython 3.12 (python-build-standalone), no pyvenv.cfg
  engine\python\Lib\site-packages\       engine/uv.lock's pins and aftertake-engine, not editable,
      aftertake_engine\_native\prebuilt\win32-amd64\aftertake_stretch-<abi>-<digest>.dll (+ .sha256)
  engine\ffmpeg.exe           the only ffmpeg in the bundle
  engine\licenses\ffmpeg\     FFmpeg and Xiph notices, BUILDINFO.json
  engine\THIRD_PARTY_PYTHON.md  runtime and installed wheel licences
  engine\uv.exe               with -IncludeUv
  aftertake-engine.cmd        the engine's CLI:  "%~dp0engine\python\python.exe" -m aftertake_engine.cli %*
  aftertake-mcp.cmd           the stdio MCP server: ... -m aftertake_engine.cli mcp %*
  LICENSE  THIRD_PARTY_NOTICES.md
  bundle-manifest.json        version, target, ML extra, Python, and SHA-256 + size of the files that matter
```

```powershell
scripts\build-win.ps1 -Zip -Installer -FfmpegPath build\ffmpeg-lgpl-win-x64\bin\ffmpeg.exe
scripts\build-win.ps1 -MlExtra ml-win         # DirectML instead of the CPU ONNX Runtime; none: no AI extra
scripts\build-win.ps1 -FfmpegPath C:\ffmpeg-lgpl\bin\ffmpeg.exe -IncludeUv
scripts\build-win.ps1 -DryRun -Zip -Installer # the commands, nothing run
```

Its steps: the three generators; `cargo test` and `cargo build` with `check-core-exports.py`; the native
stretch library (`python -m aftertake_engine._stretch_native`, MSVC; or `-StretchPrebuilt`, or `-SkipStretch`
to ship without formant preservation); `scripts/bundle-win-engine.py --out`; the core and the resources
copied in, and `dotnet publish` when `WinUI\AfterTake.csproj` exists (`-SkipWinUI` leaves it out); the
manifest refreshed, `--verify` and `--run-smoke`; with `-Zip` the zip (written to a temp name, then moved)
and its `.sha256` (`<hex>  AfterTake-win-x64.zip`); with `-Installer` the Inno Setup 6 installer
(`windows\installer\AfterTake.iss` -> `AfterTake-<version>-win-x64-setup.exe` + `.sha256`, embedding a
Microsoft-signed `vc_redist.x64.exe` when found or `-RequireVcRedist` is set, installing silently on
clean PCs that lack `msvcp140*.dll`). `scripts/make-win-update-manifest.py` generates and verifies
`windows-update.json` for in-app update checks. `-SignToolCommand scripts\sign-win.ps1 -RequireSigned`
signs the owned binaries (`AfterTake.exe`, `aftertake_core.dll`, `aftertake_stretch-*.dll`,
`engine\ffmpeg.exe`), refreshes stretch `.sha256` sidecars and `bundle-manifest.json` (verifying FFmpeg's
masked PE content hash against `BUILDINFO.json`), signs the Inno Setup installer and uninstaller via
`ISCC.exe /Saftertake=...` (`SignedUninstaller=yes`), and verifies every signature and RFC 3161 timestamp
with `scripts/sign-win.ps1 -VerifyOnly`. `-PackageOnly` with `-RequireSignedPayload` packages binaries
already signed externally (used by the two-stage SignPath Foundation pipeline in
`.github/workflows/windows-release.yml`). See [`windows/SIGNING.md`](SIGNING.md) for SignPath Foundation,
Azure Artifact Signing, and `signtool.exe` setup. `-SkipCore`, `-SkipEngine` and `-SkipTests` leave a
step out.

**The icon.** `scripts/export-winui-icons.py` reads `app/Resources/AppIcon.icns` with the standard library
only (no Pillow, no Xcode) and writes `WinUI\Assets\`: `AppIcon.ico` (16, 24, 32, 48, 64, 128 and 256 px,
each a PNG) and the WinUI template's tiles (`StoreLogo`, `Square44x44Logo` with its scale-200 and
targetsize-24/48 unplated forms, `Square150x150Logo`, `LockScreenLogo`, `Wide310x150Logo` and
`SplashScreen` at scale-200). A size the .icns has is taken as it is; 24 px is made from the 32 px drawing
(five bars, as make-icon.swift draws 16 and 32) and 48 px and up from a seven-bar one at least twice the size,
averaged with premultiplied alpha so the plate's edge never darkens.

**The engine.** `scripts/bundle-win-engine.py --out DIR` installs `uv export --frozen --no-dev --no-editable
--no-emit-project [--extra …]` with `uv pip install --target …\site-packages --python-platform
x86_64-pc-windows-msvc --only-binary :all: --require-hashes`, then the engine itself (`--no-editable`, from
its git-tracked sources), so it works on a Mac too: only `--run-smoke` needs Windows. Installed, not
editable, the engine keeps projects in `%USERPROFILE%\AfterTake\Projects`. uv's `x86_64-pc-windows-msvc`
target calls the machine `x86_64` where CPython on Windows says `AMD64`, the value the lock's markers use
(onnxruntime-directml and its protobuf, sympy, flatbuffers): so the script decides the markers for Windows
x64 CPython itself, hands uv the pins without markers, and fails when a pin it kept was not installed.

**Runtime and FFmpeg.** Cargo looks for configuration from the working directory. From the repo root,
use `--config windows/.cargo/config.toml` as the build script and CI do. On MSVC x64 this enables
`+crt-static` for the Rust DLL and the C++ player. The separate stretch DLL uses `/MT`.

In an MSYS2 MINGW64 shell, install the packages listed in `.github/workflows/windows-core.yml` and run
`bash scripts/build-lgpl-ffmpeg-win.sh` before building the ZIP. It verifies the macOS source pins for
FFmpeg 8.1.4, libogg 1.3.6, libvorbis 1.3.7 and opus 1.5.2 and builds a static LGPL-2.1+ audio executable.
`--verify-only` repeats the x64, system DLL, configuration, path, codec, filter and round-trip checks.
The default output is `build/ffmpeg-lgpl-win-x64`. Keep its notices and build record beside `bin`.

`-Zip` implies `-RequireCustomFfmpeg` and rejects `-SkipCore`, `-SkipWinUI` and `-SkipEngine`.
Only `-DevZip` explicitly opts out for local development. The release bundler removes imageio-ffmpeg’s
executable. Both build and verify check the actual FFmpeg licence and build record and require Python
licences for the installed packages. The bundled Python ignores external binary overrides unless the
developer explicitly sets `AFTERTAKE_ALLOW_EXTERNAL_BINARIES=1`.

**Checks.** `bundle-win-engine.py --verify DIR` fails on: a missing file, a `pyvenv.cfg` anywhere, a second
ffmpeg, a file whose SHA-256 or size is not the manifest's (or a key file the manifest does not name), a
launcher that is not CRLF or does not set `PYTHONUTF8`, `PYTHONIOENCODING`, `PYTHONUNBUFFERED` and quote
`"%~dp0…"`, the notices missing, a stretch library whose name is not the bundled engine's
`aftertake_stretch-<abi>-<digest>.dll` or whose `.sha256` does not match. `--run-smoke` then runs the bundle's
`python.exe` with `PYTHONPATH` cleared and `USERPROFILE` a fresh folder with Hangul in its name: the engine
comes from the bundle, `projects_root()` is `%USERPROFILE%\AfterTake\Projects`, `ffmpeg()` is
`engine\ffmpeg.exe` with aac, alac, libopus and libvorbis, the MCP server imports, `cli --help` and both
launchers exit 0, and with no compiler the prebuilt stretch library shifts a stereo sine with
`{"backend": "native", "formant": "ok"}`. `--refresh-manifest DIR` hashes again after the core and the
resources went in; `--check-exports` exports the lock for the three extras and writes nothing.

**CI.** The `windows-bundle` job parses the build and QA scripts in PowerShell 7 and Windows PowerShell 5.1,
ensures Inno Setup 6 is available, builds or restores the cached LGPL executable and reruns its gate. It builds
the full Release ZIP and installer with `-MlExtra ml-onnx -FfmpegPath build/ffmpeg-lgpl-win-x64/bin/ffmpeg.exe
-RequireCustomFfmpeg -RequireVcRedist -SkipTests -Zip -Installer`, generates and verifies
`windows-update.json`, then runs `bundle-win-engine.py --verify windows/dist/AfterTake-win-x64
--require-custom-ffmpeg --run-smoke`. Smoke checks include ebur128 and launchers with a polluted Python
environment. `dumpbin /dependents` checks the core, stretch and FFmpeg for dynamic compiler runtimes and
reports ONNX Runtime dependencies. CI extracts the ZIP into a fresh path containing Hangul and spaces, runs
`AfterTake.exe --self-check` and `--ui-smoke` there, runs a silent update while `Local\AfterTakeRunning` is held (Setup has
to stop, install nothing and reopen the app with `--update-failed`), silently installs and uninstalls the setup EXE into a
Hangul path (verifying user projects stay intact), and uploads the installer, ZIP, checksums, `bundle-manifest.json`
and `windows-update.json` as `aftertake-bundle-win-x64`.

## WinUI 3 desktop app

`WinUI/AfterTake.csproj` is the x64, unpackaged, self-contained .NET 8 WinUI 3 app. It references
`Microsoft.WindowsAppSDK` 1.6.250205002, `Microsoft.Windows.SDK.BuildTools` 10.0.26100.1742 and
`Microsoft.Graphics.Win2D` 1.3.2. All three are Microsoft packages. The project excludes `Core.Tests/**`
from app compilation and copies `aftertake_core.dll`, locale `.resw` files, `strings.manifest.json`, the
theme dictionary and icon assets beside the executable. `global.json` pins .NET 8 (8.0.100, rollForward latestMinor) because the .NET 10
SDK does not include the PRI task layout expected by the WinUI 3 targets in this environment.

Generate resources before a direct project build (the packaging script runs these steps for you):

```powershell
python scripts\export-winui-strings.py
python scripts\export-winui-theme.py
python scripts\export-winui-icons.py
dotnet build windows\WinUI\AfterTake.csproj -c Release -p:Platform=x64
dotnet publish windows\WinUI\AfterTake.csproj -c Release -r win-x64 -p:Platform=x64 -o windows\dist\AfterTake-win-x64
```

`build-win.ps1` adds the Python engine under `engine\`, the Rust core DLL, generated resources, and the
self-contained app to `windows\dist\AfterTake-win-x64`; `-Zip` also writes a zip and SHA-256 file.
`AfterTake.exe --self-check` validates localization, core commands and media processing using a synthetic
WAV project in the system temporary folder, then removes it.

`AfterTake.exe --ui-smoke [--ui-smoke-out FILE]` shows the real window and walks through it on made-up songs
(`UiSmoke.cs`): library, songs, a beat and back several times, playback, the retake dialog, both themes against
`Theme.swift`'s colours, and the four languages. It is in the release build and runs only when
`AFTERTAKE_TEST_UI_SMOKE=1` is set as well and `AFTERTAKE_PROJECTS`, `AFTERTAKE_PREFERENCES` and
`AFTERTAKE_CRASH_LOG` are in one new folder under the temporary folder, so it cannot open a user's own.
`python scripts/harness.py ui-smoke --exe AfterTake.exe` makes that folder, runs it and reads the result:

| exit | meaning |
|---|---|
| 0 | `win.gui=PASS`: every check passed, nothing was thrown, the crash log is empty |
| 1 | `win.gui=FAIL`: the app failed, or the run was refused or timed out |
| 2 | `win.gui=BLOCKED_ENV`: this machine cannot show even an empty window. Not a pass |

`harness.py ui-smoke` itself exits 0 for a run that could not be tested and says so in a warning; `--require-pass`
makes that 3, and only a pass is 0. `windows-release.yml` gives it to every smoke, so a window nobody saw is not
released. On a push the build stays green after `win.gui=BLOCKED_ENV`, and `completion` does not: it wants the word
PASS, or the owner's answer to `win-live-qa`. With `--commit` the bundle's manifest has to name that commit and
`git_dirty: false`, and `AfterTake.dll` and `aftertake_core.dll` have to be the files the result is of.

`scripts/qa-win-live.ps1` is the same on the owner's PC, with a mouse, a microphone and the GPU. `-RequireFullPass`
ends with 3 when something was skipped (PARTIAL or SKIPPED). `harness.py ack win-live-qa --note "..." --file
qa-result.json` takes only a result that passed, of a bundle made from a commit with nothing changed beside it.

In a smoke run (`AFTERTAKE_STRICT_XAML=1`) an exception nobody caught ends the app; for a user it is logged and
the app goes on. `AFTERTAKE_AUDIO_OUTPUT=headless_clocked` plays into nothing on a machine without a sound device.
`scripts/lint-winui-xaml-safety.py` finds the four mistakes behind these checks in the source, before a build
(W01 to W04, explained at its top). `scripts/qa-win-live.ps1` is the longer pass on a real PC with a GPU: its own
folder for everything the app keeps, temporary files included, a non-zero exit for a crash log line, a failed row
or a step that never reported, and `qa-result.json`. A `DIRECTML_BENCH` row passes only when `stems.json` says
every session stayed on DirectML (`execution_provider`, `cpu_fallback`) and `nvidia-smi` answers; a `CPU_BENCH` row
(SCNet) proves nothing about the GPU. A computer without a microphone skips the recording: `PARTIAL`, not `PASS`.

The Song Workbench checks `missing_chosen_marks` and `stale_chosen_marks` before saving. Missing files
stop mastering and export. Stale renders require consent for that job (`allow_stale` defaults to false).
`StartMaster` with `export_folder` uses the same guards and invokes `export-master`. The checklist has
no audio comparison action. Its optional `similar_matches` value counts passages.

The Beat Workbench shows a beta notice once per session. The Beat Workbench supports typed
beat projects, deterministic drum patterns, keys and bass, instrument and MIDI notes, mixer controls,
WAV bounce and sample-locked export to a Song project. Windows keeps unknown Mac fields when it edits a
Beat document. A warning identifies audio clips and Audio Unit instruments or inserts. The core blocks
WAV bounce and Song export until the project can be rendered completely.

## Rules the core keeps

- **It reads what the Mac app reads and refuses what it refuses.** A field required in `Models.swift` is
  required here; a number the Mac reads leniently (`3.0` for 3) is read so here.
- **Nothing unknown is lost.** Every object keeps the fields this build has no name for and writes them
  back, so a project can go Mac → Windows → Mac.
- **A newer file is not written over.** A file whose `schema_version` is above this build's is refused with
  `UnsupportedSchemaVersion`.
- **The app never holds a file the engine owns.** On Windows an open or mapped file cannot be replaced, so
  the app maps a copy in the project's `.cache/` (`files::cache`), never the engine's `.f32` or `.wav`.
- **A stopped command leaves nothing running.** The engine is started suspended, put in a Job Object (a
  process group elsewhere) and only then let run, and the whole tree is stopped.
- **Switching what is heard never moves the song.** Every slot is read at the same frame (`audio::render`),
  with the Mac player's fades; its tests are the Mac's.
- **The audio callback does not allocate.** `tests/render_no_alloc.rs` counts.
- **No words.** The core says which catalogue key and arguments to show (`model::text`); the UI looks them
  up in its `.resw` (`Strings.T`).
- **No UI toolkit, permissive licences only** (`tests/licenses.rs`; the list is in THIRD_PARTY_NOTICES.md).

## Remaining before public Windows release

The Inno Setup installer (with Microsoft-signed `vc_redist.x64.exe` bundling), daily HTTPS update check
(`windows-update.json` + quiet bottom-right reminder badge), and provider-agnostic Authenticode signing
tooling (`scripts/sign-win.ps1`, `.github/workflows/windows-release.yml`, [`SIGNING.md`](SIGNING.md)) are
in place. Before activating the public download link on `justd2veloper.com`: verify live WASAPI playback
and microphone capture on a PC with active audio devices, complete enrollment with a signing provider
(SignPath Foundation, Azure Artifact Signing for registered entities, or a CA certificate via
`signtool.exe`), run `windows-release.yml`, and publish the signed release assets + `windows-update.json`.
