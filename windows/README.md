# AfterTake for Windows

The Windows app is a WinUI 3 (C#) front end on a Rust core. This folder holds the core, its C ABI, and the
C# layer that calls it; the WinUI project itself (windows, pages, XAML) is made on the Windows PC as
described under "Starting the WinUI 3 app" below.

```
windows/
  Cargo.toml          the workspace
  core/               aftertake-core: no UI in it; a Rust library and aftertake_core.dll
    src/model/        the file contract (Models.swift, LinkProtocol.swift), field for field
    src/files/        folders by platform, atomic writes, change detection, cache copies
    src/analysis/     waveform peaks, the spectrogram in texture-sized tiles, its colours
    src/engine/       starting, following and stopping the Python engine
    src/audio/        the player: pcm, render (sample-locked slots), dsp (speed, band, rate), output, transport
    src/layout.rs     where the timeline's lanes are and what stretch of the song is in view
    src/app/          the song screen without its drawing (AppModel, AppModel+Easy, ReleaseChecklist):
                      markers, the 15 slots, folds, 쉽게 다듬기, the release checklist, the AI, undo
    src/link/         AfterTake Link: the iPhone app's HTTP/1.1 + event-stream server over Tailscale
                      (AfterTakeLinkServer.swift, AppModel+Link.swift), standard library only
    src/ffi/          the C ABI (core.rs: the handle and the transport; song.rs: the song screen's commands)
    include/          aftertake_core.h
    native/           player_stretch.cpp (Signalsmith Stretch, compiled into the library)
    tests/            the contract fixtures, a real engine process, the C ABI, 0 allocations, the licences
  i18n/extra.py       text only the Windows app shows
  WinUI/              the WinUI 3 project
    Core/             NativeCore.cs, AfterTakeCoreClient.cs, Strings.cs (in git; no WinUI type in them)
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
cargo build  --manifest-path windows/Cargo.toml --locked --release  # target/release/aftertake_core.dll on Windows
python3 scripts/check-core-exports.py windows/target/release/libaftertake_core.dylib   # or ...\aftertake_core.dll
python3 scripts/export-winui-strings.py --check          # the .resw files from app/Localizable.xcstrings
python3 scripts/export-winui-theme.py --check            # ThemeResources.xaml from Theme.swift
python3 scripts/export-winui-icons.py --check            # AppIcon.ico and the tile PNGs from AppIcon.icns
python3 scripts/bundle-win-engine.py --check-exports     # engine/uv.lock exports for ml-onnx, ml-win, none
```

What `cargo test` runs: the unit tests (the Mac app's player tests among them, name for name:
`audio/render_tests.rs`, `audio/player_tests.rs`, `transport_tests.rs`; and the song screen's:
`app/easy_tests.rs` from EasyTests, `app/fold_tests.rs` from TimelineFoldTests, `app/checklist_tests.rs`
from ReleaseChecklistTests, `app/model_state_tests.rs` from ModelStateTests' state, slot, marker and undo
tests, and `app/catalogue_tests.rs`: every text the song screen gives is a key of
`app/Localizable.xcstrings`, the one Windows-only text is in `i18n/extra.py`), the contract fixtures, a real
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

CI: `.github/workflows/windows-core.yml` (macOS and Windows): test, clippy, the release library, its
export table against the header, the three generators. The Windows run uploads `aftertake_core.dll` and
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

Local stem separation (로컬 스템 분리) is two more of these commands, with no new function either:
`SeparateLocalStems{mode?,quality?,accept_research_weights?}` runs the engine's `stems-local` and
`RestoreStemsBackup` its `stems-restore`, one stem job at a time (a second is refused with
`invalid_argument`, as are a mode other than `vocals` / `4stems` / `6stems`, a quality other than `fast` /
`precise`, and 4 or 6 stems without `accept_research_weights: true`). The engine picks ONNX Runtime here
(`[ml-onnx]`, or DirectML with `[ml-win]`): `vocals` is Kim MelBand RoFormer (MIT weights, the default),
`4stems` the hybrid (Kim's vocals, then SCNet-large's drums and bass from the rest; SCNet-large was trained on
MUSDB18-HQ, so the shell shows the research-weights notice first and passes `accept_research_weights` once the
person agrees), and `6stems` is refused (MLX on a Mac only). The split's lines come as `engine_progress`
(`보컬 분리 중… N% (i/n)` up to 50 %, then `드럼·베이스 분리 중… N% (i/n)`), its end as `engine_done` with
`"app": "stems"` (or `"stems_restore"`), after which the screen has read stems.json and melody.json again.
`GetAppState`'s `stems` says where the stems came from and what can be done: `running` (`split` /
`restore` / null), `provider`, `mode`, `model`, `weights_license`, `is_local_split`,
`is_research_weights`, `sample_locked`, `quality`, `can_restore_backup`, and `backup` (the set a local
split kept in `stems/.backup`). On the CPU a 16 s song at 48 kHz took about 32 s for the hybrid (Kim ~14 s,
SCNet-large ~15 s) with a peak of about 5 GB (Apple silicon, onnxruntime 1.32, 2026-12-14); expect the
Windows numbers to differ.

A change to a signature or to the snapshot's layout raises `ABI_VERSION` (`core/src/ffi/mod.rs`), the
header's `AFTERTAKE_CORE_ABI_VERSION` and `NativeCore.AbiVersion` together. A test in `ffi/mod.rs` reads
the header and `NativeCore.cs` and fails when one of the three says something else.

## AfterTake Link (the iPhone app)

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
makes one folder that runs on a PC with nothing installed, `windows\dist\AfterTake-win-x64\`:

```
AfterTake-win-x64\
  AfterTake.exe ...           dotnet publish of WinUI\AfterTake.csproj, once that project is in git
  aftertake_core.dll          the core
  Strings\  Themes\ThemeResources.xaml  Assets\        the generated WinUI resources
  engine\python\python.exe    a relocatable CPython 3.12 (python-build-standalone), no pyvenv.cfg
  engine\python\Lib\site-packages\       engine/uv.lock's pins and aftertake-engine, not editable,
      aftertake_engine\_native\prebuilt\win32-amd64\aftertake_stretch-<abi>-<digest>.dll (+ .sha256)
  engine\ffmpeg.exe           the only ffmpeg in the bundle
  engine\uv.exe               with -IncludeUv
  aftertake-engine.cmd        the engine's CLI:  "%~dp0engine\python\python.exe" -m aftertake_engine.cli %*
  aftertake-mcp.cmd           the stdio MCP server: ... -m aftertake_engine.cli mcp %*
  LICENSE  THIRD_PARTY_NOTICES.md
  bundle-manifest.json        version, target, ML extra, Python, and SHA-256 + size of the files that matter
```

```powershell
scripts\build-win.ps1 -Zip                    # + AfterTake-win-x64.zip and .zip.sha256 beside the folder
scripts\build-win.ps1 -MlExtra ml-win         # DirectML instead of the CPU ONNX Runtime; none: no AI extra
scripts\build-win.ps1 -FfmpegPath C:\ffmpeg-lgpl\bin\ffmpeg.exe -IncludeUv
scripts\build-win.ps1 -DryRun                 # the commands, nothing run
```

Its steps: the three generators; `cargo test` and `cargo build` with `check-core-exports.py`; the native
stretch library (`python -m aftertake_engine._stretch_native`, MSVC; or `-StretchPrebuilt`, or `-SkipStretch`
to ship without formant preservation); `scripts/bundle-win-engine.py --out`; the core and the resources
copied in, and `dotnet publish` when `WinUI\AfterTake.csproj` exists (`-SkipWinUI` leaves it out); the
manifest refreshed, `--verify` and `--run-smoke`; with `-Zip` the zip (written to a temp name, then moved)
and its `.sha256` (`<hex>  AfterTake-win-x64.zip`). `-SkipCore`, `-SkipEngine` and `-SkipTests` (no cargo
test, no smoke test) leave a step out.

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

**One ffmpeg.** imageio-ffmpeg's binary is moved (not copied) to `engine\ffmpeg.exe`, or `--ffmpeg` (a
pinned LGPL build) is copied there and imageio-ffmpeg's deleted. The core finds it beside the app
(`find_ffmpeg_from`: `<exe dir>\engine\ffmpeg.exe`), the engine beside its Python (`project.ffmpeg()`:
`IMAGEIO_FFMPEG_EXE`, `AFTERTAKE_FFMPEG`, then `<python.exe>\..\..\ffmpeg.exe`, then imageio-ffmpeg's, then
PATH; a development `.venv` has nothing there, so it is unchanged).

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

CI: the `windows-bundle` job in `windows-core.yml` parses `build-win.ps1` in PowerShell 7 and Windows
PowerShell 5.1 (and dry-runs it in 5.1), runs `build-win.ps1 -Configuration Release -MlExtra ml-onnx
-SkipWinUI -SkipTests -Zip`, then `bundle-win-engine.py --verify windows/dist/AfterTake-win-x64
--run-smoke`, and uploads the zip, its `.sha256` and `bundle-manifest.json` as `aftertake-bundle-win-x64`.
`engine/tests/test_win_packaging.py` tests both scripts on any system (a made-up Python folder for the bundle).

Not yet: an installer (MSIX or setup.exe) and signing; `AfterTake.exe` itself until the WinUI project is in
git.

## Starting the WinUI 3 app (on the Windows PC, "God Desktop")

Nothing below has been run yet: the C# files were written on a Mac without a .NET SDK. The first build on
the PC is where they are compiled for the first time.

### 1. Tools

- Visual Studio 2022 (17.10 or later) with the workloads **.NET desktop development**, **WinUI application
  development** (the Windows App SDK C# templates; older installers call it "Windows application
  development") and **Desktop development with C++** (MSVC and the Windows SDK: Rust links with them, and
  the core's C++ part is compiled with them).
- .NET 8 SDK or later (`dotnet --version`).
- Rust: `rustup default stable-x86_64-pc-windows-msvc`.
- Python 3.9+ and `uv` (the engine, and the two generators).
- `git config --global core.longpaths true` before cloning.

### 2. The core and the generated resources

In the repository's root, in a "Developer PowerShell for VS 2022":

```powershell
cargo test  --manifest-path windows\Cargo.toml --locked
cargo build --manifest-path windows\Cargo.toml --locked --release
python scripts\check-core-exports.py windows\target\release\aftertake_core.dll
python scripts\export-winui-strings.py      # windows\WinUI\Strings\<locale>\Resources.resw + strings.manifest.json
python scripts\export-winui-theme.py        # windows\WinUI\Themes\ThemeResources.xaml
python scripts\export-winui-icons.py        # windows\WinUI\Assets\ (AppIcon.ico and the tile PNGs)
uv sync --project engine                    # the engine, for a development run
```

### 3. The project

In Visual Studio: **Create a new project → C# → WinUI → Blank App, Packaged (WinUI 3 in Desktop)**, named
`AfterTake`, with **Location** `windows\` and **Place solution and project in the same directory** checked,
then move the created files into `windows\WinUI\` (or create it elsewhere and copy `AfterTake.csproj`,
`App.xaml*`, `MainWindow.xaml*`, `Package.appxmanifest`, `app.manifest`, `Properties\` there). Leave the
template's `Assets\` behind: `export-winui-icons.py` writes `windows\WinUI\Assets\` with the same file
names, made from the Mac app's icon.
What matters is that `AfterTake.csproj` ends up beside `Core\`: an SDK-style project compiles every `.cs`
under its folder, so `Core\*.cs` is in without being listed, and `Strings\<locale>\Resources.resw` is
picked up as the app's resources the same way.

Then in `AfterTake.csproj`:

```xml
<PropertyGroup>
  <TargetFramework>net8.0-windows10.0.19041.0</TargetFramework>
  <Platforms>x64</Platforms>
  <RuntimeIdentifiers>win-x64</RuntimeIdentifiers>
  <Nullable>enable</Nullable>
  <!-- NativeCore.cs and AfterTakeCoreClient.cs use pointers (LibraryImport, fixed) -->
  <AllowUnsafeBlocks>true</AllowUnsafeBlocks>
  <DefaultLanguage>ko-KR</DefaultLanguage>
  <!-- made by scripts/export-winui-icons.py -->
  <ApplicationIcon>Assets\AppIcon.ico</ApplicationIcon>
</PropertyGroup>

<ItemGroup>
  <!-- the spectrogram and the waveform are drawn with Win2D (CanvasBitmap from BGRA tiles) -->
  <PackageReference Include="Microsoft.Graphics.Win2D" Version="1.*" />
</ItemGroup>

<ItemGroup>
  <!-- the core, copied beside AfterTake.exe: [LibraryImport("aftertake_core")] finds it there -->
  <Content Include="..\target\release\aftertake_core.dll" Link="aftertake_core.dll">
    <CopyToOutputDirectory>PreserveNewest</CopyToOutputDirectory>
  </Content>
  <Content Include="Strings\strings.manifest.json">
    <CopyToOutputDirectory>PreserveNewest</CopyToOutputDirectory>
  </Content>
</ItemGroup>
```

(Keep the `Microsoft.WindowsAppSDK` and `Microsoft.Windows.SDK.BuildTools` references the template wrote.)
Build for **x64** only: the DLL is x64.

In `App.xaml`, merge the generated colours after `XamlControlsResources`:

```xml
<ResourceDictionary.MergedDictionaries>
  <XamlControlsResources xmlns="using:Microsoft.UI.Xaml.Controls" />
  <ResourceDictionary Source="ms-appx:///Themes/ThemeResources.xaml" />
</ResourceDictionary.MergedDictionaries>
```

and use them as `{ThemeResource AfterTakeCanvasBrush}`.

### 4. Wiring `Core\` to `aftertake_core.dll`

`App.xaml.cs`, once at startup:

```csharp
using AfterTake.Core;

var loader = new Microsoft.Windows.ApplicationModel.Resources.ResourceLoader();
Strings.Use(loader.GetString);                              // Strings.T("완성본이 아직 없어요")
#if DEBUG
Strings.LoadManifest(Path.Combine(AppContext.BaseDirectory, "Strings", "strings.manifest.json"));
#endif

// checks the DLL's ABI version and the snapshot struct's size and offsets, then makes the handle
Core = new AfterTakeCoreClient(new { output = "device", lang = "ko" });
```

Commands (JSON in, JSON out; a refusal is a `CoreException` with a stable `Code`):

```csharp
await Core.CommandAsync(new { type = "OpenProject", dir = projectFolder });      // decodes: off the UI thread
await Core.CommandAsync(new { type = "LoadAudioSlot", slot = 1, path = "candidates/c1.wav" });
Core.Command(new { type = "Play" });
Core.Command(new { type = "SetActive", slot = 1, difference = false });
Core.Command(new { type = "SetLoop", range = new[] { 12.0, 15.5 } });
var job = Core.Command(new { type = "RunEngine", args = new[] { "checkup", slug } })["job"]!.GetValue<long>();
```

The transport and the events, on the UI thread, every frame (`CompositionTarget.Rendering`, or a
`DispatcherQueueTimer` at 16 ms). The core never calls back:

```csharp
if (Core.TrySnapshot(out var now))            // a 96-byte struct: no JSON, no allocation
{
    playhead.Time = now.Time;
    meter.Set(now.LevelL, now.LevelR);
    playButton.IsChecked = now.IsPlaying;
}
foreach (var e in Core.PollEvents())           // files_changed, engine_progress, engine_done, playing_changed
{
    Handle(e);
}
```

The song screen (AfterTakeCoreClient has a method per command):

```csharp
JsonObject state = await Core.GetAppStateAsync();               // draw from this
string? id = Core.MarkRange(12.0, 12.4);                         // 쉽게 다듬기: a stretch dragged
await Core.SelectMarkAsync(id);                                  // reads its fixes: off the UI thread
Core.PressDigit(1);                                              // its fix 1
Core.ToggleAB();                                                 // ` : the original
Core.Choose(candidate: "c1", mark: id);
Core.Undo();
status.Text = Strings.Render(state["status"]);                  // "3번 수정본을 읽는 중이에요" in the app's language
```

After `files_changed` or `engine_done`, read `GetAppState` again.

The waveform and the spectrogram:

```csharp
Core.Command(new { type = "ComputePeaks", slot = 0 });
int blocks = Core.CopyPeaks(slot: 0, first: 0, min, max);          // Span<float>

Core.Command(new { type = "ComputeSpectrogram", slot = 0 });       // long: use CommandAsync in the app
using var tile = Core.CopySpectrogramTile(slot: 0, tile: 0, dark: ActualTheme == ElementTheme.Dark);
var bitmap = CanvasBitmap.CreateFromBytes(device, tile.Buffer.AsSpan(0, tile.ByteCount).ToArray(),
    tile.Width, tile.Height, DirectXPixelFormat.B8G8R8A8UIntNormalized);
```

A tile is at most 16 384 columns wide (the texture limit), so a long song is several bitmaps side by side.

For a development run the engine is found beside the repository (`uv run --project engine …`); a packaged
app looks for a bundled Python beside `AfterTake.exe` (`EngineCommand::locate`: `engine\python\python.exe`,
which `scripts/build-win.ps1` puts there; see "Packaging"). To point at another
engine, pass `engine_program` and `engine_args` in the configuration.

### 5. Checking the binding without the UI

`AfterTakeCoreClient` with `new { output = "headless" }` needs no audio device: `Pump` pulls audio through
the player as a device would. `WinUI\Core.Tests` is that program: a .NET 8 console project (no NuGet) that
compiles `Core\NativeCore.cs`, `AfterTakeCoreClient.cs` and `Strings.cs` and checks, against the built
library: `NativeCore.CheckLayout()`; the strings in ko-KR, en-US, ja-JP and zh-Hans (`Strings.LoadManifest`,
`Strings.T` formatting, `Strings.Render`); and a made-up song in a temp folder: `OpenProject`,
`LoadAudioSlot(0)`, `ComputePeaks` + `CopyPeaks`, `ComputeSpectrogram` + `CopySpectrogramTile` (BGRA pixels),
`Play` / `Pump` / `TrySnapshot`, `MarkRange` / `GetAppState` / `ToggleTakesFold` / `ReleaseChecklist` /
`Undo`, the stems state and the refusals of `SeparateLocalStems` / `RestoreStemsBackup` (none starts the
engine), `PollEvents`, `Dispose`; and AfterTake Link on the loopback: `StartLink` (port 0, a temp token
file) → `GetLinkStatus` → `/api/v1/info` and a pairing over HTTP → `RotateLinkPin` → `RevokeLinkDevices` →
`StopLink`. Its project file copies `target\release\aftertake_core.dll` and
`WinUI\Strings\` beside the program when they are there:

```powershell
cargo build --manifest-path windows\Cargo.toml --locked --release
python scripts\export-winui-strings.py
dotnet run --project windows\WinUI\Core.Tests -c Release      # exit code 0: every check passed
```

CI runs it on windows-latest (the `winui-binding` job). `windows/core/tests/ffi_smoke.rs` does the same
walk from Rust and is the reference for what each call answers.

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

Not here yet: the WinUI project's own files (windows, pages, drawing), the song screen's similar-place
suggestions and donor search (`suggestions.json`), the beat editor's mixer
(`BeatMixer`) and the typed `beat.json` (`BeatDocument`; today a beat's document is carried through
untouched).
