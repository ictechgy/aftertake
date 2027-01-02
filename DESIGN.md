# AfterTake 설계 (v0)

Suno로 만든 곡을 다듬는 macOS 앱이다. 나중에는 작곡과 편집으로 넓힌다. songpipe(대화로 기획, Suno 생성, 가사 영상, 업로드)의 "다듬기" 단계를 맡는다.

## 풀려는 문제 (2026-11-10 「미완의 궤도」에서 겪은 것)

1. **위치 짚기.** 사용자가 "「어느새」의 「어」 앞 「칙」"이라고 말하면 Claude가 파형만 보고 짐작했고, 두 번 틀렸다. Suno Studio의 시계는 다운로드 파일보다 약 2.3초 앞섰다.
2. **비교.** 후보마다 HTML 비교 페이지를 만들었다(8번). 고를 때마다 말로 전해야 했다.
3. **강도 조절.** "약하게, 세게" 같은 선택 하나에 대화가 한 번씩 오갔다.
4. Suno의 구간 다시 만들기와 이어 만들기는 멜로디를 바꿨다. 멜로디를 지키는 로컬 처리가 통했다.

## 구조

```
┌──────────── AfterTake.app (SwiftUI + AppKit) ────────────┐
│ 타임라인: 파형·스펙트로그램(vDSP)·단어 가사·짚은 구간     │
│ 재생: AVAudioSourceNode 하나가 소스들을 직접 섞는다       │
│       같은 프레임을 읽고, 전환은 5ms 크로스페이드 → 즉시 A/B │
│ 프로젝트 폴더를 0.5초마다 확인해 바뀐 파일을 다시 읽음      │
└───────────────┬───────────────────────────────────────────┘
                │ 파일 (프로젝트 폴더가 유일한 진실)
┌───────────────┴───────────────────────────────────────────┐
│ engine/ (Python, uv): aftertake-engine                               │
│  - import: 오디오·스템·MIDI·Suno ZIP·곡 폴더 → 프로젝트(사본)               │
│  - mcp: stdio MCP 서버. AI 도구(Claude Code 등)가 띄운다             │
│  - render: 처리 카드 체인, 후보 등록, 점검, 스템, 음표                │
└────────────────────────────────────────────────────────────┘
```

- 앱과 MCP 서버는 서로 직접 통신하지 않는다. 같은 프로젝트 폴더의 파일을 읽고 쓴다. 앱이 꺼져 있어도 Claude는 짚은 표시를 읽을 수 있다.
- 파일마다 쓰는 쪽을 하나로 정해 충돌을 피한다. `marks.json`과 `session.json`은 앱이 쓰고, `candidates.json`과 `candidates/`는 엔진이 쓴다. AI가 MCP로 만든 마커도 marks.json에 직접 쓰지 않는다: 엔진이 `ai_marks.json`에 두고, 앱이 받아 marks.json에 넣는다(2026-11-23, 아래 "AI가 만든 마커"). 쓰기는 임시 파일에 쓴 뒤 rename한다(원자적 교체).
- 엔진은 macOS와 Windows에서 같이 돈다(2026-12-14, Windows 포팅 1단계). 플랫폼마다 다른 것은 `engine/src/aftertake_engine/_os.py` 한 파일에만 둔다: 캐시 폴더(`user_cache_dir`: macOS `~/Library/Caches/AfterTake`, Windows `%LOCALAPPDATA%\AfterTake`), 저장소 밖에 설치됐을 때의 프로젝트 폴더(`default_projects_dir`: `<홈>/AfterTake/Projects`, Windows는 `%USERPROFILE%` 아래), 파일 잠금(`file_lock`: macOS `flock`, Windows 바이트 범위 잠금), 게시하는 교체(`replace`: Windows에서 대상을 누가 열고 있으면 2초까지 다시 시도), 앱이 살아 있는지(`pid_alive`: Windows에서는 `os.kill(pid, 0)`을 쓰지 않는다), 보조 프로그램 실행(`run`: 콘솔 창 없이, 출력은 UTF-8로), 링크 판별(`is_link`: 심볼릭 링크와 junction), 이름 규칙(`nfc`, `portable_name`). 다른 모듈은 `fcntl`, `os.kill`, `os.replace`, `os.chmod`, `subprocess.run`, `~/Library`나 `/usr/bin` 경로를 직접 쓰지 않는다(`tests/test_os_compat.py`가 소스를 읽어 검사한다).
- 두 시스템에서 같은 폴더가 되도록: 엔진이 쓰는 글 파일은 줄바꿈이 LF다. 프로젝트 안의 경로는 `/`로만 적고 `\`와 `:`은 받지 않는다. 프로젝트 폴더 이름과 프로젝트 안의 파일 이름은 Windows도 받는 이름이어야 한다(금지 문자, 끝의 점·공백, `CON`·`NUL` 같은 장치 이름 제외). 폴더 이름은 NFC로 만들고, 이름 비교는 NFC로 한다(Finder가 만든 NFD 이름의 폴더도 찾는다).
- Windows 앱의 iPhone 연결(AfterTake Link, 2026-12-14, Windows 포팅 2B-2단계)은 Mac과 같은 규약이다. Windows 코어(`windows/core/src/link/`, Rust, 표준 라이브러리 밖 crate 없음)가 Mac의 `AfterTakeLinkServer.swift`와 `AppModel+Link.swift`를 그대로 옮겼다. iPhone 앱은 어느 쪽에 붙는지 모른다.
  - 주소: Tailscale(100.64.0.0/10) 주소를 `GetAdaptersAddresses`로 찾는다(Mac은 `getifaddrs`, `utun*` 먼저). 포트 48120. 쓰이고 있으면 빈 포트. Bonjour는 없다. 짝짓기 QR은 `aftertake-link://pair?host=…&port=…&pin=…&name=…`이고 host는 Tailscale 주소여야 한다.
  - 보안: 토큰 없이 받는 것은 `GET /api/v1/info`와 `POST /api/v1/pair` 둘뿐이다.
    - PIN은 6자리다. 한 주소에서 5번, 모두 합쳐 10번(60초 안) 틀리면 429로 막고, 5번 잇달아 틀리면 PIN을 바꾼다.
    - 토큰은 32바이트 난수(`BCryptGenRandom`)다. `%APPDATA%\AfterTake\link.json`에는 SHA-256만 두고, 비교는 일정 시간으로 한다.
    - 연결은 모두 32개, 한 주소 8개까지 받는다. 요청 머리는 10초 안에 다 와야 한다. `Host` 머리는 이 컴퓨터, LAN, tailnet만 받는다.
    - 연결을 끄거나 기기를 해제하면 세션 세대가 바뀌어 열린 이벤트 스트림이 바로 끊긴다.
  - 경로: Mac과 같은 `/state`, `/assets/<id>`에 `/manifest`, `/audio/<id>`를 같은 뜻으로 더 받는다. revision은 파일의 실제 경로·크기·수정 시각으로 만든다. `?format=alac|aac`의 m4a는 Windows에서 FFmpeg로 한 번만 만들어 사용자 캐시 폴더에 둔다.
  - 폰이 보낸 변경: 열린 프로젝트면 노래 화면을 거쳐 같은 되돌리기와 저장을 쓴다. 닫힌 프로젝트면 그 파일에 쓴다. 다시 온 작업은 `.mobile_receipts.json`으로 `duplicate`라고 답한다. 읽을 수 없는 `marks.json`은 덮어쓰지 않고 거절한다.
  - 셸(WinUI)은 JSON 명령 `StartLink`, `StopLink`, `GetLinkStatus`, `RotateLinkPin`, `RevokeLinkDevices`와 이벤트 `link_changed`, `mobile_ops_applied`로 다룬다. C ABI는 그대로다(함수 11개, ABI 1, 스냅숏 96바이트). 자세한 것은 `windows/README.md`의 "AfterTake Link"에 있다.
- Windows 묶음(2026-12-14, Windows 포팅 2B-3단계): `scripts/build-win.ps1`(Windows PowerShell 5.1과 7)이 아무것도 깔리지 않은 PC에서 도는 폴더 하나 `windows/dist/AfterTake-win-x64/`를 만든다. 자세한 것은 `windows/README.md`의 "Packaging"에 있다.
  - 아이콘: `scripts/export-winui-icons.py`가 Mac 앱의 `AppIcon.icns`를 표준 라이브러리만으로 읽어 `windows/WinUI/Assets/`(git 제외)에 `AppIcon.ico`(16·24·32·48·64·128·256)와 WinUI 타일 PNG 10개를 쓴다. .icns에 있는 크기는 그대로 쓰고, 24는 막대 다섯 개 그림(32)에서, 48 이상은 막대 일곱 개 그림에서 줄인다. 줄일 때는 미리 곱한 알파로 면적 평균을 내서 판 가장자리가 어두워지지 않는다.
  - 엔진: `scripts/bundle-win-engine.py`가 python-build-standalone CPython(`pyvenv.cfg` 없음)에 `engine/uv.lock`의 고정 버전을 Windows 휠과 해시로만 깔고(`uv pip install --target … --python-platform x86_64-pc-windows-msvc --only-binary :all: --require-hashes`), 엔진은 편집 가능 설치가 아니다. 그래서 프로젝트 폴더는 `%USERPROFILE%\AfterTake\Projects`다. uv의 Windows 대상은 `platform_machine`을 `x86_64`로 보지만 Windows의 CPython은 `AMD64`라서(잠금 파일의 onnxruntime-directml 조건), 조건은 스크립트가 Windows x64 CPython 기준으로 직접 판단하고 uv에는 조건을 뗀 고정 버전만 넘긴다. 실행은 `aftertake-engine.cmd`·`aftertake-mcp.cmd`(CRLF, UTF-8 Python, `"%~dp0…"`)다.
  - ffmpeg는 묶음에 하나만 둔다: `engine/ffmpeg.exe`. imageio-ffmpeg의 것을 옮기거나 `--ffmpeg`로 준 것(LGPL 빌드)을 쓴다. 코어는 앱 옆 `engine\ffmpeg.exe`에서, 엔진은 `project.ffmpeg()`에서 찾는다. 찾는 순서는 `IMAGEIO_FFMPEG_EXE`, `AFTERTAKE_FFMPEG`, `python.exe` 두 단계 위의 `ffmpeg.exe`, imageio-ffmpeg, PATH다. 개발용 `.venv`에는 그 자리에 파일이 없어서 예전과 같다.
  - `bundle-manifest.json`이 버전, 대상(`win-x64`), AI extra, Python 버전과 핵심 파일의 SHA-256을 적는다. `--verify`는 변조, `pyvenv.cfg`, ffmpeg 두 개, 줄바꿈이 다른 실행기, 이름이나 체크섬이 맞지 않는 stretch DLL을 거절한다. CI `windows-bundle` 작업이 묶음을 만들어 `--verify --run-smoke`로 실제로 돌려 본다.
- Mac 묶음(2026-12-20): `scripts/package-dmg.sh`가 git clone도 uv도 Xcode도 없는 Apple Silicon·macOS 15.0+ Mac에서 도는 `build/AfterTake-<버전>-arm64.dmg`를 만든다(번들 ID `com.coden.AfterTake`, `AfterTakeBundledRelease` 키). 앱은 임시 폴더에서 조립해 `build/AfterTake.app`(개발 빌드)을 건드리지 않는다. 개발 빌드(`build-app.sh`)는 `com.coden.AfterTake.dev`·이름 "AfterTake Dev"라 DMG 앱과 설정·권한이 섞이지 않고, 처음 켤 때 `com.coden.AfterTake` 설정을 한 번 옮긴다. Developer ID가 아닌 서명(`--allow-dev-sign`), 커밋 안 된 변경(`--allow-dirty`), LGPL-2.1+가 아닌 ffmpeg(`--allow-gpl-ffmpeg`)는 거절한다. 공증은 `--notarize --keychain-profile`을 줄 때만 하며 앱 zip 공증 → staple → `spctl -t exec` → DMG 공증 → staple → `spctl -t open`을 하나라도 실패하면 멈춘다.
  - 휴대폰 연결(AfterTake Link)은 아직 내놓지 않는다: `AppModel.phoneLinkAvailable = false`면 서버가 뜨지 않고, 예전 번들 ID의 `afterTakeLink*` 설정은 옮기지 않으며, `build-app.sh`는 `AFTERTAKE_ENABLE_LINK=1`일 때만 로컬 네트워크 권한 문구(`NSLocalNetworkUsageDescription`, `NSBonjourServices`)를 넣는다.
  - ffmpeg: `scripts/build-lgpl-ffmpeg-mac.sh`가 공식 소스 tarball(FFmpeg, libogg, libvorbis, opus, SHA-256 고정)로 시스템 라이브러리만 링크하는 정적 arm64 LGPL-2.1+ ffmpeg를 만들고 검사한다. 번들러는 그 라이선스 원문과 `BUILDINFO.json`(소스 URL·SHA-256·configure)을 `engine/licenses/ffmpeg/`에 넣고, 매니페스트에 `ffmpeg_version`·`ffmpeg_license`·`ffmpeg_sha256`·`ffmpeg_notices`·`git_commit`·`git_dirty`를 적는다. `engine/THIRD_PARTY_PYTHON.md`가 CPython과 모든 패키지의 라이선스 파일을 나열하고(`--verify`가 빠진 것을 거절), 앱의 이용 안내 시트가 그것을 보여 준다.
  - 실행 격리: 내장 엔진에는 `IMAGEIO_FFMPEG_EXE`·`AFTERTAKE_FFMPEG`·`AFTERTAKE_STRETCH_LIB`를 넘기지 않고(`AFTERTAKE_ALLOW_EXTERNAL_BINARIES=1`일 때만), 엔진도 묶음 안에서는 그 변수를 무시하며 stretch 라이브러리를 컴파일하지 않는다(다른 소유자가 설치한 앱의 미리 빌드한 dylib은 SHA-256이 맞고 그룹·전체 쓰기 권한이 없으면 쓴다). 내장 엔진이 없거나 깨지면 uv로 넘어가지 않고 "DMG에서 앱을 다시 설치하세요"라고 한다. 디스크 이미지나 App Translocation 위치에서 실행 중이면 응용 프로그램 폴더로 옮기라는 배너를 띄운다.
  - 엔진: `scripts/bundle-mac-engine.py`가 `AfterTake.app/Contents/Resources/engine`에 python-build-standalone CPython 3.12(`pyvenv.cfg` 없음, 폴더 밖을 가리키는 링크 없음)를 두고 `engine/uv.lock`의 고정 버전을 macOS arm64 휠과 해시로만 깐다(`--python-platform aarch64-apple-darwin`, `MACOSX_DEPLOYMENT_TARGET=15.0`). 편집 가능 설치가 아니라서 프로젝트 폴더는 `~/AfterTake/Projects`다(`AFTERTAKE_PROJECTS`가 이긴다). 모든 .py는 미리 컴파일하고(unchecked-hash) 실행할 때 `-I -X utf8 -u -B`를 줘서 서명된 앱 안에 아무것도 쓰지 않는다. stretch 라이브러리는 macOS 15.0 대상으로 미리 빌드해 둔다. ffmpeg는 하나만 `engine/ffmpeg`에 두고 엔진은 `python/bin/python3`의 두 단계 위에서 찾는다.
  - 앱: `Bundle.main.resourceURL/engine`에 실행할 수 있는 `python/bin/python3`와 `bundle-manifest.json`이 있으면 내장 엔진을 쓴다(`EngineCommand.bundled`: `python3 -I -X utf8 -u -B -m aftertake_engine.cli …`). 없으면 예전처럼 저장소의 `uv run --project engine aftertake-engine …`이다. 테스트에서는 내장 엔진을 찾지 않는다. MCP 안내는 내장 엔진이면 `engine/aftertake-mcp` 경로를 보여 준다. 예전 번들 ID(`local.aftertake.app`, `local.songstudio.app`)의 설정은 처음 켤 때 한 번 옮긴다.
  - 서명: 엔진의 Mach-O 파일을 안쪽부터 Developer ID·hardened runtime·타임스탬프로 서명하고(Python 실행 파일만 `app/Resources/AfterTakeEngine.entitlements`: 라이브러리 검증 끔 하나, 마이크 없음), `--refresh-manifest`로 stretch의 `.sha256`과 매니페스트를 서명된 바이트로 다시 쓰고, 그다음 앱을 `app/Resources/AfterTake.entitlements`(마이크, 라이브러리 검증 끔)로 서명한다. `/tmp`의 복사본을 uv 없는 PATH로 `--verify --run-smoke` 해 본다. 스냅숏·`AFTERTAKE_OPEN` 같은 점검용 환경 변수는 디버그 빌드와 `build-app.sh --test-hooks`에만 있다.
  - imageio-ffmpeg의 ffmpeg는 `--enable-gpl`(libx264, libx265) 빌드라 개발용으로만 쓴다. 공개 배포는 `--ffmpeg build/ffmpeg-lgpl-arm64/bin/ffmpeg --require-custom-ffmpeg`이고, 번들러는 GPL·nonfree·판별 불가 ffmpeg를 묶기 전에 거절한다.

- 점검은 세 층이다(2026-12-22): 빌드 없이 몇 초(`scripts/harness.py tier0`), 푸시마다 도는 테스트와 실제 창(맥 `scripts/mac-ui-smoke.py`, Windows `AfterTake.exe --ui-smoke`), 출시 때 실제 PC와 맥에서 하는 점검. 기능, 화면 ID, 지켜야 할 것, 층별 점검은 `contract/product/*.json`에 적고 tier0가 소스와 맞는지 본다. 통과는 pass뿐이고, 건너뜀과 이 컴퓨터에서 못 돌림(`blocked_env`)은 통과로 세지 않는다.
- 다 됐다는 말은 영수증이 한다(2026-12-23): `scripts/harness.py verify-done`이 바뀐 파일에 필요한 Hard 게이트를 `contract/product/completion-policy.json`에서 찾아 증거가 있는지 본다. 내 컴퓨터에서는 `READY`까지만 나오고 `DONE`은 CI의 `completion` 작업만 낸다. Hard는 미룰 수 없다. 듣기와 보기 같은 Soft는 주인이 `ack`나 `waive`로 답하고, 출시할 때는 그 플랫폼의 것과 공통인 것에 모두 답이 있어야 한다(`--stage release --platform mac|windows --base <지난 출시 커밋>`).

## 프로젝트 폴더 (`aftertake/projects/<slug>/`, git 제외)

| 파일 | 쓰는 쪽 | 내용 |
|---|---|---|
| `project.json` | 엔진(import, new-beat, create_beat) 또는 앱(비트와 곡 사이에서 새 프로젝트를 만들 때) | `{schema_version, title, slug, audio, sample_rate, channels, duration, audio_sha256?, source: {song_dir(절대 경로: 단일 파일·ZIP·폴더), audio, imported_at}}`. 단일 오디오(`.wav`·`.mp3`·`.m4a`·`.flac`·`.aiff`/`.aif`)와 `song.md` 없는 느슨한 폴더(원본 읽기 전용, 선택적 가사/스템)도 바로 가져온다. 비트는 `{schema_version, kind: "beat", title, slug, sample_rate: 48000, channels: 2, created}`(2026-11-25, 아래 "비트부터"). `kind`가 없으면 곡이다. 비트에서 만든 곡은 `linked_beat`에 비트 slug, `source`에 `{beat, audio: "audio.wav", imported_at}`을 기록한다 |
| `beat.json` | 앱 (`create_beat` 시작 본 포함) | 비트의 음악(2026-11-25, 아래 "비트부터"의 BeatDocument). 비트 프로젝트에만 있으며 `project.json` 생성 뒤에는 앱만 쓴다 |
| `beat_proposals.json` | 엔진(MCP `propose_beat`) | `{schema_version, proposals: [{id, label, note, created, base_updated, beat}]}`(2026-12-04): AI가 제안한 비트 수정안(최대 12개). 앱이 실시간 감지해 A/B 미리 듣기 후 적용·닫기한다 |
| `bases/beat-<hash>.wav`, `bases/beat-<hash>.json` | 앱(비트 저장) | 들은 그대로의 비트(48 kHz 24비트)와 그때의 beat.json 사본. WAV를 먼저 쓴다 |
| `audio.wav` | 엔진(import) 또는 앱(비트와 곡 사이에서 새 프로젝트를 만들 때) | 원본 사본 또는 비트의 48 kHz·24비트 스테레오 믹스. 앱의 시간축은 이 파일 기준이다 |
| `recordings/` | 앱 | 비트의 48 kHz 모노 녹음 테이크, 가져온 오디오 사본, 병합한 컴프. 숨김 임시 파일을 완성한 뒤 게시한다 |
| `lyrics.json` | 엔진(import, lyrics) | `{schema_version, source: "suno"|"whisper"(+"+lrc"), lines: [{text, start, end, section?, stanza?, words: [{w, s, e, est}]}]}`. `section`은 song.md의 [Verse 1]·[Chorus] 태그에서 온 이름("1절", "후렴" …). `stanza`는 song.md에서 빈 줄이나 태그 줄로 나뉜 연 번호(0부터, 2026-11-16. 내보내기의 가사 파일이 쓴다. 한 구간에 연이 둘일 수 있다) |
| `marks.json` | 앱 | `{schema_version, marks: [Mark], taken_ai_marks?}`. `taken_ai_marks`(2026-11-23): 앱이 처리한 AI 마커마다 영수증 `{AI id: 마커 id}`. 마커가 되면 같은 id, 같은 자리의 마커에 합쳤으면 그 마커 id, 받지 않았으면 `""`. 마커와 같은 쓰기에 들어가고 지우지 않는다(아래 "AI가 만든 마커") |
| `ai_marks.json` | 엔진(MCP `add_marks`) | `{schema_version, marks: [{id, start, end, kind, note, amount, keep, fmin?, fmax?, stem?, created}]}`(2026-11-23): AI가 만든 마커를 앱이 받을 때까지 두는 곳. 잠금 안에서 쓰고, 영수증이 생긴 항목은 다음 `add_marks`가 지운다 |
| `app.json` | 앱 | `{schema_version, lyrics_offset, dismissed_suggestions?, dismissed_findings?, archived_candidates?, master?, handled_proposals?}`: 가사 전체를 당기거나 미는 초, 사용자가 "아니에요"라고 한 제안 id와 곡 점검 결과 id, 보관한 수정본 id(엔진은 AI에게 `archived: true`로 알리고, 부탁 이후 수정본 수와 완성본의 "고르지 않은 마커" 알림에서 뺀다), 완성본 설정 `{denoise, soften, polish?, loudness, target, ceiling, loudness_mode?, lra?}`(없으면 기본값 false, false, false, true, −14, −1, `"gain"`, `11.0`; `loudness_mode`는 `"gain" | "true_peak_limit" | "loudnorm_dynamic"`, 모르는 값은 `"gain"`으로 정규화해 파일을 버리지 않는다). 비트 프로젝트에서는 AI 비트 제안 영수증 `handled_proposals`를 남긴다 |
| `session.json` | 앱 | `{schema_version, pid, playhead, selection: {start,end,fmin?,fmax?}?, active_source, active_label, residual, loop, open_mark?, open?, caps?, solo_stems?, muted_stems?, open_mark_chain?, updated}`. `active_source`: `"original"`, 후보 id, 완성본이면 `"master"`, 코덱 미리듣기면 `"codec:<preset>"`. `open_mark`: 열린 마커 id. `open`: 이 곡을 연 동안 true. `caps`: `["ai_marks", "numbers"]`. `solo_stems`/`muted_stems`/`open_mark_chain`(2026-12-06): AI가 지금 솔로·뮤트 상태와 열려 있는 슬라이더 값을 읽는다 |
| `candidates.json` | 엔진(MCP) | `{schema_version, numbering, candidates: [Candidate]}`. `numbering`(2026-11-23): 번호 묶음마다 지금까지 준 가장 큰 수정본 번호. 각 후보는 음정·박자 카드가 남긴 `intended: [{start, end, cents, shift_ms}]`를 함께 저장해 `check_candidates`/`master` 멜로디 검사가 오탐하지 않게 한다 |
| `candidates/<id>.wav` | 엔진(MCP) | 원본과 같은 시간축(같은 0초, 같은 템포)의 전체 길이 파일. 끝 처리는 더 길어도 된다 |
| `work/` | 엔진(MCP) | `extract_region`이 자른 구간 파일 및 `work/clap-embeddings.npz`(CLAP 시맨틱 오디오 임베딩 캐시) |
| `checkup.json` | 엔진(checkup) | `{schema_version, algorithm, at, checks: [{check, name, found, ran}], findings: [Finding]}`. Finding: `{id, check, scope: "place"|"song", start?, end?, fmin?, fmax?, score, kind, title, detail, chain?, keep?, pitch?, pitch_part?, from_mix?, msg?}`: 곡 전체 점검 결과(제안). 스템 없는 곡에서 RMVPE 믹스 fallback이 동작하면 `from_mix: true`로 표시하고 `chain`은 붙이지 않는다. 로컬 스템 보컬의 음정 Finding은 `chain`(pitch 카드)과 `keep: ["timing"]`을 함께 제안한다 |
| `stems.json` | 엔진(stems, stems_local) 또는 앱(비트와 곡 사이에서 새 프로젝트를 만들 때) | `{schema_version, at, audio_sha256?, source: {provider?, mode?, model?, model_sha?, weights_license?, sample_locked?, raw_residual_rms_db?, residual_rms_db?, clip_id?, clips?, quality?, num_overlap?, shifts?, resampler?, execution_provider?, cpu_fallback?, pipeline?}, parts: [StemPart], leftover_db, backup?: {provider, mode, part_count, at, weights_license?}}`(`provider`: 로컬 분리는 `local-mlx`·`local-onnx`, 엔진의 `stems.local_split`, 앱의 `Source.isLocalSplit`, 윈도 코어의 `is_local_split`이 둘을 같이 본다. 연구용·비상업 가중치 판정은 `isResearchWeights`/`is_research_weights`: `#327`, `MUSDB18`, `research`, non-commercial, `cc-by-nc`). 로컬 분리는 `quality`(`fast`|`precise`), RoFormer와 하이브리드는 `num_overlap`, Demucs는 `shifts`, `resampler: "ffmpeg-swr"`을 적는다. `execution_provider`는 ONNX Runtime이 실제로 돌린 곳(`DmlExecutionProvider`·`CoreMLExecutionProvider`·`CPUExecutionProvider`, ONNX 그래프가 돌지 않은 MLX 분리는 `null`)이고, 그래프 하나라도 CPU에서 끝났으면 `CPUExecutionProvider`다. `cpu_fallback`은 가속기에 맡긴 일을 CPU가 대신 했으면(가속기가 안 켜짐, 그래프 거부, 실행 실패, NaN, onnxruntime이 스스로 CPU로 넘어간 경우) `true`이고, 처음부터 CPU로 정해 둔 그래프(`ort_exclude`)는 `false`다. 청크마다 세션에 다시 물어 적으며, CPU로 남은 개별 노드까지는 알 수 없다. 하이브리드 4스템(`model: "kim-melband-roformer+scnet-large"`, `weights_license: "MIT (KimberleyJSN) + MIT/MUSDB18-HQ (SCNet)"`)은 `model_sha`에 보컬(1단계) 파일을 적고, `pipeline: [{stage, model, model_id, model_sha, weights_license, commercial_safe, runtime, parts, input, execution_provider, cpu_fallback}]`에 두 단계가 실제로 돌린 파일을 모두 적는다. 악기별 소리(`other` 포함 14종, 세대별 파일 `stems/<part>-<gen>.wav`, 파트별 `pitch_ok: true|false`). 원곡 오디오를 교체하면 이전 스템을 무효화해 음정 보정에 재사용하지 않는다. `backup`은 `stems/.backup/`(엔진 소유, 한 칸)에 보관한 이전 스템의 요약이다 |
| `tempo.json` | 엔진(beats_map) | `{schema_version, at, audio_sha256, algorithm, model_sha, bpm, time_signature, key, beats, downbeats, bars}`(2026-12-06): 마디·다운비트·BPM·조성 지도(앱의 beat.json과 별개). Beat This! ONNX(또는 pure-NumPy DP fallback) + Krumhansl 조성 |
| `melody.json` | 엔진(melody, transcribe) | `{schema_version, at, hop, tracks: [{part, name, source: "suno"\|"midi"\|"basic-pitch"\|"pitch", algorithm?, notes: [{s, e, pitch, vel?, cents?}], contour?}]}`: 악기별 음표(`yin`/`swift-f0`/`basic-pitch`). `basic-pitch`는 화음 악기만 채보하며 보컬은 건드리지 않는다 |
| `midi/<part>.mid`, `midi/manifest.json` | 엔진(melody, transcribe) | 스템 기준 Suno MIDI(`clock: "stem"`, `stem_at`) 또는 다트랙 `.mid`/Basic Pitch 곡 시계 MIDI(`clock: "song"`). 새 스템 세대와 `stem_at`이 어긋나면 오래된 stem-clock MIDI를 건너뛴다 |
| `midi/arrangement.mid` | 앱(비트에서 곡을 만들 때) | 새 곡의 Type-1 편곡 MIDI |
| `stems/<part>.wav` | 앱(비트에서 곡을 만들 때) | 새 곡의 믹스와 샘플 단위로 정렬한 채널별 또는 묶음 스템 |
| `stems/<part>-<gen>.wav` | 엔진(stems, stems_local) | 원곡 시간축에 맞추고 크기를 맞춘 세대별 스템(float WAV). 앱은 `.cache/stems/`에 PCM 캐시(최대 14개 파트) |
| `master.json` | 엔진(master) | `{schema_version, created, file, sample_rate, channels, duration, inputs: {fixes, bases, settings, audio_sha256?}, fixes, members, changed, checks?, stem_provenance?, song_pass, loudness: {on, target, ceiling, mode?, effective_mode?, target_met?, lra_before?, lra_after?, max_gr_db?, ...}, diagnostics?, warnings}`: 완성본(`gain` / `true_peak_limit` / 2-pass `loudnorm_dynamic` 지원, 구 마스터 `inputs` 호환). `export(..., export_daw="reaper", export_format?)` 시 REAPER `.rpp`와 뮤트된 스템 트랙, 선택적 Apple 납품용 ALAC/AAC M4A(`--format wav\|alac\|aac`) 생성 |
| `master-<id>.wav` | 엔진(master) | 완성본 오디오(24비트, 원본과 같은 시간축). 만들 때마다 새 이름이고 JSON을 쓴 뒤 옛 파일을 지운다 |
| `codec.json` | 엔진(codec) | `{schema_version, recipe, created, master_file, master_tp, suggested_ceiling?, sample_rate, channels, frames, format: "f32le", versions: [{..., peak_margin?, overs}], skipped}`: 코덱 미리듣기(`suggested_ceiling`은 0 dBFS 넘김 시 권장 목표 최대치) |
| `codec-<preset>-<id>.f32` | 엔진(codec) | 압축했다 되돌린 완성본. 머리 없는 32비트 float, 채널 교차(`codec.json`의 `sample_rate`, `channels`), 완성본과 같은 길이. 앱은 캐시 없이 그대로 맵한다. 만들 때마다 새 이름이고 JSON을 쓴 뒤 옛 파일을 지운다 |
| `suggestions.json` | 엔진(similar, semantic) | `{schema_version, searches: [{mark_id, mark, algorithm, query?, band, at, template, suggestions: [{id, start, end, score}], tone_hz?}]}`: 비슷한 곳 찾기 결과(`stand-out-v1`, `tone-v1`, 또는 CLAP 시맨틱 검색 `clap-v1` + `query`) |
| `donors.json` | 엔진(donors) | `{schema_version, searches: [{mark_id, mark, band, lyrics_offset, at, algorithm, donors: [{id, line, section, text, start, end, offset, score, clean_db, context_db, flags}]}]}`: 다른 반복 찾기 결과(아래 "다른 반복"). 사용자의 고른 반복은 marks.json의 카드에 들어간다 |
| `.cache/` | 앱 | 소스별 float32 원시 PCM(mmap용), 스펙트로그램 |
| `models_manifest.json` | 엔진(models) | 프로젝트 밖 전역 모델 캐시(macOS `~/Library/Caches/AfterTake/models/models_manifest.json`, Windows `%LOCALAPPDATA%\AfterTake\models\models_manifest.json`, `AFTERTAKE_MODEL_CACHE`로 재정의). 내려받은 가중치의 `repo_id`, 커밋 리비전, SHA-256과 연구용(`#327`) 사용자 동의 기록(`consents`)을 저장한다 |
| `mcp_seen.json` | 엔진(MCP 서버) | 프로젝트 밖 AI 연결 상태·요청 확인 영수증(macOS `~/Library/Caches/AfterTake/mcp_seen.json`, Windows `%LOCALAPPDATA%\AfterTake\mcp_seen.json`, `AFTERTAKE_MCP_STATE`로 재정의): `{schema_version, last_seen, last_tool, profile, project_requests_seen}`. `project_requests_seen`의 키(프로젝트 폴더 이름)는 NFC로 적는다. 앱은 읽기 전용으로 연결 배지와 "AI가 확인했어요" 표시에 쓴다 |
| `stem_runners.json` | 앱(고급 설정)·엔진(설치 도우미) | 프로젝트 밖 사용자 전역 외부 스템 러너 목록(macOS `~/Library/Application Support/AfterTake/stem_runners.json`, `AFTERTAKE_STEM_RUNNERS`로 재정의). 스키마 v1 `{schema: 1, runners: [{id, name, executable, args, sample_locked, terms_url, commercial_cleared, timeout_seconds}]}`는 Windows core와 같고 새 키를 더하지 않는다. 앱은 실행 직후(`AppModel.init`) 한 번 읽는다. 관리형 설치는 자기 러너 id가 비어 있을 때만 그 id를 쓰고, 사용자가 만든 같은 id가 있으면 `managed-<id>`(그다음 `-2`…)로 등록한다. 지우기는 영수증의 `registered_id`가 가리키고 실행 파일이 아직 관리형 설치의 것인 항목만 지운다. 사용자가 직접 만든 항목은 덮어쓰거나 지우지 않는다. MCP 서버는 러너 설치·삭제·실행을 노출하지 않는다 |
| `runners/receipts/<id>.json` | 엔진(설치 도우미) | 관리형 러너 설치 영수증(`~/Library/Application Support/AfterTake/runners/`, venv는 `_venvs/<그룹>`, DeFormer 체크포인트는 `checkpoints/`, Stem Fission 체크포인트와 라이선스 고지는 `checkpoints/stem-fission/`, 고정 uv는 `../tools/uv`와 `uv.json`): `{schema_version, id, registered_id, venv_group, executable, checkpoint_path, checkpoint_sha256, checkpoints, source_commit, hf_revision, package_spec, exclude_newer, python_request, uv_pinned, uv_version, python_version, packages, accepted_terms, accepted_noncommercial, installed_at}`. `checkpoints`는 체크포인트가 여럿인 러너(Stem Fission)의 `[{filename, bytes, sha256}]`이고 이때 `checkpoint_path`는 그 폴더다. 등록과 영수증은 취소 신호를 미룬 채 함께 쓴다. 영수증 없이 venv·체크포인트·`.tmp`만 남으면 목록에 `partial: true`로 나오고 앱은 **복구·재설치…**와 **잔여 파일 정리…**를 보인다. 다른 영수증이 같은 venv를 쓰거나 읽을 수 없으면 venv는 남긴다 |

앱은 비트에서 곡을 만들 때 같은 프로젝트 루트 안의 숨김 `.aftertake-<UUID>` 폴더에 `project.json`, `audio.wav`, `stems.json`, `stems/`, `midi/`를 완성한다. `renameatx_np(RENAME_EXCL)`로 새 곡 폴더를 한 번에 게시한 뒤 비트의 `linked_song`을 갱신한다. 프로젝트 목록은 숨김 폴더를 건너뛴다. 실행 시 하루 이상 지난 작업 폴더 중 잠겨 있지 않은 앱 소유 폴더만 지운다.

**Mark**: `{id, start, end, kind, note, amount, keep, anchor, status, chosen_candidate_id, created, updated, requested?, fmin?, fmax?, chain?, stem?, pitch?, pitch_part?, harmonics?, source?}`
- `start == end`이면 점 표시다(「칙」 같은 짧은 소리).
- `kind`: `noise`(잡음), `beat`(박자), `melody`(멜로디), `ending`(끝), `other`.
- `amount`: `soft` | `normal` | `hard`. 얼마나 세게 고치길 원하는지.
- `keep`: 바꾸면 안 되는 것. 기본 `["melody", "timing"]`.
- `chain`: 사용자의 처리 카드 `[{kind, on, amount, ref?, offset?}]`. 한 번도 안 건드렸으면 없고, 그때는 기본 카드(아래)를 쓴다. `ref`, `offset`은 기준만큼 줄이기(`attenuate`)만 쓴다(아래 "처리 카드").
- `harmonics`(2026-11-21): 배음 제한. `"partials"`는 모든 이펙트(클릭·고정음 제거 빼고)의 변화를 그 음의 배음에만, `"gaps"`는 배음 사이에만 남긴다. 없으면 제한 없음. 문자열이라 모르는 값이 와도 파일 전체를 버리지 않는다.
- `fmin`, `fmax`: 문제가 있는 주파수 대역(Hz, 둘 다 있거나 둘 다 없음). 주파수 그림에서 네모로 끌어 짚으면 생긴다. 대역의 경계는 통과 대역의 끝이고, 엔진은 그 바깥 1/6옥타브에 걸쳐 부드럽게 줄인다.
- `anchor`: 가장 가까운 단어. `{line, word, text, word_start, offset, est}`(line은 1부터, word는 줄 안 0부터). 예: 「어느새」 시작 0.08초 앞이면 `offset: -0.08`.
- `status`: `open` | `resolved`. `chosen_candidate_id`: 사용자가 고른 후보 id, 원본을 그대로 두기로 했으면 `"original"`.
- `requested`: 사용자가 앱에서 "고쳐 달라고 하기"를 누른 시각(없으면 `null`). Claude Code는 `get_requests`로 읽는다.
- `stem`: 한 악기에서만 고친다(`stems.json`의 part, 예: `"vocals"`). 없으면 곡 전체.
- `pitch`, `pitch_part`: 음표 줄에서 음 하나를 골라 짚은 표시. 그 악기(`melody.json`의 part)의 그 음(MIDI 번호). 시간은 음의 시작 10ms 앞부터 끝 40ms 뒤까지(Suno MIDI가 실제 소리보다 이르다). 그 악기가 고칠 수 있는 스템(`fix`)이면 `stem`도 그 악기로 정해진다. 대역은 정하지 않는다: 음의 문제(거칠음, 지글거림)는 대개 기음이 아니라 배음에 있어서, 기음 대역만 고치면 놓친다. MCP `get_marks`/`get_requests`는 `pitch_name`(예: `D#4`)을 덧붙인다.
- `source`(2026-11-23): AI가 `add_marks`로 만든 마커면 `"ai"`, 사용자가 만든 것은 없음. `harmonics`처럼 문자열이라 모르는 값이 와도 파일 전체를 버리지 않는다. 앱은 회색 "AI"로 보인다(아래 "앱 화면").
- 마커 N(사용자가 말하는 마커 번호)은 marks.json에서의 자리(1부터)다. 앞에 마커가 생기면 뒤의 번호가 바뀐다. 그래서 MCP 도구는 마커를 id로 받고, `get_marks`는 사용자의 "마커 3"을 알아듣도록 번호(`number`)를 함께 준다. 바뀌지 않는 마커 번호는 아직 없다(2026-11-22 패널 개편 때 따로 하기로 했다).

**Candidate**: `{id, number, label, file, mark_id, note, base, region, changed, group, strength, melody, seams, band?, chain?, cards?, rendered_mark?, stem?, donor?, harmonics?, tones?, aligned_by_samples, duration, created}`(옛 파일에는 `slot`이 있다)
- `donor`(2026-11-21): 기준만큼 줄이기(다른 반복)가 견준 반복 `{offset, start, end, score, auto, line, section, context_db, clean_db, flags}`. `auto`면 카드에 고른 반복이 없어 엔진이 골랐다. 이때 후보의 `chain`에도 쓴 `offset`이 들어가서 "이펙트로 열기"를 하면 같은 소리가 다시 만들어진다.
- `harmonics`: 만들 때의 배음 제한("이펙트로 열기"는 이것도 그대로 가져온다. 없으면 제한 없음으로. Codex). 스템에서 클릭 제거가 켜져 마스크를 걸지 않았어도 표시의 설정을 적는다(같은 설정으로 다시 만들면 같은 소리다). `tones`: 고정음 제거가 깎은 높이 `cut`와, 노래 배음과 구별하지 못해 남긴 높이 중 배음 같지 않은 것 `left: [{hz, why: "partial"|"unknown"}]`(앱이 "그 높이에 네모를 그려 새 마커를 만들고 고정음 제거를 켜면 깎아요"라고 알린다). 둘 다 그 카드가 받은 소리(클릭 제거 뒤)에서 잰다(Grok).
- `number`(2026-11-23): 수정본 번호. 사용자가 "3번 수정본"이라고 부르는 번호이고, 그 마커가 열려 있으면 숫자 키다. 마커마다 1부터 센다(묶음은 `mark_id`, 마커 없는 수정본은 그들끼리 묶음 `""`).
  - 한 번 정하면 바뀌지 않고, 지운 뒤에도 그 묶음의 다른 수정본에 다시 주지 않는다. `candidates.json`의 `numbering`이 묶음마다 지금까지 준 가장 큰 번호를 남긴다. 옛 엔진이 쓰면서 `numbering`을 빠뜨리면 묶음에 남은 가장 큰 번호로 대신한다(그때는 지운 가장 큰 번호가 한 번 다시 나갈 수 있다).
  - 카드 수정본을 다시 만들면 번호를 이어받는다. 보관해도 번호와 키는 그대로다. 강도 묶음은 강도마다 번호가 따로다(숫자 키와 고른 수정본이 소리 하나를 가리키게). 지운 마커의 수정본은 그 마커의 번호를 지킨다(⌘Z로 마커가 돌아오면 그대로 붙는다).
  - 사용자: "각 마커별로 숫자가 통합된 문제. (마커별로 1, 2, 3이 따로 들어갈 수 있을텐데 이전마커 숫자 다음껄로 이어받음)". 예전 `slot`은 프로젝트 전체에서 비어 있는 가장 작은 1~9였다. 한 곡에서 마커 1의 수정본이 2·3·4번, 마커 2가 5·6·7번이었다. 9개가 차면 보관한 것 중 가장 오래된 것의 키를 새 수정본에 넘겼고(2026-11-16), 지운 번호는 다시 썼다.
  - 번호가 없는 수정본(옛 파일, 옛 MCP 서버가 쓴 것)의 뒤채움: 묶음마다 번호 없는 것을 옛 `slot` 순서(1~9의 정수만. 그 밖은 맨 뒤), 그다음 목록 순서로 놓고, 묶음에 저장된 가장 큰 번호와 `numbering` 중 큰 쪽 다음부터 센다. `slot`은 이 순서에만 읽고, 새 수정본에는 쓰지 않는다. 만든 시각(`created`)은 쓰지 않는다. 옛 엔진의 `+0900`과 지금의 `+09:00`이 한 파일에 섞여 있어(Antigravity, DeepSeek, Grok), 글자로 견주면 엔진과 앱이 다른 답을 낼 수 있다(DeepSeek, Grok. Antigravity는 두 쪽 다 글자로 견주자고 했다).
  - 엔진은 candidates.json을 쓸 때마다(`add_candidate`, `remove_candidate`, `check_candidates`. 모두 잠금 안에서 다시 읽은 목록으로) 먼저 뒤채운다. 지울 때도 지울 것을 둔 채 뒤채워 남은 번호가 밀리지 않는다. 읽을 때(`get_project`)는 사본에 같은 규칙을 적용해 보여 주고 쓰지 않는다.
  - 앱은 엔진이 아직 다시 쓰지 않은 파일에 같은 규칙으로 번호를 매긴다. WAV가 아직 없는 수정본까지 넣은 전체 목록에서 센다. 두 쪽이 같은 답을 내는지는 엔진과 앱 테스트가 같은 골든 파일 `engine/tests/fixtures/numbering_cases.json`을 읽어 확인한다.
  - 값은 앱의 JSONDecoder가 Int를 읽듯 읽는다. 3.0은 3, 1보다 작은 번호는 없는 것, `"3"`이나 2.5, `true`도 없는 것이다. 앱은 이런 값 하나(`slot`, `number`, `numbering`) 때문에 candidates.json 전체를 버리지 않는다. 번호는 앱의 Int 최댓값(2^63−1)에서 멈추고, 그 뒤의 수정본은 번호가 없다(두 쪽 다. 앱이 멈추는 것을 Codex가 재현).
- `base`: 이 후보가 얹힌 기준 후보(없으면 원본). 고친 것을 쌓아 갈 때 쓴다.
- `region`: 구간 파일로 받았으면 끼운 범위. `changed`: 원본과 들리게 다른 범위 목록(타임라인 표시용).
- `aligned_by_samples`: 등록할 때 상호상관으로 맞춘 지연(afftdn이면 약 1200).
- `base_file`(2026-11-16): `base`가 있을 때, 만들 때 쓴 기준 후보의 파일. 카드 수정본은 id가 같은 채 다시 만들어지므로, 완성본이 "바탕이 그 뒤에 바뀌었다"를 알아챈다.
- `group`, `strength`: 한 처리를 세 가지 세기로 만든 묶음. `strength`는 `soft`/`normal`/`hard`이고, `strength`를 주면 `group`도 있어야 한다. 앱은 같은 표시·같은 묶음을 한 줄로 보여 주고 `약하게 | 보통 | 세게`로 바꿔 듣는다. 같은 세기가 두 번 오면 새것이 묶음에 들어가고 옛것은 따로 한 줄이 된다.
- `melody`: 멜로디 지킴 확인 `{kept, similarity, differs, removed}`. 바뀐 범위(앞뒤 0.1초)에서 원본과 후보의 음높이 그림(200~2000Hz를 12음으로 접은 크로마. 채널마다 크기를 더해서 좌우 반대 위상 소리도 센다. 프레임마다 코사인 유사도)을 비교한다. 비교는 두 쪽 다 곡의 큰 소리 대비 3%를 넘는 프레임만 한다(빈 곳의 잡음을 지운 것은 판단하지 않음). 유사도 0.85 아래가 0.06초 넘게 이어지거나, 원본이 거의 조용한데 후보가 10배 넘게 큰 소리를 냈으면(새 소리) `differs`에 넣고 `kept: false`. 비교할 소리가 없으면 `kept: null`. 기준은 「네가 불행했음 좋겠어」로 쟀다: 잡음 정리, 칙 소리 수리, 4kHz 저역 통과, 300Hz 저역 깎기는 0.92 이상, 반음의 절반만 바꿔도 대부분 0.65 아래. 못 잡는 것: 들리는 크기로 남은 채 줄인 것(페이드와 구별이 안 됨. 앱의 "차이 듣기"로 듣는다), 정확히 한 옥타브 옮긴 것, 원본보다 짧아진 끝(끝 처리가 일부러 자르는 경우와 같음). 원본은 들리는데 후보가 곡의 큰 소리 대비 3% 아래로 사라진 프레임(혼자 부른 음을 지운 것)은 2026-11-21부터 `removed`로 센다(Codex가 그전에는 비교조차 하지 않는 것을 재현). 원본의 1/10 아래로도 떨어진 것만이다(조금 작아진 잦아듦이 바닥을 살짝 밑도는 것까지 `removed`라고 해서 11-22에 고쳤다, 내부 검토). 들리는 크기로 남은 프레임은 그대로 음 비교를 해서, 반음 옮긴 화음을 0.05배로 줄인 것은 여전히 `differs`다(처음 안의 "원본의 1/10 아래면 뺀 것"은 이것을 `removed`로 바꿔 Codex가 되돌렸다).
  - `removed`(2026-11-16): 소리를 빼기만 하면 새로 생기는 것이 없다. 그래서 걸린 프레임마다 200~2000Hz를 약 12Hz 칸으로 보고, 후보가 원본의 두 배(+6dB) 넘게 큰 칸의 몫이 후보 크기의 2% 아래면 "뺀 것"으로 본다. 걸린 구간 안에서 뺀 프레임이 0.06초 넘게 이어진 곳은 `removed`, 새 소리가 있는 프레임이 0.06초 넘게 이어진 곳은 `differs`. 둘 다 그만큼 이어지지 않으면 새 소리 프레임이 20% 넘을 때 구간 전체를 `differs`로 친다. `removed`는 `kept`를 false로 만들지 않고, `similarity`에서도 뺀다. 11-15에 원곡에 있던 띠딩과 들어오던 베이스를 지운 수정본이 "멜로디가 바뀌었을 수 있어요"로 걸렸고, AI는 `kept: false`면 약하게 하거나 빼라는 안내를 받아 잘 고친 것을 스스로 무를 뻔했다(Grok, Codex).
    - 잰 것(후보 크기 중 원본의 두 배를 넘는 몫): 「미완의 궤도」 네 곳에 음을 섞어 넣었다가 뺀 것은 0.007 아래(프레임 90번째 백분위), 합성 화음에서 음을 뺀 것은 0.012 아래(사인파 배음끼리 맥놀이해서 원본이 군데군데 꺼진다). 같은 음을 반음 옮긴 것은 대부분 0.023 위(구간 전체를 10dB 낮춰도), 화음 전체를 반음 옮기고 0.1~0.5배로 줄인 것은 0.30~0.49. 실제 곡에서 뺀 것이 걸린 경우는 모두 `removed`, 더한 것과 옮긴 것은 모두 `differs`.
    - 처음 안은 음 12개로 접은 크기를 비교하고 "조용해졌는가"를 함께 봤다. Codex가 반음 옮기고 0.2배로 줄인 화음이 `removed`로 빠지는 것과, 1.7초 뺀 뒤 0.3초 옮긴 구간이 통째로 `removed`가 되는 것을 재현해서 지금 방식으로 바꿨다(둘 다 회귀 테스트).
    - 앱은 회색 글씨 "원본에 있던 소리가 빠졌어요 (시각). 차이 듣기로 확인하세요"와 가사 줄 아래 회색 점선으로 보인다.
- `seams`(2026-11-16): 이음새 점검 `[{at, kind: "jump"|"drop", db}]`. 바뀐 구간(앞뒤 0.1초)에서 5ms마다 40개 대역 크기(dB)의 오름(내림) 평균을 원본의 ±10ms 안 가장 큰 오름(내림)과 견줘, 원본에는 없는 갑작스러운 오름이 1.6dB 넘거나 내림이 3dB 넘는 곳, 센 것부터 5곳. 크로스페이드 없이 바꾼 곳, 다른 소리가 이미 들어 있는 꼬리로 넘겨 붙인 곳이 걸린다. 판정이 아니라 들어 볼 곳이다(AI에게만 준다. 앱은 아직 보이지 않는다). 기준은 「미완의 궤도」: 뚜두둥으로 들린 이어 붙인 끝(201.465초)이 1.71, 사용자가 고른 수정본과 깨끗했던 끝은 1.42 아래, 곡 전체 잡음 정리는 1.56. 6dB 단차를 페이드 없이 넣으면 2.5~8.5(음악이 빽빽할수록 작다), 50ms 페이드면 0.4~0.5. 내림은 칙을 지운 것만으로 2.1이 나와 문턱을 높였다. 1ms 딸깍은 빽빽한 곳에서는 못 잡는다. 11-15에 쓴 15ms 피치 추적은 넣지 않았다(그때 잡은 띠딩은 원곡의 결함이지 이음새가 아니었다).
**비슷한 곳 찾기** (`suggestions.json`)
- 짚은 곳 하나(1초 이하)에서 곡 전체를 훑어 같은 소리를 찾는다. 결과는 표시가 아니라 제안이다. 사용자가 "짚기"를 누르면 앱이 원래 표시의 문제·세기·지킬 것·메모를 그대로 옮긴 새 표시를 만든다(부탁은 하지 않은 상태). "아니에요"는 `app.json`의 `dismissed_suggestions`에 남는다.
- 같은 표시로 다시 찾으면 그 표시의 검색만 바뀐다. 지난번과 0.03초 안의 같은 자리는 같은 id를 받아서, 뺀 제안이 되살아나지 않는다. 옛 id는 가장 가까운 새 자리 하나에만 가고, 새 id는 겹치지 않게 만든다.
- 엔진은 이미 짚은 자리도 파일에 남긴다(최대 40개). 앱은 표시와 겹치지 않는 것 중 점수 상위 12개를 시간 순으로 보여 준다. 그래서 "모두 짚기"를 되돌리거나 표시를 지우면 그 자리가 다시 제안으로 보인다. MCP는 사용자가 보는 것과 같은 목록을 돌려준다.
- 표시와 겹치는 제안(앞뒤 0.05초)은 앱이 숨긴다. 표시 규칙이라 표시를 지우면 다시 보인다. 원래 표시를 지우면 그 검색의 제안도 숨는다.
- `template`: 엔진이 실제로 기준으로 쓴 소리 범위. 점 표시는 앞뒤 0.05초 안에서 가장 가까운 두드러진 소리를 고른다(25ms 거리 가중). 사용자가 앱에서 이 소리를 들어 볼 수 있다.
- 알고리즘(`stand-out-v1`, `engine/src/aftertake_engine/similar.py`): 5ms마다 40개 대역(150Hz~20kHz, 로그 간격) 세기(dB, 채널 파워 합)를 잰다. 각 프레임이 바로 앞과 바로 뒤 음악(간격 max(20ms, 길이의 0.75배), 폭 max(60ms, 길이))보다 3dB 넘게 솟은 만큼만 남긴다. 드럼은 앞보다는 솟지만 자기 꼬리보다는 솟지 않고, 칙이나 딸깍은 양쪽보다 솟는다. 80ms 이상이면 ±0.5초 중앙값보다도 솟아야 한다. 이 "솟은 모양"을 곡 전체에 밀어 코사인 유사도를 재고, 겹치지 않는 상위 12곳(유사도 0.55 이상, 솟은 크기가 원래의 1/3 이상)을 낸다. 곡 하나에 0.2~0.4초.
- 기준은 「네가 불행했음 좋겠어」 사본에 일부러 넣은 결함 12개로 쟀다(주변 음악보다 10dB 작게, 점은 최대 30ms 어긋나게). 상위 12개 안에 나머지 11개 중: 칙 같은 40ms 잡음(3~10kHz)과 120ms 금속성 울림은 약 2/3, 3ms 딸깍은 짚은 딸깍이 또렷할 때만. 놓치는 것은 큰 드럼 밑이나 큰 타격 뒤 약 0.1초 안(꼬리가 더 큼)이다. 나머지는 ㅅ·ㅊ 발음, 심벌처럼 같은 식으로 솟는 소리라 사용자가 듣고 뺀다. 점수는 순위일 뿐 확률이 아니다(맞는 곳 대략 0.65~0.95, 다른 소리 0.45~0.8).
- 못 하는 것: 1초보다 긴 표시(긴 잡음 구간. 주변 중앙값이 그 잡음 자체가 되어 솟지 않는다. 다음에 질감 비교로 따로 한다).
- 고정음 찾기(`tone-v1`, 2026-11-21): 고정음 제거 카드가 켜진 표시는 그 카드가 표시에서 찾는 높이(아래 "처리 카드")를 곡 전체에서 찾는다. 8192/1024 STFT를 256프레임씩 나눠 그 높이 ±40칸만 남기고, ±2칸 안의 봉우리가 둘레(±25~200Hz)보다 12dB 넘게 솟은 프레임이 3개(약 64ms) 넘게 이어진 곳이 제안이다(0.1초 안은 한 곳). 점수는 그동안 솟은 평균 dB. 앞뒤에 창 반 길이의 무음을 붙여 곡 처음과 끝의 소리도 본다(제안 구간은 곡 안으로 자른다). 1초 제한이 없다(기준이 소리 모양이 아니라 높이라서). 고정음 제거가 켜진 1초 넘는 표시에서 높이를 못 찾으면 "그 높이에 네모를 그려 대역 마커를 만들거나 1초보다 짧은 마커에서"라고 거절한다(있는 마커에 대역을 더할 수는 없다). id는 `<마커>~<Hz>@<ms>`이고, 알고리즘이나 높이가 바뀌면 옛 id를 물려받지 않는다(뺀 자리가 다른 종류의 제안에 붙어 사라지지 않게). 「언제부터였을까」 0:46 휘파람(5215Hz)에서 0.7초에 0:14, 0:51, 1:23, 2:00, 2:12, 2:25 등을 찾았다. 11-21에 손으로 찾은 0:14, 0:46~47, 1:22, 1:59~2:00, 2:12, 2:27과 같다.
- "+ 마커"는 원래 표시의 대역과 고치는 법(카드, 배음 제한)도 옮긴다(2026-11-21). 카드는 원래 표시에 사용자가 만진 카드나 이펙트 수정본이 있을 때만 그 카드 그대로 옮긴다(기본값 그대로이고 수정본도 없으면 새 표시는 자기 기본값). 기준만큼 줄이기의 고른 반복(`offset`)은 원래 자리의 반복이라 빼고, 새 표시에 대역이 있으면 기준을 앞뒤로, 없으면 다른 반복을 엔진이 다시 고른다. 수정 대상(스템)도 옮긴다(같은 카드를 같은 악기에. 내부 검토). 배음 제한은 원래 표시가 보컬 음높이를 따를 때만 옮기고(다른 악기의 음을 고른 표시면 새 자리에서는 보컬을 따르게 되므로 옮기지 않는다), 배음만은 새 자리에 음높이가 있을 때만 옮긴다. 고정음 찾기 결과에 대역이 없던 원래 표시면 그 높이 둘레를 대역으로 준다(높이의 3%, 10~20Hz, 20Hz 아래로는 내려가지 않게. 58.6Hz 웅 소리에서 ±50Hz가 9Hz부터의 대역을 만들어 엔진이 거절하는 것을 Codex가 재현. 노치가 ±18Hz 남짓이라 ±20Hz면 되고, ±50Hz는 23Hz 옆의 노래 배음도 대역 안의 고정음으로 잡아 깎았다, Grok 재검토). 하나씩 추가하면 바로 수정본을 만들고, "모두 마커 추가"는 옮기기만 한다(12개를 한꺼번에 만들면 숫자 키를 다 쓰고 오래 걸린다. Antigravity).
- `band`: 대역만 고친 후보(`band_only`)의 대역 `[fmin, fmax]`.
- `stem`: 한 악기에서 고친 카드 소리. `{part, name, mag_r, overlap, ok, warn, why}`. `warn`이면 앱이 `why`를 보여 준다.
- `chain`, `cards`: 처리 카드로 만든 후보. `cards: true`는 사용자의 카드 소리로, 표시마다 하나이고 id는 `cards-<mark_id>`로 고정된다(다시 만들 때마다 같은 id·같은 번호, 새 파일. 고른 것이 그대로 따라간다). `cards: false`는 AI 초안이고, 앱에서 "카드로 열기"를 누르면 그 `chain`이 표시의 카드로 복사된다.
- `rendered_mark`(2026-12-20): 사용자 카드 소리(`cards-<mark_id>`)를 만들 때의 마커 `{start, end, fmin, fmax, stem, harmonics, chain}`(`start`/`end`는 0.1 ms까지, `chain`은 `check_chain` 형태, 다른 반복 offset을 채우기 전). 고른 카드 소리의 마커가 그 뒤 0.01초 넘게 옮겨졌거나 대역·스템·배음 제한·하는 일이 다른 카드(`master.chain_signature`: 켜져서 무언가 하는 카드만 견준다)로 바뀌면 `master.stale_chosen_marks`가 오래된 수정본으로 보고, 완성본(`master`)과 내보내기(`export`)는 `--allow-stale`(MCP `allow_stale`) 없이는 거절한다. `rendered_mark`가 없는 옛 카드 소리는 `region`(마커 ± `PAD`)이 지금 마커를 덮지 못할 때만 오래된 것으로 본다. 앱(Mac·Windows)도 같은 규칙으로 다시 열어도 경고를 유지하고, 허용해 만든 완성본에는 `warnings`의 `stale`이 남는다.

**AI가 만든 마커** (`engine/src/aftertake_engine/ai_marks.py`, MCP `add_marks`, 2026-11-23)
- 사용자: "mcp로 ai가 마커를 직접 못만드는 문제". marks.json은 앱만 쓰므로, AI의 마커는 엔진 파일 `ai_marks.json`에 들어가고 앱이 받아 marks.json에 진짜 마커로 넣는다(같은 id, `source: "ai"`).
- 곡 점검이나 비슷한 곳처럼 제안으로 두지 않는다(설계 검토 여섯 곳 모두). 사용자가 대화에서 부탁한 자리이고, 제안으로 두면 받기 전까지 수정본을 붙일 id가 없다(GLM, Antigravity, Grok). 묻지 않은 결과는 지금처럼 제안이다(Codex, Antigravity, DeepSeek, Grok).
- 영수증(`taken_ai_marks`): 마커가 되면 같은 id, 같은 자리의 마커에 합치면 그 마커 id, 받지 않으면 `""`.
  - 마커와 같은 marks.json 쓰기에 들어가서 둘이 갈라지지 않는다(Codex. DeepSeek, GLM, Antigravity, Grok은 marks.json을 먼저 쓰고 app.json에 남기자고 했다).
  - 지우지 않는다. 그래서 사용자가 지운 AI 마커는 ai_marks.json에서 돌아오지 않고, ⌘Z는 앱의 되돌리기에서 돌려놓는다.
  - 영수증이 생긴 항목은 다음 `add_marks`가 ai_marks.json에서 지운다.
- 앱이 받는 때: 0.5초 확인에서 ai_marks.json이 바뀌었을 때(그 확인의 다른 파일을 다 읽은 뒤 맨 끝), 곡을 열 때(마커, 가사, 스템, 수정본을 읽은 뒤), 저장이 멈췄다가 다시 될 때(아래 "앱 화면"의 저장 멈춤). 항목은 하나씩 읽어서, 망가진 항목 하나가 다른 항목을 가리지 않는다.
- 받는 규칙: 마커 id도 영수증도 없는 항목마다 엔진과 같은 검사(시각, 대역, 스템, 종류, 고른 음 없음)를 한다.
  - 맞지 않으면 영수증 `""`. 기본값으로 고쳐 넣지 않는다: AI가 그 id로 이미 수정본을 만들었을 수 있다(Grok, Codex, DeepSeek).
  - 같은 자리(시작과 끝이 각각 10ms 안, 같은 대역(정수 Hz)과 스템, 음표에서 고른 음이 없는 마커)에 마커가 있으면 그 마커에 합친다(영수증 = 그 마커 id). 단 그 항목 id로 만든 수정본이 있으면 합치지 않고 따로 마커가 된다. 합치면 그 수정본이 어느 마커에도 보이지 않는다(코드 검토, Codex, Grok). 합칠지 볼 때 비슷한 곳 찾기와 다른 반복 찾기의 결과는 따지지 않는다. 대기 id로 찾은 것은 합쳐지면 그 id 밑에 남아, 합친 마커에서는 보이지 않는다(Grok 코드 검토).
  - 그 밖은 마커가 된다: 항목의 종류, 메모, 대역, 스템. 강도 보통, 지킬 것 멜로디·박자, 기준 단어는 앱이 계산한다. `created`는 항목 것(읽히면), 상태는 열림. 시간 순서 자리에 넣고 다른 마커의 순서는 건드리지 않는다.
  - M의 같은 자리 규칙은 스템을 보지 않는다(사용자는 마커 화면에서 수정 대상을 바꾼다). AI 마커는 엔진의 `add_marks`처럼 스템까지 본다. 보컬에서 고쳐 달라는 마커가 곡 전체 마커에 합쳐지지 않게 하려는 것이다.
- 받는 동안 열린 마커, 반복, 커서, 듣는 소리, 키보드 초점은 그대로다. 묶음 하나가 ⌘Z 한 번이다(아래 "앱 화면").
- 엔진 쪽 검사, 같은 자리, id, 기다림은 아래 "MCP 도구"의 `add_marks`.

**다른 반복** (`engine/src/aftertake_engine/donors.py`, CLI `aftertake-engine donors <project> <mark_id>`, MCP `find_donors`, 2026-11-21)
- 표시한 가사 줄을 다시 부르는 곳(다른 후렴)을 찾아 기준만큼 줄이기의 기준으로 쓴다. Suno는 반복마다 새로 만들어서 같은 줄도 파형이 같지 않다(「언제부터였을까」 두 후렴의 같은 줄, 150~4000Hz 상관 0.12~0.29). 그래서 대역 세기 흐름으로 맞추고, 크기 기준으로만 쓰지 옮겨 붙이지 않는다(붙이면 들린다).
- 표시의 줄: 표시와 가장 많이 겹치는 줄(점이면 그 줄, 없으면 0.3초 안의 가까운 줄). 반복: 글자 열쇠(`match_units`: 괄호 속 애드리브, 띄어쓰기, 문장부호 뺌)가 같은 다른 줄. 비슷하지만 다른 줄은 쓰지 않는다(짧은 줄이 엉뚱하게 맞는다. Codex, Grok).
- 첫 짐작: 괄호 속 애드리브를 뺀(단어에 붙은 "기다려(oh"도 기다려로) 두 줄의 단어 열쇠가 모두 같으면 같은 단어의 같은 비율 자리, 아니면 부른 구간 안의 같은 비율 자리(한 줄에만 애드리브가 있어도 단어로 맞춘다. 내부 검토). 세기 흐름의 대역은 그 곡의 샘플레이트로 나눈다(Grok).
- 맞추기: 표시 앞뒤 1.5초(표시 ±0.05초는 뺌)의 40대역 세기(5ms)를 짐작 ±120ms(추정 단어가 있으면 ±250ms)에서 상관으로 맞춘다. 대역마다 평균을 빼고 전체 RMS 하나로 나눠, 큰 대역과 작은 대역의 무게가 살고 빈 대역은 아무것도 더하지 않는다. 프레임 사이는 포물선으로. `score`는 그 상관(순위일 뿐). 같은 줄들은 0.71~0.82였다.
- 표시(`flags`): 앞뒤 1초의 12음 크기(채널마다 크기를 더해서, 좌우 반대 위상 소리도 센다. Codex)가 0.75보다 덜 닮거나 다른 이동이 더 닮으면 `key`(다른 조), 앞뒤 1.5초 크기 차가 6dB 넘으면 `level`(다른 편곡), 앞쪽과 뒤쪽을 따로 맞춘 지연이 30ms 넘게 다르면 `timing`(한 지연으로 양쪽이 맞지 않는다. Codex. 맞추기의 가장 좋은 자리가 찾는 범위 끝이어도 붙인다: 참 자리가 그 밖일 수 있다, 내부 검토), 표시 자리에서 표시가 반복보다, 줄의 나머지에서 솟는 것보다 1dB도 더 솟지 않으면 `same`(표시 자리 프레임의 90번째 백분위 빼기 줄 나머지의 중앙값. 대역이 있으면 그 대역들의 모든 칸, 없으면 1~16kHz에서 프레임마다 가장 솟은 대역. 좁은 소리는 많은 대역 중 하나만 올려서, 모든 칸의 백분위로는 같은 소리를 품은 반복을 알아보지 못했다. Grok. 「언제부터였을까」 0:46의 두 반복은 휘파람이 없어 그대로 표시가 없다). 표시가 있는 반복은 뒤에 서고 엔진이 저절로 고르지 않는다. 저절로 고를 때는 `score` 0.5 이상만.
- `offset`은 반복 시각 빼기 표시 시각이고 맞춘 지연이 들어 있다. 표시를 옮겨도 그 차이로 따라가고, 렌더가 ±40ms 안에서 다시 맞춘다. 0.5초보다 가까운 반복은 표시 자신의 앞뒤라 쓰지 않는다(카드 검사와 같은 기준). 렌더의 ±40ms 다시 맞추기로 0.5초 조금 아래가 되면 그 반복 그대로 쓴다(곡 밖으로 나간다고 잘못 거절했다, Grok).
- 점이나 줄 밖에 걸친 표시의 줄은 표시와 줄 사이의 거리로 정한다(0.3초 안). 세기 흐름은 곡 밖을 무음으로 채워 늘 같은 길이로 잰다.
- `donors.json`은 엔진만 쓴다(잠금 안에서 표시마다 바꿔 씀). 사용자가 고른 반복은 앱이 marks.json의 카드에 쓴다. 엔진이 고른 반복은 후보의 `donor`에만 남고 marks.json에는 쓰지 않는다.
- 「언제부터였을까」 0:46 표시: 2절 후렴(+62.29초, 0.737)과 마지막 후렴(+124.86초, 0.726). 첫 후렴의 같은 줄을 마지막 후렴과 맞추면 `level`(18dB)과 `timing`, 곡 끝의 다르게 부른 반복은 `key`, `level`, `timing`이 붙었다.

**처리 카드** (`engine/src/aftertake_engine/chain.py`)
- 순서는 고정(10종): 클릭·칙(`declick`) → 고정음(`tonal`) → 기준만큼 줄이기(`attenuate`, 2026-11-21) → 바탕 잡음(`denoise`) → 치찰음(`deess`) → 쇳소리(`deshimmer`, 2026-12-06 3프레임 지속성·HPSS 타격 링아웃·f0 배음 보호) → EQ(`eq`) → 동적 정리(`dyneq`) → 목소리 온기(`warmth`) → 음정/박자(`pitch`, 2026-12-06, `CardKind` 맨 끝). 카드마다 켜기/끄기와 세기 0~1(pitch는 `cents` ±200, `shift_ms` ±120, `formant` bool 기본 `true` 포함). 세기 0은 처리하지 않는다. 한 악기 전용 스템 카드(`STEM_CARDS`)는 `declick`, `deess`, `deshimmer`, `dyneq`, `warmth`, `pitch` 6종이다.
  - `pitch` 카드는 로컬 분리(`pitch_ok: true`, `sample_locked`) 스템에서만 동작하며(검증 불능 `unknown`·위상/지연 불일치 `unaligned` 스템은 거부) 네이티브 캐시(`AFTERTAKE_NATIVE_CACHE`)의 Signalsmith Stretch C++ 심(`setFormantFactor`/`setFormantBase`, 0-지연) 또는 `python-stretch` 폴백(포먼트 보존 미지원 시 `RuntimeWarning`과 `stem.formant = "unavailable"` 보고)으로 한 음의 높이와 시작 박자를 바꾸고 `audio + (ys - xs)` 파형 재합성으로 믹스에 반영한다(Suno 스템은 위상 차이로 보컬이 겹쳐 들리므로 거절하고, `harmonics`·`keep: ["timing"]` 이동도 막는다). 후보 `intended`에 교정 내역을 남겨 `melody_check`와 `master`가 의도된 교정을 멜로디 변경으로 오인하지 않게 한다. 기준만큼 줄이기를 넓게 깎는 카드들 앞에 둔 것은 기준(앞뒤나 다른 반복의 원본 소리)과 견줄 때 둘 다 손대지 않은 소리여야 해서다.
  - 클릭·칙: STFT(512/128)에서 각 칸이 60~100ms 앞과 뒤의 평균보다 모두 솟은 만큼(문턱 10−6·세기 dB)을 눌러 준다. 짚은 자리 ±60ms 안에서만 한다(주변 드럼은 그대로). ffmpeg adeclick은 40ms짜리 칙을 전혀 줄이지 못해서 쓰지 않는다. 시험 곡 사본에 넣은 칙은 오차가 원래의 10~15%로(중앙값 43%), 깨끗한 자리에 쓰면 변화는 중앙값 −33dB.
  - 고정음(2026-11-21부터 움직이는 노치): 8192/1024 STFT에서 둘레(±25~200Hz, 봉우리 자기 자락은 빼고) 평균보다 12dB 넘게 솟은 봉우리가 표시 구간(짧으면 0.3초)의 30% 넘는 프레임에 있는 높이, 또는 늘 서 있는 높이(옛 규칙: 처리 구간 프레임의 90%에서 6dB, 평균 10dB. 웅·윙 소리. 옛 카드처럼 그 칸을 포함한 ~60Hz 평균과 견준다: 둘레 고리로 재면 떨림 있는 긴 음의 배음과 패드를 늘 서 있다고 보고 12dB씩 깎았다, 내부 검토. 그 높이가 평균 스펙트럼에서도, 프레임 90%에서도(±1칸) 봉우리여야 한다: 82Hz 베이스 음의 자락 칸이 80Hz 아래라서 잡혀 그 음을 깎았고(Grok 재검토), 베이스 줄은 음들 사이 칸이 늘 평균보다 솟아 웅 소리로 잡혔다. 노래 음높이를 알면 배음 보호가 되돌릴 높이(흔들림 없이 긴 음의 배음)는 자리를 차지하지 않고 `cut`에도 적지 않는다: 그 배음들이 세 자리를 채워 휘파람은 보지도 못했다, Grok 재검토)를 최대 3개 찾는다. 오갔다 하는 높이는 솟은 프레임에서만 (솟은 만큼 − 3dB, 최대 12·세기 dB) 깎고, 늘 서 있는 높이는 예전처럼 내내 12·세기 dB. 노치 폭은 그 높이의 선 폭(아래와 위를 따로, 6dB 안의 칸 수 중앙값의 1.5배, 3칸~45Hz. 한쪽에 다른 봉우리가 있어도 반대쪽은 넓어지지 않는다, Grok), 같은 폭의 코사인 자락. 대역이 있으면 대역 안의 높이는 무엇이든 깎는다(사용자의 뜻). 대역이 없으면 늘 서 있는 높이는 1kHz 위와 80Hz 아래(웅 소리)에서, 오갔다 하는 높이는 1kHz 위에서만 찾고(1kHz 아래의 오가는 높이는 베이스 음이다: 노래 음의 반 아래라 배음이 아니라고 보고, 스템이 있으면 베이스 줄을 깎을 뻔했다. 11-22 사본 재측정에서 찾음), 오갔다 하는 높이는 노래 음높이(음표에서 고른 표시면 그 음, 그 밖은 melody.json의 보컬. melody.json이 없어도 고른 음은 그 음의 높이)로 그 음의 배음이 아님이 보일 때만(높이/f0가 정수에서 0.30 넘게 떨어짐, 프레임 중앙값) 깎는다. 곡 자체의 음높이 추정(배음 합)은 "배음 같다"(0.18 안)로 막는 데만 쓴다. 알 수 없으면 남기고, 그중 배음 같지 않은 것(노래 음높이, 없으면 곡 자체 추정으로 정수에서 0.18 이상. 40번째 배음 너머라 거리를 모르면 그대로, Grok 재검토)만 후보의 `tones.left`에 적는다(배음까지 적으면 앱이 노래 배음을 가리켰다, 내부 검토. 0.30으로 자르면 「언제부터였을까」 0:46의 휘파람(곡 자체 추정으로 0.29)이 빠지고 엉뚱한 높이를 가리켰다). 노래 음높이를 알면 노치가 배음의 자락에 닿지 않게 그 프레임에서 깎임을 줄인다(대역이 없으면 노치와 겹치는 배음도. 휘파람이 그친 뒤 음이 바뀌어 배음이 그 높이에 오면 그 배음이 12dB 깎이는 것을 Codex가 재현). 대역이 있으면 그 높이의 선(노치 가운데)은 늘 다 깎고 자락만 배음을 피한다(배음 자락이 0.2~0.4·f0까지 넓어서, 60~120Hz 떨어진 배음 때문에 대역 안 휘파람 깎기가 12dB에서 0~5dB로 줄었다. Grok, 내부 검토). 기본은 늘 꺼짐.
    - 잰 것(「언제부터였을까」 0:46 「은」, 5215Hz 휘파람): 옛 카드는 아무것도 하지 않았다(4초 중 1초만 서 있다). 대역 5150~5280Hz를 주면 5215Hz 대역이 세기 0.5에 −6dB, 1.0에 −10.7dB, 2~8kHz와 200~2000Hz는 그대로. 그 자리의 배음 3727, 4951, 5631Hz는 D#4(311Hz)의 11.93~11.98, 15.83~15.92, 18.0~18.1배였고 휘파람은 16.67~16.77배였다. 그 곡은 스템이 없어 노래 음높이를 몰라서, 대역 없이는 남기고 "그 높이에 네모를 그려 새 마커를 만들고 고정음 제거를 켜면 깎아요"라고 알린다.
    - 곡마다 좁은 고정음이 22~61개 있었다(3~15kHz에서 둘레보다 18dB). 3732.4, 9955.1, 3111.3Hz는 다른 곡에도 같은 높이로 있다. 사용자가 들은 5215Hz는 가장 세지도 잦지도 않았다. 그래서 곡 점검에 넣지 않고(맨 위 몇 개는 대부분 엉뚱한 것), 사용자가 짚은 휘파람에서 같은 높이를 찾는 "비슷한 곳 찾기"의 고정음 찾기로 했다(외부 검토 다섯 곳 모두 동의).
  - 기준만큼 줄이기(2026-11-21, `attenuate`): 표시 구간(점이면 ±50ms. 0.1초보다 짧은 구간을 모두 넓히던 것을 점만으로, Grok) 안에서 각 칸이 기준보다 솟은 만큼 깎는다. 올리지는 않는다. 기준과 6dB 안은 음악으로 두고, 6 + 6dB부터는 기준까지 내린다(RX Attenuate처럼. 그 사이는 일부만), 최대 15·세기 dB, 대역 안에서만. 대역 없이(다른 반복 기준만) 쓰면 8dB, 최대 9·세기 dB, 150Hz 위.
    - 기준 `ref: "near"`(앞뒤): 표시 0.1초 앞과 뒤 0.3초에서 칸마다 90번째 백분위(그 칸이 얼마나 커지는지) 중 큰 쪽. 중앙값이면 이어지는 음의 떨림 배음이 칸을 오가 낮게 잡혀, 떨림 ±0.3반음에서 2.4dB, ±0.5반음에서 10dB 깎였다(내부 검토). 대역이 있어야 쓴다: 노래하는 음절은 자기 자음과 숨이 앞뒤보다 크게 솟아서, 대역 없이 1kHz 위에 걸면 마진 15dB에서도 2~8kHz가 1~4dB 깎였다(「언제부터였을까」 두 곳, 11-21). 처리 구간 큰 소리(프레임 에너지의 90번째 백분위, 표시가 그 구간의 유일한 큰 소리면 표시 자신의 크기)보다 25dB 넘게 작은 쪽은 쉼표로 보고 쓰지 않는다(크기는 에너지로 잰다: 칸 크기의 합으로 재면 여러 칸에 퍼진 잡음이 몇 칸에 모인 모음만큼 커 보여, 조용한 데 홀로 부른 모음을 기준 삼아 15dB 깎았다, Grok 재검토)(4초 중 0.2초인 음절은 백분위가 조용한 쪽이라, 앞뒤 무음을 기준으로 15dB 가까이 깎았다. Grok). 표시 자신의 크기는 표시한 구간 ±20ms의 프레임 중 큰 쪽(90번째 백분위)이다(점이면 짚은 소리. 처리하는 ±50ms로 재면 외딴 소리 둘레의 무음이 섞여 다시 15dB를 깎았다, Codex 재검토. 중앙값이면 긴 표시 안의 짧은 소리가 빠졌다, Grok 재검토). 둘 다 못 쓰면 거절한다.
    - 기준 `ref: "repeat"`(다른 반복): 같은 가사를 다시 부르는 곳(아래 "다른 반복")의 원본을 표시 시계로 옮겨 앞뒤 1.5초의 차이만큼(±6dB) 크기를 맞춘 것. 반복의 표시 구간만 곡 안에 있으면 되고, 그 둘레가 곡 밖이면 무음으로 채운다(견주는 것은 표시 구간뿐. 처음엔 둘레 전체를 요구해서 찾은 반복을 렌더가 거절했다, Codex). 카드의 `offset`(표시에서 반복까지 초)을 렌더할 때 ±40ms 안에서 다시 맞추고(카드와 후보의 chain에는 사용자가 고른 값이 그대로 남는다: 맞춘 0.48초를 적으면 다음 카드 검사에서 거절됐다, Codex 재검토), 없으면 엔진이 가장 잘 맞고 표시가 없는 반복을 고른다(없으면 거절. 고른 값은 후보의 chain에 적는다).
    - 기준은 비교 전에 주변 ±2칸(±47Hz)과, 반복이면 ±2프레임(±21ms)과 ±40센트의 최댓값으로 넓힌다(다른 테이크는 음이 조금 다르고 떨림도 따로라, 넓히지 않으면 40센트 다르게 부른 반복에서 음악이 6.6dB 깎였다. 앞뒤 기준에는 넣지 않는다: 배음 사이의 휘파람을 가린다). 그래서 표시와 똑같은 기준은 아무것도 바꾸지 않고(Codex: 기준만 1/12옥타브 평균으로 뭉개면 같은 기준에서도 3kHz 사인파가 8.6dB 깎였다), 조금 다르게 부른 배음은 깎이지 않는다. 표시 쪽은 칸 그대로 견주고(3칸 평균이라고 적혀 있던 것을 코드에 맞췄다, Grok), 깎는 양은 3칸×3프레임 평활, 양끝 20ms 경사.
    - 대역 안의 좁은 휘파람에는 약하다: 둘레 배음과 비슷한 크기면 기준이 그것을 덮는다(「언제부터였을까」 0:46은 앞뒤에도 휘파람이 있고, 반복으로도 0dB). 그런 소리는 고정음 제거로 고친다.
  - 바탕 잡음: ffmpeg afftdn `nr = 2 + 14·세기^1.5` dB(짧은 노래 구간에서 세게 걸면 목소리를 잡음으로 본다). 지연은 상호상관으로 맞춘다.
  - 치찰음 v2(`deess`): STFT(1024/256)에서 3.4–5.0(구개음 ㅊ/ㅈ)·5.0–7.5·7.5–12 kHz 3개 대역을 활성 150–3000 Hz 목소리 몸통 기준선과 견주며, 한국어 평범한 치경 마찰음 `ㅅ/ㅆ`의 4–7 kHz를 보호하고(>7.5 kHz는 일반 `ㅅ/ㅆ`에서 완만히 제한, 휘파람·극심한 치찰만 깊게 다룸) 비스템 전체 믹스의 넓은 스테레오 하이햇은 Mid 점유율 게이트로 건드리지 않는다. 짚은 자리 ±30ms 안에서만 동작하고 Jongman M1 무게중심 가드로 혀 짧은 소리를 막는다. 기본은 꺼짐이고, 곡 점검의 ㅅ·ㅈ·ㅊ 결과를 받으면 켜진다.
  - 쇳소리(`deshimmer`): STFT(2048/512)에서 300Hz/ERB 폭 평균보다 6dB 넘게 솟은 칸을 3프레임 지속성(`persistence_mask`), 타격 링아웃 보호(`transient_weight`), `f0` 배음 보호(`partial_weight`), 배음 사이 잡음 정리, HF Side 비상관 정리와 함께 다듬는다. 4kHz(대역이 있으면 그 대역 아래 절반, `process`에서는 2kHz) 위.
  - EQ(`eq`): 대역이 있으면 그 대역을, 없으면 6kHz 위를 최대 12·세기 dB 낮춘다.
  - 동적 정리(`dyneq`): STFT(2048/512)에서 200–400 Hz 웅웅거림과 2–6 kHz 거친 자극음(또는 마커 대역)을 국소 이동 중앙값·ERB 돌출 초과분만큼만(transient·노래 배음 보호) 동적으로 낮춘다.
  - 목소리 온기(`warmth`): 노래 `f0`가 있으면 1.5–7.5 kHz 배음 사이 치찰·보코더 잡음을 줄이고, 가산 가능 경로에서는 활성 구간의 140–2400 Hz 2차 배음 온기(`280–4800 Hz`), 로컬 샘플 락 보컬 스템에서는 통과대역 RMS 정규화된 120 ms 미세 부스 반사(`_micro_booth_ir`), 마지막으로 8 kHz 이상 가속도 스파이크 완화(`hf_slew_soften`)를 적용한다.
- 대역이 있으면 모든 카드의 변화 중 대역 안의 것만 남긴다(`x + 대역(y − x)`).
- 배음 제한(`harmonics`, 2026-11-21): 클릭 제거와 고정음 제거를 뺀 카드들의 변화에 8192/1024 STFT 가중을 한 번 더 건다(`y = x + M(y − x)`, `spectral.keep_masked`). 클릭과 고정음은 이미 자리와 높이에 묶여 있고, 배음 사이에 있는 휘파람을 깎은 노치를 마스크가 되돌리면 안 된다(Grok). M은 원곡에서 만든다.
  - 음높이: 음표에서 고른 표시는 표시 구간(0.1초보다 짧으면 가운데 ±0.05초)에서 그 악기의 곡선이 그 음에서 1반음보다 가까우면 곡선(바로 옆 음은 이 음이 아니다, Grok 재검토), 아니면 그 음의 높이(+잰 센트), 구간 밖은 없음. 고정음 제거도 같은 음높이를 쓴다(구간 안에서 곡선을 벗어난 프레임에 보컬을 쓰던 것을 맞췄다, Grok). 그 밖의 표시는 보컬 곡선. 곡 자체의 추정은 쓰지 않는다(엉뚱한 악기의 배음을 고친다. 다섯 곳 모두 같은 의견).
  - `partials`: k·f0마다 반폭 40센트, 단 2칸(한 창의 주엽) 이상, 0.2·f0 이하, 같은 폭의 코사인 자락. 8kHz(대역이 있으면 대역 위) 위는 0. 음높이가 없는 프레임은 0. 마스크 자신의 프레임(21ms 간격)에서 표시 구간 음높이가 하나도 없으면 거절(10ms 간격으로 보던 것은 점 표시를 통과시켜, 가리는 카드가 모두 아무것도 하지 않았다. Grok). 4096 STFT로는 110Hz의 40센트가 2.6Hz라 칸(11.7Hz)보다 좁아, 12dB 깎기가 0.49dB만 남았다(Codex). 그래서 8192와 2칸 하한.
  - `gaps`: 음높이를 아는 프레임은 1 − 배음 자락(8kHz 위는 전부), 모르는 프레임은 바닥(±1/6옥타브 20번째 백분위)에서 4dB까지 1, 8dB부터 0. 즉 스템이 없으면 "약한 바닥 소리만"이다(11-21 「은」의 바람 소리를 고친 방법과 같다). 3프레임 평활.
  - 한 악기에서 고치기(stem)에서는 섞은 뒤의 결과에 건다(클릭 제거가 강도 0보다 크게 켜져 있으면 걸지 않는다: 한 STFT가 모든 스템 카드의 이득을 나른다. 그래도 후보에는 표시의 설정을 적는다. 적지 말자는 Grok과 달리, 그러면 이펙트로 열 때 설정이 없음으로 바뀐다).
  - M은 원곡에서 읽고(클릭·고정음 제거를 거친 소리가 아니라), 대역이 있으면 마스크를 건 변화를 대역으로 한 번 더 거른다(8192 STFT 가중이 대역 밖으로 번지지 않게. Antigravity).
  - AI가 자기 처리로 `add_candidate`에 넣는 것에는 걸리지 않는다(render_chain과 앱의 이펙트에만). 요청문에 적어 AI가 스스로 지키게 한다.
- 렌더: 표시 ±2초를 처리해(잡음 정리가 자리 잡게) ±0.75초만 남기고, 변화는 양끝 50ms에 걸쳐 들어오고 나간다. 그다음 구간 후보로 넣는다(멜로디 확인 포함). 0.2~0.5초.
- 기본 카드(`default_chain`, 앱의 `defaultChain`과 같다): 잡음 문제에서 점이나 0.3초 미만이면 클릭·칙(대역이 있으면 그 안에서), 대역이 있는 긴 구간이면 쇳소리와 EQ, 아니면 바탕 잡음. 다른 문제는 모두 꺼짐. 기준만큼 줄이기는 늘 꺼짐. 세기는 고칠 세기(약하게 0.3, 보통 0.5, 세게 0.8)에 카드별 비율(`START`: 클릭 1, 고정음 0.5, 기준만큼 1, 바탕 잡음 0.6, 치찰음 1, 쇳소리 0.6, EQ 0.6, 동적 정리 0.6, 목소리 온기 0.5, 음정/박자 0.75)을 곱한다.
- 앱: 스위치를 바꾸거나 슬라이더를 놓으면 0.3초 뒤 CLI `aftertake-engine render <project> <mark_id>`를 부른다(marks.json을 먼저 쓴다). 한 번에 하나만 돌고, 도는 동안 바뀐 표시는 끝나고 한 번 더 만든다. 새 소리가 다 읽힐 때까지 이전 소리를 계속 들려준다. 그 표시가 열려 있고 원본을 듣고 있었으면 새 소리로 넘어가고, 다른 고친 소리를 듣고 있었으면 그대로 둔다. 끝나면 "이펙트 수정본 완성 (N번)"이다. N은 그 마커의 수정본 번호이고, 열려 있지 않은 마커면 "마커 M의 이펙트 수정본 완성 (N번)", 10번부터는 "(N번, 숫자 키 없음: 줄을 눌러 들어요)"다(2026-11-23). 실패하면 이전 소리와 카드 설정이 남고 이유를 보여 준다. 카드를 모두 끄면 엔진이 카드 소리를 지운다. marks.json을 읽지 못해 저장이 멈춘 동안에는 만들지 않고(엔진이 파일의 옛 카드로 만들게 된다), 다시 저장되면 그때 만든다(아래 "앱 화면"의 저장 멈춤).

- `session.json`의 `residual`:

**곡 전체 점검** (`engine/src/aftertake_engine/checkup.py`, CLI `aftertake-engine checkup <project>`, MCP `checkup`)
- 찾은 것은 제안일 뿐이다. 소리는 바꾸지 않고 `checkup.json`만 쓴다. 사용자가 "짚기"를 누르면 앱이 보통 짚은 곳을 만들고(문제, 대역, 메모, 카드), 카드가 있으면 바로 만들어 들려준다. 카드를 제안하지 않는 결과는 모든 카드를 끈 채로 시작한다(보통 기본 카드는 대역에 EQ를 걸어 8~16kHz면 고역 깎기가 된다).
- 모든 문턱은 곡을 그 곡 자신과 견준다(그 곡의 다른 ㅅ·ㅈ·ㅊ, 다른 후렴). 밝거나 큰 믹스 자체는 걸리지 않는다.
- 재는 것
  - ㅅ·ㅆ·ㅈ·ㅉ·ㅊ 음절(Suno 정렬의 음절 시각. 없으면 단어의 첫 음절만, 추정 단어는 빼고): 시작 −30~+120ms의 5~10kHz 최대와 +250ms까지의 1~3kHz 최대의 차가 그 곡 치찰 음절의 중앙값보다 10dB 넘게 크고, **그리고** 5~10kHz 자체도 그 곡 치찰 음절보다 3dB 넘게 센 것, 많아야 3곳. 받으면 치찰음 카드(0.4)와 5~10kHz 대역. 두 번째 조건은 Grok이 실제 곡에서 잰 것: 비율만 보면 모음이 작은 후주의 「진짜」(모음 −17dB, ㅈ은 보통 세기)와 「스토리」(모음 −12dB)가 걸린다. 그래서 이 곡은 지금 걸리는 음절이 없다.
  - 계속 울리는 소리: 1~6kHz에서 ±30Hz 이웃보다 10초 구간 프레임의 90% 넘게 6dB 넘게, 평균 8dB 넘게 솟은 주파수가 20초 넘게 떨어진 구간들에 나타나면. 받으면 고정음 카드(0.5)와 ±30Hz 대역. 시험 곡에서는 없었고, 섞어 넣은 3.1kHz 울림(곡 RMS보다 30dB 작게)은 24구간 중 19구간에서 찾았다.
  - 구간 크기: 같은 종류 구간(1절과 2절, 후렴끼리. 숫자를 뺀 이름. "마지막 후렴"은 따로)의 다른 것들 중앙값보다 4dB 넘게 크거나 작은 것.
  - 낮은 소리 좌우: 120Hz 아래에서 좌우 상관이 −0.35 아래이고 낮은 소리가 그 곡의 큰 낮은 소리(90번째 백분위)에서 12dB 안인 0.5초 창이 0.75초 넘게 이어지면. 조용한 잔향 꼬리는 걸리지 않는다. 좌우가 무관한 잡음 4분(세 번)에서 0곳.
  - 소리 잘림: ±0.999 이상이 4샘플 넘게 이어지는 곳(리미터 천장은 그 아래). 20곳이 넘으면 목록 대신 곡 메모 하나.
  - 고음(곡 메모): 장기 스펙트럼이 2~8kHz보다 35dB 낮아지는 첫 주파수가 16kHz 아래이고 그 앞뒤 1kHz에서 12dB 넘게 꺾이면. 알리기만 한다(되살리는 처리는 없다).
  - 곡 끝: 마지막 가사가 파일 끝까지 이어지거나, 마지막 50ms가 −45dBFS보다 크고 앞 1초보다 3dB 넘게 줄지 않았으면.
  - 음정(`melody.json`에 보컬 음높이 곡선이 있고 잴 만한 음이 하나라도 있을 때만. 없으면 "재지 않음". 음과 곡선은 둘 다 곡 시간이고 가사 오프셋은 가사에만 걸린다): 0.2초 넘는 보컬 음의 가운데(30~90%)에서 잰 음높이의 중앙값이 그 음에서 35~90센트 떨어지고, 사분위 폭이 45센트 안(떨림, 미끄러짐 없이 머묾)인 것, 많아야 5곳. 센트는 곡 전체 음의 중앙값(그 곡의 조율)을 뺀 값이고, 그 값이 10센트를 넘으면 설명에 뺐다고 적는다. 구간은 음 고르기와 같고(앞 10ms, 뒤 40ms) 곡 끝에서 자른다. 90센트 넘게 떨어진 것은 잘못 부른 게 아니라 음을 잘못 읽은 것이라 뺀다. 받으면 문제는 멜로디, 그 음(`pitch`, `pitch_part`)과 보컬에서 고치기. 카드는 없다(음정을 바꾸는 처리는 아직 없다). 들으면 음표 줄이 그 악기로 바뀐다. 시험 곡에서 잰 음 410개의 절반이 6센트 안, 30~90센트가 31개, 그중 머문 것 5개(「부계정으로」 −64, 「한심한」 −58, 「정답이」 −48, 「다」 −44, 「자존심에」 +38).
- 넣지 않은 것: 구간마다 재는 2~4kHz 봉우리(시험 곡에서 가장 센 것은 솔로와 후주의 기타였다), 견본 없는 클릭(스네어가 다 걸린다), 쉬머. 쉬머는 목록도 곡 전체 처리도 넣지 않았다. 이 곡에서 쇳소리 카드의 조건이 프레임의 99.8%에서 맞아, 곡 전체에 걸면 늘 조금씩 고역을 깎는 처리가 되고 멜로디 확인(200~2000Hz)으로는 알 수 없다(Grok의 측정, Antigravity와 Qwen도 반대. DeepSeek과 GLM은 8kHz 위 약하게는 찬성). 한 번 만들어 봤을 때 4분 곡에 7초였다. 쉬머가 거슬리는 구간은 짚어서 쇳소리 카드로.
- 절대 자동으로 하지 않는 것: 짚기, 처리, 곡 전체 EQ·고역 깎기·리미터·음량 맞추기, 다른 테이크나 Suno 재생성 호출.

**악기별 소리** (`engine/src/aftertake_engine/stems.py`, CLI `aftertake-engine stems <project> <folder>`, MCP `import_stems`)
- 스템은 Suno의 Get Stems가 만든다(`audio-stems-create`, `two` = 보컬·반주 10크레딧, `twelve` = 12갈래 50크레딧, 갈래마다 두 테이크). 엔진은 Suno를 부르지 않는다. AI가 사용자의 허락을 받고 만들어 받은 뒤 `<part>-<take>.wav`로 저장해 가져온다. 앱의 "보컬·반주로 (10)" 버튼은 AI에게 보낼 말만 복사한다. 2026-11-13 「네가 불행했음 좋겠어」: `two` 10크레딧, WAV 다운로드는 크레딧이 들지 않았다(`requires_credit` 없음).
- **Suno 스템은 원곡을 나눈 것이 아니라 새로 만든 소리다.** 같은 곡에서 잰 것:
  - 길이와 0초는 원곡과 같다. 그런데 몇 구간은 통째로 약 47ms(2257샘플) 늦다(보컬 테이크 2: 41~52초, 131~196초. 테이크마다 구간이 다르다). 따로 만들어 붙인 흔적으로 본다.
  - 구간마다 맞추면 보컬 + 반주가 원곡과 10초 구간 상관 0.74~0.98, 남는 차이 −5.5dB(맞추기 전에는 +0.3dB, 즉 원곡만큼 컸다). 대역별로는 3kHz 아래 0.85~0.97, 3kHz 위 0.3~0.4: 고음은 파형이 다르다.
  - 그래서 원곡에서 스템을 빼는 계산(빼기, `원곡 + 고친 스템 − 스템`)은 쓰지 않는다. 3kHz 위에서 빗을 만들거나 오히려 키운다(Antigravity, Grok, Qwen, DeepSeek 모두 지적).
- 가져오기(`import_stems`)
  - 시간: 대역을 거른 가운데 채널(보컬 300~4000Hz, 베이스 40~200Hz, 나머지 100~8000Hz)로, 2초 블록(1초 간격)마다 ±100ms 안의 지연을 잰다(|r| ≥ 0.4만 믿음). 0.5ms 안의 지연은 같은 것으로 보고, 3초보다 짧은 조각은 앞 조각에 합친다. 바뀌는 곳은 0.25초 단위로 어느 지연이 더 맞는지 보고 정한다. `pieces: [{start, end, lag}]`. 조각마다 옮기고 10ms 크로스페이드로 잇는다.
  - 크기: 위상이 맞으면 대역 파형의 최소제곱, 아니면 대역 에너지(스템이 큰 절반 프레임에서 원곡/스템의 하위 25%). 맞춘 크기로 저장한다(듣기에서 원곡과 비슷한 크기). ±6dB 안에서만 맞춘다(`GAIN_LIMIT`): 12갈래에서 작은 악기(효과음, 현악, 코러스)가 같은 대역의 큰 악기 몫까지 떠안아 ×20~×400으로 올라가, 모두 더한 소리가 원곡보다 18.9dB 컸다. 제한한 뒤 −4.1dB. Suno는 갈래를 곡 안의 크기로 만든다(큰 갈래의 맞춤이 ×0.75~×0.99).
  - 조각 옮기기의 여유(`MOVE_MARGIN` 0.15): 블록이 스템의 평소 지연(블록 지연의 중앙값)에서 벗어나려면 그 지연에서보다 상관이 0.15 넘게 높아야 한다. 베이스는 낮은 대역이 되풀이돼 ±0.1초 안의 다른 자리(4579샘플 등)에 걸렸다(0.41 대 0.38). 바뀌는 곳은 0.25초 블록마다 새 지연이 나은 정도를 뒤에서부터 더해 가장 큰 자리로 정한다(처음 나은 블록 하나로 정하면 조용한 블록 하나에 2.6초 당겨졌다).
  - 판단 `mag_r`: 위상과 상관없이 크기 흐름이 따라가는지. 1/3옥타브쯤의 띠마다 두 에너지 곡선(dB)의 상관을 스템이 소리 내는 프레임에서 재고, 스템이 소리 내는 띠만 그 에너지로 가중 평균한다(다른 악기만 있는 띠가 깎지 않게). `fix`: 곡 전체 `mag_r` ≥ 0.7이고 블록 지연 흔들림 ≤ 5ms. 아니면 듣기만.
  - 테이크: `fix`, `mag_r`, 위상 상관 순으로 나은 것 하나만 쓴다. 평균하지 않는다(서로 맞지 않아 빗이 생긴다). 둘 다의 숫자를 `takes`에 남긴다.
  - 원래 파일 크기가 곡보다 45dB 넘게 작으면 없는 악기(`silent`).
  - 시간은 4분 곡에 스템 4개 18초(대역 거르기의 FFT를 2의 거듭제곱 길이로 늘려서. 처음엔 136초).
  - 시험 곡: 보컬 `mag_r` 0.80, 반주 0.73, 둘 다 `fix`.
  - 12갈래(2026-11-14, 50크레딧, WAV 24개 다운로드 크레딧 없음): 타악기와 목관은 없는 악기(−45, −57dB). 12갈래의 보컬은 `mag_r` 0.57로 듣기만이라, 2갈래의 보컬 테이크를 `vocals-4.wav`로 같이 넣어 테이크 고르기가 그것을 골랐다(0.805, 고치기 가능). 베이스 0.78 고치기 가능. 드럼 0.33, 기타 0.53, 건반 0.33 등 나머지는 듣기만. 4분 곡 25개 파일 102초.
- 한 악기에서 고치기(`render`, 표시의 `stem`)
  - 그 악기 스템의 표시 ±2초에 카드를 건다. 쓰는 카드는 클릭·칙, 치찰음, 쉬머뿐이다(`STEM_CARDS`). AI 초안(render_chain)이 다른 카드를 켜면 거절한다(조용히 빼고 짧은 chain을 남기던 것, Grok. 앱에서는 다른 카드가 흐리게 보인다). 바탕 잡음은 모음까지 끌어내리고, 고정음은 대개 스템이 아니라 마스터에 있고, EQ는 넓은 깎기라 곡 전체에서 한다(Grok, Antigravity).
  - 곡에 넣는 법(`guided`): 스템의 파형이 아니라 이득을 옮긴다. STFT 칸마다 G = |고친 스템| / |스템|(−12dB 아래로는 깎지 않고 1 위로는 올리지 않음), W = 그 칸에서 이 악기의 몫(보컬·반주 두 갈래면 |S|²/(|S|²+|나머지|²), 아니면 min(1, |S|²/|원곡|²)), 원곡을 Y = X·(1 + W·(G − 1))로 줄인다. G와 W는 가운데 채널에서 재고 좌우에 같이 건다(스테레오 상이 움직이지 않게). 바뀐 만큼만 원곡에 더하므로 카드가 아무것도 안 하면 원곡 그대로다.
  - 자리 확인(`check_spot`): 카드가 바꾸는 대역(치찰음 5~10kHz, 쉬머 4~16kHz, 대역이 있으면 그 대역)에서 그 자리의 `mag_r`이 0.6 아래이거나, 스템을 깎은 프레임의 절반 넘게 원곡이 그 대역에서 조용하면(스템에만 있는 소리) 만들지 않고 "곡 전체로 고쳐 주세요"라고 알린다. 0.6~0.8이면 만들고 경고를 붙인다. 곡 전체로 몰래 바꾸지 않는다(하이햇을 지키려고 고른 것이므로).
  - 시험 곡의 ㅅ·ㅈ 6곳: 그 순간 5~10kHz는 70~100%가 목소리라 보컬에서만 고친 것과 곡 전체로 고친 것이 거의 같다(차이 0.5dB 안). 「사진을」은 자리 `mag_r` 0.615로 경고. 하이햇과 겹치는 ㅅ(합성 시험)에서는 곡 전체 치찰음은 하이햇도 2dB 넘게 깎고, 보컬에서만 고치면 1dB 안에서 그대로다. 이 곡은 0.5초 창의 54%에서 5~10kHz의 절반 넘게가 반주라, 쉬머나 클릭을 고칠 때 차이가 난다.
  - 멜로디 확인과 뺀 소리는 그대로다(원곡과 후보를 비교). 후보의 `note`는 "보컬에만: 치찰음 100".
- 듣기(앱): `base·지금 소리 + Σ coef·스템`. 평소에는 base 1, coef 0(원곡이나 고친 소리 그대로). "만 듣기"는 base 0, 고른 악기 1. "빼기"도 원곡에서 빼지 않고 base 0, 나머지 악기 1(Suno의 나머지 스템). 바뀌는 계수는 5ms에 걸쳐 옮겨 가고, 더한 소리는 ±1에서 자른다. 뺀 소리(원곡 − 후보)를 들을 때는 스템을 섞지 않는다.

**완성본** (`engine/src/aftertake_engine/master.py`, CLI `aftertake-engine master <project>` / `export <project> <folder>`, MCP `make_master`). 2026-11-16. 마커마다 고른 수정본을 한 곡으로 합치고, 곡 전체 처리와 음량을 거쳐 발매용 폴더로 내보낸다. 순서는 11-15에 손으로 한 것과 같다: 고른 수정본 → 곡 전체 처리 → 음량. 템포 보정, 커버, 신청서 값은 하지 않는다(그래서 가사 시각은 원본 시계 그대로 맞다).
- 합치기: 고른 수정본마다 **자기 변화만** 더한다. 변화 = (수정본 − 그 기준 소리)를 그 수정본의 `region` 안에서만(구간 수정본은 add_candidate가 기준의 사본에 끼워 넣으므로 구간 밖은 기준과 같다. 전체 길이 파일은 전체. `region`은 1ms로 반올림돼 있어 앞뒤 5ms를 더 본다). 기준 소리는 `base` 후보의 지금 파일, 없으면 원본. 같은 마커의 앞선 시도(고른 것이 그 위에 쌓인 것)는 사슬 어디에 있든 함께 들어간다(A가 마커 1, 그 위의 B가 마커 2, 그 위의 C가 마커 1일 때 C와 B를 고르면 C).
  - 쌓인 두 수정본을 둘 다 고르면(B를 마커 1에, B 위의 C를 마커 2에) x + (B − x) + (C − B) = C로 한 번만 들어간다.
  - 다른 마커의 고르지 않은 시도 위에 만든 수정본(마커 1은 B′를 골랐는데 마커 2의 C는 B 위에)은 C의 자기 변화만 들어가고 마커 1은 고른 대로(B′) 된다. 처음 안은 기준을 모두 끌어오는 것(closure)이었는데, 그러면 B와 B′가 같은 칙을 두 번 고친다(Grok, Qwen). 알림 `base`.
  - 기준이 지워졌거나 다시 만들어진 구간 수정본은 구간 안만 쓰므로 기준의 다른 곳 변화는 들어오지 않는다. 기준의 변화가 그 구간과 겹치면 알림 `remade`. 전체 길이 수정본의 기준이 그렇게 되면 자기 변화를 떼어 낼 수 없어서 만들지 않는다(오류).
  - 끝 처리가 더 길면 곡이 길어지고, 더 짧으면(뒤가 무음) 무음을 0.5초만 남기고 자른다. 원본이 원래 가진 끝의 무음은 그대로 둔다(수정본이 소리를 0.5초 넘게 일찍 끝냈을 때만 자른다).
  - 쌓이지 않은 두 수정본의 자기 변화가 겹치면 둘 다 더하고 알림 `overlap`(시각 포함). 합친 뒤 원본과 멜로디 확인·이음새 점검을 한 번 더 해서 `checks`에 남기고, 하나씩은 괜찮았는데 합쳐서 멜로디가 바뀌면 알림 `combined`.
- 곡 전체 처리(세 스위치 모두 기본 꺼짐): `denoise` = ffmpeg `afftdn=nr=18:nf=-40`, `soften` = `highshelf=f=7500:g=-4.5`, `polish` = 블록 타일링된 0-지연 동적 정리(`dyneq` + Side 6.5–15 kHz ICC 안정화 + HF 가속도 완화, 마커 수정 구간은 150 ms 크로스페이드로 건너뜀). afftdn의 지연(약 1200샘플)은 큰 채널의 가장 큰 4초에서 재서 뺀다(조용한 전주는 지연을 알려 주지 않고, 좌우 반대 위상 소리는 두 채널을 더하면 사라진다). 끝에 0.2초 무음을 붙여 처리한 뒤 잘라서 진짜 꼬리가 처리된 채 남는다. 수정한 곳에도 한 번 더 걸린다(11-15와 같음).
- 음량(기본 켜짐): ffmpeg `ebur128`(BS.1770, 4배 true peak)로 곡 전체 처리 뒤에 잰다. 모드(`loudness_mode`)는 `"gain"`(기본, 리미터 없이 `min(목표 − I, 천장 − 0.05 − TP, +12dB)`), `"true_peak_limit"`(4× 폴리페이즈 5 ms 선행 리미터 + ClipOnly2 안전 클리퍼로 `max_gr_db` 기록), `"loudnorm_dynamic"`(2-pass EBU R128). 기본 목표 −14 LUFS, 천장 −1 dBTP, LRA 11.0 LU. 끄면 이득 0, 24비트에서 잘릴 샘플이 있을 때만 그 아래로 줄인다. 완성본 WAV(24비트)를 다시 잰 값(`after`)과 스트리밍 진단(`diagnostics`: 4배 true peak, crest factor, PLR, 120 Hz 미만 L/R 상관, 3샘플 이상 클리핑 횟수, DC 오프셋)을 함께 남긴다.
- 파일: 설정은 앱이 `app.json`의 `master`에 쓰고, 엔진은 만들 때 marks.json, candidates.json, app.json을 처음에 한 번만 읽어 그 상태로 끝까지 만든다(중간에 바뀐 선택이 소리에는 들어가고 기록에는 빠지는 일이 없게). 엔진은 `master-<id>.wav`를 쓴 뒤 `master.json`을 쓴다(만드는 동안 사용자가 설정을 바꾸면 결과는 바로 "바뀌었어요"가 된다). 한 프로젝트에 한 번에 하나(`.master.lock`, 수정본 등록의 잠금과 따로, 비절단 심볼릭 링크 차단 `file_lock`).
- 최신인지: `master.json`의 `inputs`(마커마다 고른 수정본 id와 파일, 고른 수정본이 쌓인 기준 후보들의 id와 파일(`bases`, 마커 순서대로 사슬을 내려가며 만난 순서, 없는 것에서 멈춤), 설정, 원곡 `audio_sha256`)와 지금 상태를 앱이 같은 모양으로 만들어 비교한다(구 `master.json`에 `audio_sha256`이 없으면 누락만으로 구버전 판정하지 않는다). 카드 수정본은 다시 만들 때마다 파일 이름이 바뀌어 잡힌다. 내보내기도 같은 잠금 안에서 하므로, 내보내는 중에 다른 쪽이 새로 만들어 옛 WAV를 지우지 못한다.
- 내보내기: `<폴더>/<곡 제목>-<날짜>/`(있으면 `-2`, `-3`)에 `<곡 제목>.wav`(완성본 사본), 선택적 Apple 납품용 파일(`export_format` / `--format`: `alac`이면 `<곡 제목>-alac.m4a`, `aac`이면 256 kbps `<곡 제목>-aac.m4a`), `lyrics.txt`(연마다 빈 줄, 제목·크레딧·구간 태그 없음. 11-15 배급사 형식), `lyrics.lrc`(줄마다 시각, 3초 넘게 쉬는 곳에 빈 줄. 제목 줄의 `[`, `]`, 줄바꿈은 공백으로), `lyrics.ttml`(연마다 div, 줄마다 p, 둘 다 곡 기준 시각. 11-15에 보낸 형식이고 Apple 가사 TTML이 이렇게 쓴다. W3C TTML로 엄격히 읽으면 p 시각이 div 시작에 더해진다는 지적이 있었다(Codex). 배급사가 거절하면 div의 시각을 뺀다), `aftertake.json`(master.json에 내보낸 시각, 가사 오프셋, 엔진·ffmpeg 버전), `README.md`(영어, 무엇이 들어갔는지). 가사가 없으면 가사 파일을 만들지 않는다. 연은 lyrics.json의 `stanza`, 없으면 song.md에서 읽고, 그것도 안 되면 구간이 바뀌는 곳에서 나눈다. 가사 시각은 앱의 가사 오프셋을 더하고, 짧아진 끝 뒤의 줄은 자른다. 임시 이름의 폴더에 쓰고 마지막에 이름을 바꿔 반쯤 쓴 폴더가 남지 않는다. 완성본이 없거나 바뀌었으면 먼저 만든다.
- 알림(`warnings`, 앱이 문장으로): `unchosen`(수정본이 있는데 고르지 않은 마커: 원본 그대로), `missing`(고른 수정본이 지워짐), `melody`(고른 수정본의 멜로디 확인이 false), `base`, `loose`(마커 없는 수정본 위에 만든 것: 그 곡 전체 처리는 들어가지 않음), `remade`, `overlap`, `combined`.
- 코덱 미리듣기(2026-11-22, `engine/src/aftertake_engine/codec.py`, CLI `aftertake-engine codec <project>`, MCP `codec_preview`): 완성본 파일을 음원 사이트가 쓰는 압축으로 구웠다 되돌려, 완성본과 같은 자리에서 바꿔 듣는다(RX Streaming Preview, Apple AURoundTripAAC와 같은 방식). 완성본은 바꾸지 않는다.
  - 세 가지. 사이트마다 똑같은 인코딩은 아니고 비슷한 설정이다.
    - Apple Music · AAC 256: Apple 자체 afconvert로 Apple Digital Masters 설정 그대로 만든다(256kbps constrained VBR, 품질 127). 스테레오 곡은 24비트 원본을 그대로 읽는다.
      - 대신 쓰는 것: afconvert가 없거나 실패하면 ffmpeg의 AudioToolbox AAC(같은 인코더지만 16비트로 받는다), 그것도 안 되면 ffmpeg AAC를 쓴다. 32kHz 곡은 afconvert와 AudioToolbox가 모두 256kbps를 거절해 ffmpeg AAC로 만든다(Codex, 내부 검토).
      - 모노 곡은 afconvert가 모노로 두므로 ffmpeg 쪽에서 스테레오로 만든다(16비트).
      - 실제로 쓴 인코더는 `encoder`에, 실패한 것과 까닭은 `tried`에 남긴다. 프로그램이 아예 시작되지 않아도(없는 경로) 실패로 적고 다음 것으로 넘어간다(Codex 재검토).
    - YouTube · Opus 128: libopus VBR, 48kHz. YouTube Music 보통과 같고, MV(대개 130kbps 안팎)보다 조금 거칠다.
    - Spotify · Vorbis 96: libvorbis, 44.1kHz. 앱의 보통 음질이다. 높음 160과 무손실은 이보다 깨끗하다.
    - 국내 사이트의 AAC 320과 FLAC은 Apple 줄보다 깨끗하다.
  - 샘플레이트
    - 완성본 그대로 둔다(Apple은 48kHz 원본을 48kHz AAC로 둔다).
    - Vorbis만 Spotify처럼 44.1kHz다.
    - 48kHz 넘는 곡은 48kHz로 압축한다. 여기 AAC와 Vorbis 인코더가 96kHz를 거절한다(Codex).
    - 모노 곡은 스테레오로 압축한다. 사이트가 스테레오로 보내고, AAC 256은 모노 비트레이트가 아니다.
  - 되돌리기
    - ffmpeg가 컨테이너의 시간 정보(MP4 edit list, Opus pre-skip, Vorbis granule)로 앞의 지연을 뺀다.
    - 상호상관은 확인만 한다. 찾은 어긋남은 0에서보다 상관이 0.1 넘게 좋을 때만 옮긴다. 되풀이되는 소리는 한 주기 옆에서도 똑같이 맞기 때문이다(Codex 실험에서 같은 신호가 +2880샘플로 나왔다).
    - 상관은 좌우 채널을 따로 재서 더한다. 섞으면 좌우가 반대 위상인 곡은 신호가 사라진다. 재는 구간도 두 신호가 모두 덮는 곳에서 고른다. 그러지 않으면 1샘플 짧은 디코드는 확인을 건너뛰었다(Codex).
    - 서로 겹치지 않는 가장 큰 구간 셋(4초씩, 짧은 곡은 0.1초까지 줄여서)의 상관을 더한다. 구간마다 음이 다르면 한 주기씩 떨어진 메아리는 서로 맞지 않는다.
    - 가장 좋은 봉우리와 0.5% 안으로 맞는 봉우리들 가운데 0에 가장 가까운 것을 본다. ±0.2ms(48kHz에서 10샘플) 안이면 컨테이너의 시간 그대로다. 코덱의 위상이 낮은 음의 봉우리를 한두 샘플 옮기는데(Opus가 80Hz 음에서 −2), 그건 지연이 아니고 쫓으면 차이 듣기만 흐려진다(Grok).
      - 다만 0과 함께 한 주기씩 떨어진 봉우리도 동률이면, 길게 끄는 음이 꼭 몇 주기 늦은 디코드도 맞아 보인다. 그때는 그 봉우리들을 2차 차분의 정규화한 상관으로 견준다. 그 구간에 든 타격음이나 숨이 진짜 자리를 크게 가려 주는데(진짜 1.0, 메아리 0.002), 한 후보가 0.5% 넘게 이길 때만 따른다. 같으면 컨테이너의 시간 그대로다(Grok 마지막 재검토). 동률 봉우리가 64개를 넘으면(평평한 상관) 증거가 없어서 하나씩 재지 않는다. 재면 무음에 가까운 곡에서 수십 초가 걸린다.
    - 그보다 멀고 봉우리가 하나뿐이면, 0에서보다 상관이 0.1 넘게 좋을 때 옮긴다.
    - 그보다 멀고 봉우리가 여럿이면(길게 끄는 음이 한 주기씩 떨어진 자리마다 맞는다), 몇 주기 어긋났는지 가릴 수 없다. 옮기지 않고 그 인코더를 "시간을 맞출 수 없음"(`misaligned`)으로 빼고 다음 인코더로 넘어간다. 틀린 주기로 옮긴 미리듣기보다 빠진 미리듣기가 정직하다. 실제 코덱은 컨테이너가 시간을 맞춰 늘 0으로 돌아왔다.
    - 비탈이 아니라 봉우리끼리 견주는 것은, 0.5% 안의 비탈에서 고르면 900샘플이 899로 1샘플 어긋났기 때문이다.
    - 지나온 길:
      - 처음에는 가장 큰 구간 하나에서 가장 큰 값을 골랐다. 한 음이 길게 나는 곳에서 주기마다 똑같이 맞는 자리 중 가장 먼 것을 골라, 100샘플 늦은 디코드가 −2300으로 옮겨져 50ms 늦은 채 저장됐다(Grok).
      - 다음에는 0에 가까운 쪽만 골랐다. 그러자 타격음 하나가 섞인 긴 음이 700샘플 늦은 것을 한 주기(600) 접어 100으로 옮겼고, 앞이 51ms 빠진 디코드도 −48로 읽혀 짧다는 검사를 통과했다(Codex 재검토).
      - 그다음 동률 봉우리를 2차 차분(날카로운 소리를 무겁게)으로 다시 견줘 봤다. 12kHz 배음이 있는 긴 음은 2차 차분에서도 다시 동률이 되어 같은 접힘이 났다(Codex 마지막 재검토). PHAT(스펙트럼을 평평하게 하는 상관)은 좁은 대역의 소리에서 빈 대역의 잡음을 키워 엉뚱한 봉우리를 골랐다. 그래서 가릴 수 없을 때는 옮기지 않기로 했다.
    - 남는 한계: 곡 내내 한 음만 길게 나면, 늦게 돌아온 디코드는 옮기지 못하고 빠진다(`misaligned`). 그 음이 꼭 몇 주기 늦고 재는 구간에 날카로운 소리가 없으면(또는 높은 배음이 그것을 덮으면) 맞는 것으로 보여 그대로 쓰인다. 소리로는 가릴 수 없는 어긋남이다.
    - 끝에 덧붙은 샘플(aac_at은 +128)은 자른다.
    - 완성본을 덮지 못하는 부분이 50ms를 넘으면(앞이 빠졌거나 끝이 짧으면) 그 압축은 빼고 알린다(`short`). 그보다 짧으면 코덱의 프레임 차이로 보고 무음으로 채운다. 예전에는 끝만 셌는데, 앞이 55ms 빠진 디코드는 무음을 붙여 통과했다(Codex).
    - 실제로 압축된 레이트와 채널 수를 압축 파일에서 다시 읽어 `stream`에 남긴다.
  - 재는 것
    - 샘플 피크(`peak_db`).
    - 0dBFS를 넘는 샘플과 그 위치: 0.1초 안은 한 곳으로 묶어 처음 20곳을 적고, 모두 몇 곳인지(`count`)도 적는다. 16비트로 푸는 재생기는 여기서 잘린다. 위치는 [시작, 끝)을 소수 여섯째 자리까지 적는다. 1ms로 반올림하면 한 샘플짜리 넘침이 [1.0, 1.0)이 됐다(Codex).
    - true peak(`tp`, ffmpeg ebur128): 0.0 이상이면 샘플 사이에서 잘릴 수 있다고 알린다. 0.1dB로 반올림된 값이라 −0.05까지 함께 걸린다.
    - 파형 SNR은 투명도를 말해 주지 않아서 적지 않는다(Grok).
  - 파일
    - 되돌린 소리는 `codec-<preset>-<id>.f32`(머리 없는 float)다. WAV에 앱 캐시까지 두면 셋에 480MB라, 앱이 파일을 그대로 맵해서 240MB로 줄였다(Codex, Antigravity).
    - 완성본 잠금 안에서 처음부터 끝까지 만든다. 새 완성본이 중간에 파일을 지우거나, 끝난 뒤 옛 완성본의 미리듣기를 써넣는 일이 없게 하려는 것이다.
    - 소리를 다 쓴 뒤 `codec.json`을 쓰고, 그다음 옛 소리를 지운다. 하나도 못 만들면 있던 미리듣기는 그대로 둔다.
    - 쓰다가 멈추면(디스크가 차거나 중단되면) 반쯤 쓴 `.codec-*.tmp`를 지운다. 신호로 죽어 남은 것은 다음 미리듣기나 새 완성본이 쓸어 낸다(내부 검토).
    - 소리를 쓴 뒤 재기나 `codec.json` 쓰기가 실패하면 이번에 쓴 소리를 지우고, 있던 미리듣기는 그대로 둔다(Grok).
    - 이번에 쓸 파일은 쓰기 전에 목록에 올려, 이름을 바꾼 바로 뒤에 멈춰도 지울 수 있게 한다. 지울 때는 지금 `codec.json`(`master.json`)이 가리키는 파일은 남긴다. 그 기록의 이름 바꾸기가 끝난 바로 뒤에 멈추면, 예전에는 기록이 가리키는 소리를 지웠다(Codex 재검토).
    - 다 만든 뒤의 청소는 할 수 있는 만큼만 한다. 지울 수 없는 남은 파일 하나(옛 완성본 WAV, `codec.json`, 남은 임시 파일) 때문에 이미 끝난 작업을 실패로 알리지 않는다. 지울 수 없는 `codec.json`이 남으면 그것이 가리키는 소리도 남긴다. 그 미리듣기는 다른 완성본의 것으로 보여 쓰이지 않는다(Codex 재검토).
    - `codec.json` 자리에 읽을 수 없는 것(폴더)이 있어도 이번에 쓴 소리를 치우고 원래 오류를 알린다(Codex).
    - 하나도 못 만들었을 때 오류는 서비스를 까닭별로 묶어 말한다: "이 컴퓨터에 인코더가 없음 (YouTube, Spotify)", "압축 실패 (Apple Music)", "소리가 짧게 돌아옴", "시간을 맞출 수 없음"(Grok, Codex).
    - 새 완성본을 만들면 `master.json`을 쓰고 옛 WAV를 지운 뒤, `codec.json`과 `codec-*`를 모두 지운다. 옛 완성본의 미리듣기는 새 완성본과 같은 자리가 아니기 때문이다. 그사이에는 `master_file`이 이미 다른 파일이라 미리듣기는 최신이 아니게 보인다.
    - 처음에는 `master.json`을 쓰기 전에 지웠는데, 그 쓰기가 실패하면 옛 완성본은 남고 그 미리듣기만 사라졌다(Codex). 지금은 쓰기가 실패하면 새 WAV를 지우고, 옛 완성본과 미리듣기를 그대로 둔다.
  - 최신인지: `master_file`이 지금 완성본 파일과 같고 `recipe`가 엔진의 것과 같으면 최신이다. 앱도 같은 recipe 번호를 갖고 있어(`CodecFile.currentRecipe`) 지난 recipe의 미리듣기는 틀지 않고 "만들기"를 보인다(Grok). 두 번호는 함께 바꾸고, 엔진 테스트가 Models.swift를 읽어 같은지 본다. 지금은 2다. 인코더 차례와 시간 맞춤이 바뀌어, 그전에 만든 미리듣기(32kHz 곡에서 Apple이 빠진 것 등)가 최신으로 쓰이지 않게 올렸다(Codex 재검토). 선택이나 설정이 바뀌어 완성본이 "바뀌었어요"가 되어도 파일은 그대로라, 미리듣기는 그 파일의 소리로 남는다.
  - 내보내기: 내보내는 완성본 파일로 만든 미리듣기가 있으면 `aftertake.json`의 `codec_preview`(그 `recipe`와 함께)와 README의 "Codec preview"에 잰 값을 적는다. 다른 파일의 미리듣기면 아예 적지 않는다(키도 없다). recipe가 지난 것이라도 그 파일의 숫자라 적는다(Codex). 압축한 소리는 넣지 않는다.
  - MCP: `codec_preview`는 확인, 만들기, 답을 한 잠금 안에서 한다(`codec.ensure`). 둘이 동시에 부르면 둘 다 인코딩했고, 그사이 새 완성본이 들어오면 `null`을 돌려줬다(Codex). `get_project`의 `master.codec`은 같은 답에 적힌 완성본 파일을 기준으로 최신인지 말한다.
  - 「언제부터였을까」 사본(−14.7 LUFS, −1.0 dBTP, 천장에서 멈춤)
    - true peak: AAC 256 −1.0, Opus 128 −0.7, Vorbis 96 −0.5 dBTP.
    - 0dBFS를 넘은 샘플은 없었다.
    - 세 가지를 만드는 데 7.5초 걸렸다.

### Suno 파일을 한 번에 가져오기 (2026-12-13)

- 시작 화면과 파일 메뉴의 노래 가져오기에서 전체 믹스와 스템, MIDI 파일을 함께 고르거나 창에 놓는다. Finder가 여러 파일을 보내면 모두 받은 뒤 한 번만 실행한다. Suno ZIP은 경로와 크기 검사를 거쳐 임시 폴더에 풀고 곡 폴더에서는 바로 밑의 파일과 스템·MIDI 하위 폴더를 읽는다. 원본을 옮기거나 고치지 않는다.
- 새 곡에는 전체 믹스가 있어야 한다. `audio.wav` 같은 표준 이름, 스템의 공통 제목과 같은 파일, `Full Mix`·`Master` 같은 이름을 먼저 찾는다. `Title - Drums.wav`, `Title_Vocals.wav`, `Title (Vocals).wav`, `vocals-1.wav`는 스템이다. 스템 옆에 정체가 불분명한 파일만 있으면 길이로 추측하지 않는다. 전체 믹스를 `audio.wav`로 넣거나, 열어 둔 노래에 스템을 붙이거나, 비트에서 MIDI를 가져오도록 안내한다. 결과의 `mix`, `stems`, `midi`, `skipped`로 선택한 믹스와 파트, 건너뛴 파일을 구분한다. 앱에서는 건너뛴 이름을 알림에 표시한다.
- 노래를 열고 스템과 MIDI만 놓으면 그 노래에 붙인다. **파일 → 스템 가져오기…** 또는 자세히 고치기의 스템 칸에서 폴더·ZIP·여러 파일을 고르면 현재 곡의 스템을 교체한다. 이때 ZIP에 전체 믹스가 있어도 원곡과 마커는 그대로다. 전체 믹스까지 있는 묶음을 그냥 놓으면 새 곡을 만든다.
- 엔진이 스템을 먼저 맞추고 남긴 테이크를 기준으로 `.mid`와 `.midi`를 읽는다. 같은 파트의 테이크가 여러 개면 오디오와 같은 번호를 우선하고 나머지 이름을 알린다. 파트에 맞는 파일은 스템의 시간 보정을 따르고 독립된 다트랙 MIDI는 곡 시간으로 읽는다. **파일 → MIDI 가져오기…**(⇧⌘I)는 MIDI만 읽는다. 노래에서는 엔진이 `stems.json`, `midi/manifest.json`, `melody.json`을 쓴다. 쉬운 화면에서 파형을 끌어 표시하는 방법은 그대로다.

**음표** (`engine/src/aftertake_engine/melody.py`, `midi.py`, CLI `aftertake-engine melody <project>` / `midi <project> <folder>`, MCP `import_midi`). 음표로 소리를 바꾸지는 않는다. 음표를 눌러 짚을 수는 있다(아래 "음 짚기").
- 두 가지 출처
  - Suno MIDI(`source: "suno"`): AI가 남긴 테이크의 스템 clip(`get_project`의 `stems[].clip_id`)을 Suno MCP `audio-midi`로 옮기고 `<part>.mid`로 저장해 `import_midi`로 가져온다. Premier 요금제에서만 되고, Get Stems로 만든 스템은 무료다(곡 전체는 10크레딧이라 묻지 않고 하지 않는다). 2026-11-14 보컬 스템 하나를 옮겨 보니 크레딧 사용 0, 바로 `ok`. 화음(건반, 기타)도 음표가 나온다.
  - 음높이 재기(`source: "pitch"`): MIDI가 없으면 보컬과 베이스는 엔진이 스템에서 직접 잰다. YIN(10ms마다, 보컬 70~1100Hz 30ms 창, 베이스 30~400Hz 60ms 창), 주기성 0.2보다 깨끗하고 그 악기의 큰 소리에서 35dB 안인 프레임만. 5프레임 중앙값, 한 프레임만 옥타브 튀면 접는다. 0.6반음 넘게 4프레임 머물면 새 음, 음절 사이 6dB 넘게 꺼지면 새 음, 80ms보다 짧으면 버린다. 음은 가운데 60%의 중앙값을 반올림하고 차이를 `cents`로 남긴다. 4분 곡 보컬 2초.
  - 보컬은 출처와 상관없이 잰 음높이 곡선(`contour`, 10ms마다, 없는 곳 null)도 남긴다. 미끄러짐과 떨림이 보인다.
  - 드럼, 타악기, 효과음은 음표를 만들지 않는다(MIDI의 드럼 트랙도 뺀다).
- 시간: Suno MIDI는 Suno가 만든 스템의 시간이다. 스템을 맞출 때 쓴 조각(`pieces`)대로 옮긴다(조각마다 `lag`만큼 앞으로). 시험 곡 보컬에서 MIDI 음 시작은 잰 음 시작보다 36ms 이르고, 늦게 만들어진 구간(41~52초, 131~196초)도 옮기면 32ms로 같았다. 옮기지 않으면 +2ms로, 다른 구간과 38ms 어긋났다.
- 두 출처 비교(시험 곡 보컬, Suno MIDI 440음): 같은 반음 83%, 옥타브 차이 11음. 음 수는 가사 글자 수와 거의 같다(10글자 줄에 10음). 조성은 E♭ 장조로 나온다(E♭, F, G, B♭, C가 대부분). Suno MIDI는 박자 격자에 맞춰 정리되어(이 곡은 약 0.22초 간격) 잰 음 시작보다 30~40ms 이르다(잰 쪽은 음높이가 또렷해진 뒤라 늦게 잡히기도 한다). 그래서 앱에 "박자에 맞춰 정리돼서 조금 이르거나 늦을 수 있어요"라고 적는다.
- 새 Suno 스템을 가져오면 예전 스템 기준 MIDI만 지우고 다시 잰다. 독립된 곡 시간 MIDI는 남긴다.
- 음 짚기: 음표를 한 번 누르면 그 음의 시간이 골라지고 그 자리로 간다(글자색 테두리). 그 상태에서 M을 누르거나, 음표를 두 번 누르면 짚는다. 짚은 음에는 표시 색 테두리가 남고, 그 음을 다시 누르면 그 짚은 곳이 열린다(같은 음을 두 번 짚지 않는다). 다른 곳을 고르면 고른 음은 풀린다(고른 시간이 그 음일 때만 음이 따라간다). 오른쪽 짚은 곳에 "음 보컬 D#4"(다른 악기를 보고 있으면 "음표 보기"), AI에게 보낼 말에 "음: 보컬의 D#4 한 음".

**주파수 대역** (`engine/src/aftertake_engine/bands.py`)
- `split_band`: 0위상 FFT 마스크(대역 안 1, 경계 밖 1/6옥타브 올림 코사인)로 대역과 나머지로 나눈다. 대역 + 나머지 = 원래 소리.
- `extract_region`은 대역이 있는 표시면 대역만 남긴 파일(`band_path`)도 쓴다. AI는 그 파일을 고쳐 `add_candidate(band_only=true)`로 넣는다.
- `band_only`: 지연은 기준 소리의 같은 대역과 맞춰 잰다. 그다음 고친 대역과 원래 대역의 **차이만** 다시 대역으로 걸러 기준에 더한다(y = x + 대역(고친 것 − 대역(x))). 그래서 아무것도 안 고치면 원래와 같고, 처리가 대역 밖에 만든 소리(배음, 페이드의 퍼짐)는 들어오지 않는다.
- 비슷한 곳 찾기는 대역이 있는 표시면 그 대역 안의 띠(최소 2개)만 비교한다.
- 앱의 "이 대역만 듣기"(`B`)는 재생 경로 끝의 AVAudioUnitEQ다. 대역 아래쪽에 고역 통과 2단, 위쪽에 저역 통과 2단(한쪽 24dB/옥타브)을 엔진과 같은 1/6옥타브 바깥에 둔다. 원본, 고친 소리, 뺀 소리 모두 같은 필터로 듣는다. 표시를 바꾸거나 네모가 사라져 대역이 없어지면 저절로 꺼진다.

- `session.json`의 `residual`: 앱이 고친 소리 대신 "뺀 소리"(원본 − 고친 소리)를 들려주는 중이면 true.

규칙
- 파일마다 쓰는 쪽은 하나다. 쓰기는 임시 파일 → rename. 후보는 WAV를 먼저 쓰고 JSON을 마지막에 쓴다. 앱은 JSON이 가리키는 WAV가 있을 때만 읽는다.
- `session.json`은 정지, 이동, 선택, 소스 전환, 마커 열고 닫기 때만 쓴다(재생 중 매 프레임 쓰지 않음). `pid`로 앱이 살아 있는지 엔진이 확인한다. 앱이 꺼져 있으면 선택은 오래된 정보다. 앱이 살아 있어도 다른 곡을 열었거나 꺼지는 중이면 `open`이 false다(다른 곡으로 옮겨도 옛 곡의 session.json에는 살아 있는 pid가 남는다. Antigravity, Codex). 다른 곡을 고르다 그 곡을 열 수 없으면 보이던 곡은 그대로 열린 채다(새 project.json을 먼저 읽는다. Grok).
- Claude가 고칠 대상은 표시(mark)다. 선택 구간은 사용자가 듣고 있는 곳일 뿐이다. 표시가 없는 곳을 고쳐 달라고 하면 AI가 `add_marks`로 표시를 만든다(엔진은 marks.json을 쓰지 않는다).
- marks.json이 있는데 읽히지 않으면 앱은 그 파일에 쓰지 않는다. 쓰기 직전에도 다시 읽어 본다. 예전에는 빈 목록으로 읽고, 다음 저장이 모든 마커 위에 빈 목록을 썼다(아래 "앱 화면"의 저장 멈춤).
- 템포 보정처럼 시간축 자체를 바꾸는 처리는 v0 범위 밖이다. 나중에 후보에 `time_map`(원본 시각 → 후보 시각 기준점 목록)을 붙여, A/B 전환 때 같은 음악적 위치로 옮긴다.

**언어** (2026-11-14). 앱은 한국어, 영어, 일본어, 중국어(간체)로 보인다. 맥의 언어를 따르고(앱별 언어 설정도 된다), 그 밖의 언어면 영어. 어떤 시스템 언어에 어떤 언어를 보이는지는 `contract/cases/language-resolution.json`에 있고 맥과 Windows가 같이 따른다(`zh-Hans-HK`처럼 간체라고 적힌 것은 지역과 상관없이 간체, 번체는 영어).
- 앱 안에서 고르기 (2026-12-20): 설정 › 언어, 시작 화면의 지구본 단추, 보기 메뉴의 언어에서 `시스템 설정 따르기`·한국어·English·日本語·简体中文을 고른다(언어 이름은 늘 그 언어 글자로). 고른 값은 UserDefaults `appLanguage`에 두고, 이 앱의 `AppleLanguages`에도 써서(시스템 설정 따르기면 지운다) macOS가 다음 실행 때 그 언어로 연다. 실행 중에는 언어를 바꾸지 않는다(`.environment(\.locale)`로 바꾸면 `String(localized:)`, AppKit 메뉴, Sparkle 창이 옛 언어로 남는다). 그래서 화면 언어와 다르면 `언어를 변경할까요?`(지금 다시 열기 / 나중에)를 묻고, 지금 다시 열기는 편집을 모두 저장한 뒤 새 인스턴스를 열고 이 앱을 끝낸다. XCTest, 디버그·스크린샷 실행, `AFTERTAKE_SCRIPT`에서는 다시 열지 않고, `.app`이 아닌 실행(`swift run`)은 상태줄로 다시 열라고만 알린다. 엔진의 `AFTERTAKE_LANG`은 고른 언어(시스템 설정 따르기면 지금 보이는 언어)다.
- 첫 실행 언어 선택: 처음 여는 앱(언어 선택·투어를 본 적 없고 프로젝트가 없음, 디버그·테스트 실행 아님)은 투어 전에 `언어 선택 · Language · 言語 · 语言` 창을 띄운다. 지금 보이는 언어가 골라져 있고, 단추(시작하기/Continue/はじめる/开始)와 안내는 고른 언어로 바로 바뀐다. 맥이 어차피 고를 언어를 고르면 `시스템 설정 따르기`로 둔다(나중에 시스템 설정을 바꾸면 따라가게). 다른 언어면 저장하고 다시 연다.
- 앱 글자: 한국어 문장이 그대로 키다. `app/Localizable.xcstrings`(String Catalog, 원어 ko)에 언어별 번역이 있고, `scripts/sync-strings.sh`가 Xcode처럼 컴파일러(`-emit-localized-strings`)에게 쓰이는 글자를 받아 `xcstringstool sync`로 카탈로그를 맞춘다. 번역은 `app/translations.py`(키 → 영어, 일본어, 중국어)에 쓰고 `scripts/apply-translations.py`가 카탈로그에 넣으며 자리표(`%@`, `%lld`, 위치 지정 `%1$@`)가 키와 같은지 본다. `build-app.sh`는 둘을 돌린 뒤(번역 안 된 글자가 있으면 경고) 카탈로그를 언어별 `.lproj`로 컴파일해 넣는다. Info.plist의 기본 지역은 `en`이라 다른 언어는 영어로 떨어지고, 한국어는 빈 `ko.lproj`로 키(한국어)를 그대로 쓴다.
- SwiftUI의 글자(`Text("…")`, `Button`, `.help`, `LabeledRow`)는 저절로 찾는다. 문자열 변수, 상태줄, 타임라인에 그리는 글자, AI에게 보낼 말은 `String(localized:)`. 같은 한국어가 두 뜻이면 키를 따로 둔다(문제 종류 `mark.kind.other`는 "그 외", 악기 `part.guitar`는 "기타").
- 한국어 조사가 바뀌는 자리(받침에 따라 이/가, 을/를)에 변수를 두지 않는다. `「속에」 음이`, `1절 구간이`처럼 조사가 고정된 말을 붙인다(DeepSeek, Qwen).
- 엔진이 파일에 쓰는 글: 곡 점검 결과마다 `msg: {key, args}`(키 목록은 `checkup.py` 머리말). 앱이 `FindingText`로 그 언어의 문장을 만들고, 모르는 키면 엔진의 한국어 `title`/`detail`을 쓴다(AI와 옛 앱용으로 계속 쓴다). 한 악기 고치기의 이유는 `why_key`(silent, differs, close). 악기 이름은 `part`, 구간 이름(1절, 후렴 …)은 가져올 때의 한국어 이름에서 앱이 바꾼다. 곡의 가사와 곡이 직접 붙인 구간 이름은 그대로.
- 엔진 오류: 앱이 엔진 명령을 돌릴 때 `AFTERTAKE_LANG`(앱의 언어)을 주고, 엔진은 `messages.py`의 표로 그 언어 문장을 쓴다. 표에 없으면 한국어. AI와 CLI는 한국어. 앱이 엔진 출력에서 찾는 글(`프로젝트: `, `모두 꺼서`)은 기록 줄이라 바꾸지 않는다.
- AI가 붙인 고친 소리 이름과 메모는 AI가 쓴 말 그대로다. 엔진의 기본 이름(`카드로 고친 소리`, `AI 초안`)과 카드 설명은 앱이 바꾼다.

## MCP 도구 (엔진, stdio)

| 도구 | 하는 일 |
|---|---|
| `list_projects()` | 프로젝트 목록 |
| `get_project(project)` | 제목, 오디오 절대 경로, 줄 시각, 표시(`get_marks`와 같다: 앞뒤 단어, `number`, `source`, 받지 않은 AI 마커), 후보(마커별 `number`. 파일에 아직 없어도 뒤채움 번호로 보이고, 옛 `slot`은 뺀다. 사용자가 보관한 것은 `archived: true`), 앱 상태(`app_session`: session.json에 `open_mark_number`와 `caps`를 더한 것) |
| `get_marks(project, status?)` | 표시. 각 표시에 안쪽과 앞뒤 단어를 붙여 준다. `number`: 마커 N(앱 목록의 자리, 거르기 전에 센다. 앞에 마커가 생기면 바뀐다). `source`: `add_marks`로 만든 것은 `"ai"`. 앱이 아직 받지 않은 AI 마커는 맨 뒤에 `pending: true`, 번호 없이(`status`가 없거나 `open`일 때). `status`: `open` / `resolved` / `requested` |
| `get_requests(project?)` | 부탁받은 표시(열려 있고 `requested`가 있는 것). 모든 프로젝트를 훑고, 표시마다 마커 N(`number`), 후보 수와 부탁 이후 후보 수를 붙인다(보관한 것은 세지 않는다). 사용자가 "부탁한 곳 고쳐 줘"라고 하면 쓴다 |
| `get_lyrics(project, start?, end?)` | 구간 안 단어와 시각(앱의 가사 오프셋 반영) |
| `get_selection(project)` | 앱의 선택 구간, 재생 위치, 듣는 소스, `app_running`. 2026-11-23부터 `open_mark`(열린 마커 id. 말없이 "3번 수정본"이라고 하면 이 마커의 3번)와 `open_mark_number`(그 마커 N), `open`(앱이 이 곡을 열어 둠), `caps`(이 빌드가 받는 것. 옛 빌드는 `[]`) |
| `extract_region(project, mark_id \| start,end, pad, candidate_id?)` | 구간을 잘라 WAV로. 돌려준 `offset`을 그대로 `add_candidate`에 넘긴다. 대역이 있는 표시면 `band`, `band_path`(대역만)도 준다 |
| `add_candidate(project, file, label, mark_id?, note?, offset?, align, xfade_ms, base_candidate_id?, group?, strength?, band_only?)` | 후보 등록. 지연 자동 보정, 구간이면 기준에 끼워 넣음, 마커별 번호(`number`, 위 Candidate. 2026-11-23 전에는 프로젝트 전체의 슬롯과 보관한 것의 키 넘기기), 멜로디 지킴 확인(`melody`)과 이음새 점검(`seams`)을 돌려준다(`number`, `mark_id`도). `mark_id`는 `add_marks`가 준 id도 된다(대기 중이어도, 아래). `band_only`면 표시의 대역 안 변화만 넣는다 |
| `add_marks(project, marks)` | AI가 마커를 만든다(2026-11-23, 위 "AI가 만든 마커"). 사용자가 자리를 짚어 달라거나 마커 없는 곳을 고쳐 달라고 할 때 쓴다(묻지 않은 결과는 제안으로 말한다). 한 번에 20개까지(넘으면 호출을 거절). 항목: `start`, `end`(없거나 같으면 점), `kind`(없으면 `other`, 모르는 값은 거절), `note`(첫 줄이 앱에서 마커 이름), `fmin`/`fmax`, `stem`. 검사는 앱과 같다: 시각은 0.1ms로 반올림해 곡 안, 대역은 둘 다·정수 Hz·20Hz~나이퀴스트·구간에만, 스템은 고칠 수 있는 것(`fix`)만, 음 하나에 다는 마커는 거절(앱의 음표에서 만든다). 강도는 보통, 지킬 것은 멜로디·박자, 요청·상태·선택은 쓰지 않는다. 틀린 항목은 그것만 `rejected`와 까닭(한국어)이다(객체가 아닌 항목도. MCP의 인자 검사가 호출 전체를 거절하지 않게 목록 타입을 느슨하게 둔다). 같은 자리(시작과 끝이 각각 10ms 안, 같은 대역과 스템, 고른 음이 없는 것)의 마커나 대기 항목(같은 호출의 앞 항목 포함)이 있으면 새로 쓰지 않고 `exists`와 그 id. 겹치는 마커는 `overlaps`로 알린다(거절이 아니다). id는 "m" + 16진 8자리로, 마커, 영수증 양쪽, candidates·suggestions·donors의 `mark_id`, 대기 항목과 겹치지 않게 만든다. 잠금은 다시 읽고 쓰는 동안만 잡는다(영수증 난 항목 지우기, 같은 자리 거르기, id 만들기, 덧붙이기). 앱이 이 곡을 연 새 빌드면(`app_running`, `open`, `caps`의 `"ai_marks"`) 잠금 밖에서 0.1초마다 최대 1.5초 영수증을 기다린다. 돌려주는 것은 항목마다 `{id, status, start, end, number?, overlaps?, reason?}`: `added`(마커가 됨, `number`는 마커 N), `exists`(앱이 다른 마커에 합친 것도 그 마커 id로), `rejected`(앱이 받지 않으면 "앱이 받지 않았어요"), `pending`(앱이 꺼져 있거나 다른 곡이면 바로 "앱에서 이 곡을 열면 마커가 생겨요", 옛 빌드면 "앱을 새로 빌드해야 AI 마커를 받아요", 기다려도 영수증이 없으면 "앱이 아직 받지 않았어요") |
| `check_candidates(project, force?)` | 멜로디 확인(소리 뺀 곳 `removed` 포함)이나 이음새 점검이 없는 옛 후보(또는 전부)를 다시 잰다. 결과에 `number`, `mark_id`. 잰 결과는 같은 id이고 같은 파일인 후보에만 쓴다(그사이 다시 만든 카드 수정본에 옛 파일의 결과가 들어가던 것, Codex) |
| `render_chain(project, mark_id, chain, label?)` | 처리 카드로 AI 초안을 만든다(따로 된 후보, `cards: false`). 카드는 `{kind, on, amount}`, 기준만큼 줄이기는 `ref`, `offset`도. 사용자는 "이펙트로 열기"로 가져와 세기를 바꾼다. 앱의 카드 소리는 CLI `render`로 만든다. `add_candidate`처럼 `number`도 돌려준다 |
| `compare_similarity(project, target_projects=None, ref_audio_paths=None, top_k=5)` | 유사 구간 후보 비교. 지정한 다른 노래 프로젝트와 로컬 오디오만 읽어 `{note, candidates}`를 돌려준다. 재생 구간과 세 점수의 뜻은 아래에 있다. |
| `find_similar(project, mark_id, limit?)` | 비슷한 곳 찾기. `suggestions.json`에 저장하고 `{template, suggestions}`를 돌려준다. 고정음 제거가 켜진 표시는 같은 높이를 찾는다(`algorithm: "tone-v1"`, `tone_hz`). 앱의 "곡 전체에서 찾기"는 같은 일을 CLI `aftertake-engine similar <project> <mark_id>`로 한다 |
| `find_donors(project, mark_id, limit?)` | 다른 반복 찾기(2026-11-21). `donors.json`에 저장하고 `{donors: [{line, section, start, end, offset, score, flags, …}]}`를 돌려준다. 앱의 "다른 반복"은 CLI `aftertake-engine donors <project> <mark_id>` |
| `checkup(project)` | 곡 전체 점검(위 "곡 전체 점검"). `checkup.json`을 쓰고 결과를 돌려준다. 찾은 것은 사용자가 받거나 빼는 제안이다 |
| `remove_candidate(project, candidate_id)` | 후보와 그 오디오 삭제. 그 마커의 다른 수정본 번호는 그대로이고, 지운 번호는 다시 주지 않는다 |
| `make_master(project, export_dir?, rebuild?, export_daw?, export_format?)` | 완성본을 앱의 설정대로 만든다(없거나 바뀌었거나 `rebuild`일 때만). `export_dir`는 사용자가 말한 폴더일 때만 주고(`export_daw="reaper"`를 주면 `.rpp` 프로젝트와 뮤트 스템, `export_format="alac"\|"aac"`이면 Apple 납품용 M4A 함께 저장), 그 안에 내보낸다. 사용자가 원할 때만 부르고 `app.json`은 쓰지 않는다. `get_project`의 `master`가 있는지, 바뀌었는지, 알림을 준다 |
| `codec_preview(project, rebuild?)` | 코덱 미리듣기(2026-11-22). 완성본이 있어야 하고, 없거나 옛 완성본(또는 옛 recipe)의 것이거나 `rebuild`일 때만 만든다. 압축마다 `tp`, `peak_db`, `peak_margin`, `overs`(넘친 샘플과 시각), `suggested_ceiling`, 그리고 완성본의 `master_tp`를 돌려준다. 사용자가 원할 때만 부른다. `get_project`의 `master.codec`에 요약 |
| `import_song(song_dir, suno_words?)` | 오디오나 곡 폴더, Suno ZIP에서 전체 믹스를 복사하고 스템과 MIDI를 차례로 가져온다. 건너뛴 파일은 `skipped`에 담는다 |
| `retime_lyrics(project, suno_alignment)` | 가사 단어 시각을 Suno 정렬로 바꾼다(아래 "가사 단어 시각"). JSON 문자열이나 저장한 파일 경로. 가사 글은 그대로이고, 맞는 단어가 60%가 안 되면 다른 테이크로 보고 거절한다 |
| `import_stems(project, folder, clip_id?, mode?, clips?)` | Suno 스템 파일을 원곡에 맞춰 가져오고 보컬·베이스 음표를 잰다. `clips`는 파일마다 Suno clip id. `get_project`의 `stems`에 요약(`clip_id`, `pitch_ok`, `notes`) |
| `separate_local_stems(project, mode?, accept_research_weights?, replace_midi?, allow_download?)` | 이 컴퓨터의 로컬 모델로 크레딧 없이 스템 분리(`vocals` Kim MelBand RoFormer MIT 기본값, `4stems`/`6stems`는 앱의 연구용 가중치 안내 또는 CLI로 먼저 저장된 사용자 동의(Demucs `#327`은 `htdemucs`/`htdemucs_6s`, 하이브리드는 `scnet-large-onnx`) + `accept_research_weights` 필수). 실행기는 `stems_local._backend()`가 고른다: `AFTERTAKE_STEM_BACKEND`(`mlx`·`onnx`)가 있으면 그것, 없으면 Apple Silicon Mac에서 MLX를 불러올 수 있을 때 MLX(`[ml-mlx]`, `source.provider: "local-mlx"`), 그 밖에는 ONNX Runtime(`[ml-onnx]`, Windows GPU는 `[ml-win]`의 DirectML, `"local-onnx"`). ONNX에서 `6stems`는 라이선스 안내보다 먼저 거절하고, `4stems`는 **하이브리드**다: 1단계(진행 0–50 %, `보컬 분리 중… N% (i/n)`)는 Kim MelBand RoFormer로 44.1 kHz 믹스에서 보컬을, 2단계(50–100 %, `드럼·베이스 분리 중… N% (i/n)`)는 SCNet-large(`scnet-large-onnx`, MUSDB18-HQ 학습: 연구용 안내 대상)가 같은 44.1 kHz의 `mix - vocals`에서 4스템을 내고 그중 `drums`·`bass`만 쓴다(SCNet의 보컬 추정은 버린다). 나머지는 `other`로 접는다. 연구용 안내(`scnet-large-onnx` 동의)는 두 모델을 받거나 돌리기 전에 확인하고, 두 단계 사이와 청크마다 취소를 확인한다. Kim 세션은 2단계 전에 놓아 두 모델의 메모리가 겹치지 않는다. 스템 분리 ONNX 세션은 CPU 메모리 아레나와 memory pattern을 끈다(청크마다 텐서를 놓아 최대 메모리가 한 청크 몫에 머문다). Mac(MLX)의 `4stems`는 그대로 HTDemucs이고, `AFTERTAKE_4STEM_BACKEND=hybrid`(기본 `htdemucs`)일 때만 Kim(MLX) + SCNet-large(ONNX, `[ml-onnx]` 필요) 하이브리드를 쓴다. `vocals`는 두 실행기 모두 같은 체크포인트라 `source.model`은 `kim-melband-roformer`이고 `model_sha`가 실제로 돈 파일(MLX `model.safetensors` 또는 ONNX `mel-roformer.fp16.onnx`)을 가리킨다. 잔차를 나머지 트랙에 접어 합이 원곡과 100 dB 이상 일치(`pitch_ok: true`), MCP `allow_download` 기본값은 `false`. 두 실행기 모두 번들 ffmpeg의 swr(256탭, cutoff 0.985, 지연 0, 48 kHz 왕복이 21 kHz까지 평탄)로 44.1 kHz를 오가고, RoFormer는 같은 overlap-add(`_demix`: 곡 양 끝 반사 패딩, raised-cosine 경계, 청크마다 취소 확인과 `보컬 분리 중… N% (i/n)` 진행 줄, 초당 한 줄 이하)를 쓴다. `quality`: `fast`(겹침 2, Demucs shifts 0) 또는 `precise`(겹침 4, Demucs shifts 1·seed 0, 약 두 배 시간). 곡이 모델보다 높은 샘플레이트(48 kHz)면 모델이 못 듣는 20.5 kHz 위 대역을 각 파트의 12–20 kHz 에너지 몫(약 20 ms Hann 프레임, 무음 프레임은 나머지 트랙으로)으로 나눠 준 뒤 잔차를 접는다. Suno 스템을 로컬 분리로 바꾸거나 이전 분리의 파트가 더 많았으면, 게시 직전 잠금 안에서 이전 `stems.json`과 WAV를 `stems/.backup/`에 한 칸만(하드 링크, 안 되면 복사) 보관하고 새 `stems.json`에 `backup` 요약을 적는다. 같은 오디오의 보관본이 남아 있으면 다음 분리도 요약을 이어 적는다. CLI `stems-local --quality`, 앱의 취소(SIGTERM)는 청크 사이에서 멈추고 아무것도 게시하지 않는다 |
| `restore_stems_backup(project)` | `stems/.backup/`의 이전 스템을 되돌린다(CLI `stems-restore <project> [--json]`, 앱의 **이전 스템 되돌리기**). 잠금 안에서 보관본 `stems.json`, `stems/` 바로 아래 WAV 경로, 현재 원곡과 같은 `audio_sha256`을 확인하고 다르면 거절한다. 되돌린 `stems.json`을 쓴 뒤에야 지금 세대의 WAV와 `.backup/`을 지우고 `melody.json`을 다시 만든다 |
| `import_midi(project, folder)` | 남긴 테이크의 Suno MIDI(`<part>.mid` 폴더) 또는 다트랙 `.mid` 파일 하나(예: NeuralNote v2/DAW 출력)를 가져와 `melody.json`을 만든다. 보기만 |
| `transcribe_local(project, parts?, overwrite_midi?, allow_download?)` | Spotify Basic Pitch ONNX(`nmp.onnx`, Apache-2.0)로 화음 악기 스템(`keyboard`, `guitar`, `strings`, `synth`, `other`, `bass`; 보컬 제외)을 로컬 채보해 `midi/<part>.mid`와 `melody.json` 갱신(MCP `allow_download` 기본값은 `false`) |
| `transcribe_to_beat(audio_path, title?, tempo?, create?, allow_download?)` | 허밍 오디오를 음표·템포·키·마디별 코드로 채보해 비트 초안 또는 새 비트 프로젝트를 생성 |
| `analyze_beats(project, force?, allow_download?)` | 원곡 박자·마디·BPM(Beat This! ONNX / pure-NumPy DP)·조성(Krumhansl)을 분석해 `tempo.json` 저장 |
| `verify_beat_alignment(song_project, beat_project)` | 비트 프로젝트 대비 생성 곡의 BPM 차, 8마디 배수 정합성, 보컬 0.2초 조기 진입 여부를 점검 |
| `search_audio(project, query, limit?, allow_download?)` | LAION CLAP ONNX(Apache-2.0)로 자연어 설명에 맞는 구간을 찾아 `suggestions.json`에 저장 |
| `get_beat(project)` | 비트의 구간, AI 제안(`proposals`), 저장된 반주(`bases`), 설정된 믹서·딜레이·마스터·오토메이션을 읽는다 |
| `create_beat(title, ..., mixer?, delay?, master?, automation?)` | 새 비트의 `beat.json`과 `project.json`을 순서대로 쓴다. `project.json` 생성 뒤 `beat.json`은 앱이 소유한다 |
| `propose_beat(project, label, ..., mixer_edits?, delay?, master?, automation_edits?)` | `beat_proposals.json`에 수정안을 써서 앱에서 A/B 미리 듣기·적용·닫기를 하게 한다 |
| `import_midi_to_beat(path, project?, title?)` | SMF 0/1 파일 또는 Suno 파트별 MIDI 폴더를 편집 가능한 비트로 변환한다. `title`로 새 비트를 만들거나 `project`로 기존 비트에 추가하는 제안을 남긴다. `report`에 트랙별 변환 내용과 조정·생략 횟수가 들어간다 |
| `export_beat_midi(project, out_path?)` | 비트의 섹션 마커, 코드, 건반 보이싱, 베이스, 채널 9 드럼을 Type-1 UTF-8 `.mid` 파일로 내보낸다(MCP 호출은 프로젝트 `bases/*.mid` 안으로 제한) |

(참고: `aftertake-engine mcp --profile full|core|beat|studio`로 작업 성격에 맞는 도구 묶음만 노출할 수 있으며, 기본값은 `full`이다.)

마커 id를 받는 도구(`add_candidate`, `render_chain`, `extract_region`, `find_similar`, `find_donors`)는 한 곳(`ai_marks.find_mark`)에서 마커를 찾는다(2026-11-23):
1. marks.json의 마커.
2. 영수증이 있는 AI id: 앱이 다른 마커에 합쳤으면 그 마커다(도구는 그 마커의 id로 일한다). 앱이 받지 않았으면 "앱이 받지 않은 마커예요", 영수증이 가리키는 마커가 없으면(사용자가 지움) "사용자가 지운 마커예요"로 거절한다.
3. 앱이 아직 받지 않은 항목: 시각, 종류, 대역, 스템만 있다. 카드가 없어서 비슷한 곳 찾기는 고정음 찾기가 아니라 솟은 소리 찾기를 한다.
4. 그 밖은 "마커가 없어요".
- ai_marks.json을 marks.json보다 먼저 읽는다. 그사이 앱이 받은 항목은 marks.json 쪽에서 영수증과 함께 보인다. `get_marks`와 `get_project`도 같은 순서로 두 파일을 한 번씩 읽어서, 받는 중인 AI 마커를 빠뜨리지 않는다(내부 검토). `get_project`의 `open_mark_number`도 같은 목록에서 센다(Codex: 다른 번호가 나왔다).
- 앱이 읽지 못하는 항목(id가 없거나 시각이 수가 아닌 것. 손으로 고친 파일)은 대기 목록에서 뺀다. 영수증을 받지 못해 영영 대기로 남고, 목록을 만들 때마다 오류를 냈다(Codex).
- 대기 id로 만든 수정본은 그 id를 `mark_id`로 가지고, 앱이 같은 id로 받으면 그 마커에 붙는다. 만드는 사이 앱이 그 항목을 다른 마커에 합쳤으면 `add_candidate`가 저장하는 잠금 안에서 다시 보고, 그 마커로 보내 그 마커의 번호를 준다. 앱은 수정본이 붙은 항목을 합치지 않는다(위 "AI가 만든 마커").

Claude Code 등록: `claude mcp add -s user aftertake -- uv run --project <aftertake>/engine aftertake-engine mcp`. 같은 명령으로 Codex, Grok, Antigravity, OpenCode에도 등록한다(README). Devin은 `~/.claude.json`을 읽는다. 서버 안내문은 특정 AI를 가정하지 않고, 노래 원본 폴더와 비밀 폴더를 열지 말 것과 Suno 크레딧을 쓰기 전에 묻는 것을 적는다. marks.json과 app.json을 쓰지 말 것, 마커가 없는 곳을 짚거나 고쳐 달라고 하면 `add_marks`로 마커를 만들 것(묻지 않은 결과는 제안으로), 수정본 번호는 마커마다 1부터라는 것("3번 수정본"은 사용자가 말하는 마커의 3번, 말이 없으면 `open_mark`)도 적는다(2026-11-23. 3200자 안, 규칙을 맨 앞에).

이미 떠 있는 MCP 서버(그전에 연 AI 세션)는 새 도구와 바뀐 설명을 모른다. 엔진을 고친 뒤에는 AI 세션을 다시 띄운다. 2026-11-23 변경 전부터 떠 있는 서버는 `add_marks`가 없고, 수정본을 등록하면 옛 방식으로 `slot`을 붙이고 `numbering`을 빠뜨린다(그 수정본의 번호는 새 엔진의 다음 쓰기나 앱이 뒤채운다). 앱도 다시 빌드해야 AI 마커를 받는다(옛 빌드는 `caps`를 쓰지 않아, `add_marks`가 그렇게 알린다).

### 유사 구간 후보 비교 (2026-12-13)

**후보 구간을 귀로 확인하는 도구예요. 표절·권리 판정을 대신하지 않아요.** 비교 대상 밖의 곡에 관해서는 알 수 없다. 짧은 반복, 흔한 화성 진행, 악기가 겹쳐 음높이가 불분명한 곳은 결과를 직접 들어 본다.

- 엔진의 `compare_similarity(project: str, target_projects: list[str] | None = None, ref_audio_paths: list[str] | None = None, top_k: int = 5)`는 MCP `full`, `core`, `studio`에서 쓴다. CLI는 `aftertake-engine compare-similar <project> [--target-project <slug-or-path>] [--ref-audio <path>] [--top 5] [--json]`이다. 두 선택 인자를 여러 번 줄 수 있다. 대상을 하나 이상 지정하고, 개수는 양의 정수로 준다.
- 프로젝트는 정확한 슬러그나 경로로 지정한다. 비교할 프로젝트는 열어 둔 노래와 같은 상위 폴더에 있는 다른 노래다. 파일은 선택한 WAV·MP3·M4A·FLAC·AIFF만 읽는다. 경로 각 단계의 심볼릭 링크와 일반 파일이 아닌 입력을 거절한다. 부분 이름 검색, 폴더 순회, 모델 다운로드, 분석 결과 쓰기는 없다. 기존 `find_similar`가 한 곡 안에서 쓰는 `suggestions.json`도 바꾸지 않는다.
- 두 원곡의 `tempo.json`에 마디가 있으면 한 마디씩 옮기며 4마디와 8마디를 본다. 없으면 내 곡에서 8초와 16초 창을 옮긴다. 참고곡에 마디가 없으면 이 길이를 기준으로 빠르기 0.80~1.24배를 0.04 간격으로 대조한다. 음표 시작점도 창의 시작 후보에 넣는다. 각 특징으로 먼저 추린 구간을 아래 방식으로 다시 계산한다.
- **멜로디**는 `melody.json`의 보컬·리드 음표를 우선한다. 없으면 원곡에서 YIN으로 기본 주파수를 재고 음표로 나눈다. 두 창을 같은 길이로 맞춘 뒤 시작점이 가까운 음표끼리 짝지어 연속 음정 간격, 상대 길이, 맞은 음표의 수와 범위를 본다. 평균 스펙트럼과 밝기는 이 점수에 쓰지 않는다. 세 음도 짝짓지 못하면 `melody_available=false`이고 수치는 0, 화면은 ‘—’다.
- **화성**은 박자마다 12개 음높이 부류의 에너지를 정규화한다. 박자 자료가 없으면 어택에서 박을 추정하고, 불확실하면 상대 곡의 박이나 균등한 간격을 쓴다. 12가지 전조 모두에 대해 코사인 거리로 부분열 DTW를 계산한다. 앞뒤 두 박까지 어긋남을 허용하고 박을 건너뛸 때 비용을 더한다. **리듬**은 두 창을 같은 시간축으로 맞춰 어택 강도 곡선의 정규화 상관을 구한다.
- JSON의 `note`는 위 안내문이다. `candidates`는 0~1의 `melody_score`, `harmony_score`, `rhythm_score`를 각각 50%, 35%, 15% 반영한 `overall_score` 순으로 중복 구간을 줄여 최대 `top_k`개 보낸다. 이 값은 듣는 순서를 정하는 용도다. 각 항목에는 `target_label`, `target_kind`(project 또는 file), `target_path`, 실제 재생 파일 `ref_audio_path`, 원곡별 초 단위 구간 `self_start`~`self_end`, `ref_start`~`ref_end`, 내 곡 기준 `duration`, 한국어 `reason`이 있다. `transpose_semitones`는 내 곡에서 참고곡으로 옮기는 반음 수(−6~+5, 멜로디가 뚜렷이 맞으면 음표 차이 우선), `tempo_ratio`는 내 구간 길이를 참고 구간 길이로 나눈 값이다. 1.12이면 참고곡 쪽이 1.12배 빠르다.

## 가사 단어 시각 (import)

1. Suno 정렬 결과(`audio-lyrics-alignment` JSON)가 있으면 그대로 쓴다(`lyrics.suno_words`). 이때는 `lyrics.lrc` 줄 시각을 쓰지 않는다. lrc는 Whisper에서 와서 0.2~1.3초 이르다(2026-11-13, 「네가 불행했음 좋겠어」에서 잼).
2. 없으면 곡 폴더의 Whisper 단어(`build/transcript.json`, songpipe가 남긴 것)와 `song.md` 가사를 자모 단위로 맞춘다(`lyrics._align`, `match_units`). 줄 시각은 사용자가 손봤을 수 있는 `lyrics.lrc`를 우선한다.
3. 맞지 않은 단어는 줄 안에서 글자 수 비율로 나누고 `est: true`로 표시한다(화면에서 흐리게).
4. 이미 있는 프로젝트는 `aftertake-engine lyrics <project> --suno <file>`(MCP `retime_lyrics`)로 가사 시각만 Suno 것으로 바꾼다. 가사 글은 그대로 두고, 맞는 단어가 60%가 안 되면 다른 테이크로 보고 거절한다. Suno 정렬은 무료이고 곡 ID는 사용자에게 확인한다.
5. 줄마다 song.md의 구간 태그에서 `section`을 붙인다. 스타일 태그([Soft, Intimate] 같은 것)는 구간이 아니다.
6. 곡 폴더 형식은 songpipe에서 왔다. 엔진은 songpipe에 의존하지 않는다(2026-11-15 공개 준비 때 가사 정렬과 song.md 읽기를 `lyrics.py`, `songfile.py`로 옮겼다). song.md에서는 `title`, `instrumental`, `## Lyrics`(또는 `## 가사`)만 읽는다.
7. 앱은 짚은 곳의 `anchor`(가까운 단어 설명)를 단어 시각이 바뀔 때 다시 계산한다. 짚은 시각은 그대로다.

## 재생 엔진

- `AVAudioSourceNode` 하나가 렌더 콜백에서 소스들을 직접 읽는다. 소스마다 float32 원시 PCM 캐시를 mmap하므로 후보가 여러 개여도 메모리를 거의 쓰지 않는다.
- 모든 소스가 같은 프레임 번호를 읽으므로 동기화 문제가 없다. 짧은 소스는 끝 뒤를 무음으로 친다(끝에서 잦아든 뒤. 아래).
- 소스 전환은 렌더 스레드에서 5ms 선형 크로스페이드로 한다(gA + gB = 1). 두 소스가 대개 같은 소리라 그대로 둔다.
  - 나가는 쪽은 전환 때 나던 크기와 스템 섞기를 지키고, 스템을 섞을지도 전환 때 정한다(그사이 음량 맞춤이나 솔로가 바뀌어도, 섞기가 아주 풀려도. Codex 9차: 기다리던 R의 수정본이 하나뿐인 스템을 뮤트하는 중에 들어오자, 섞기가 풀리는 순간 나가는 쪽이 원본을 잠깐 냈다). 들어오는 쪽은 자기 크기로 시작해서, 크로스페이드가 곧 크기 바뀜이다(아래 "음량 맞춤").
  - 한 프레임도 렌더되지 않은 전환 위에 또 바꾸면 앞의 전환을 바꿔치기한다(나가는 쪽은 그대로). 크로스페이드 도중에 바꾸면 지금 들리는 섞임이 꼬리(아래)로 잦아들고 고른 탭이 올라온다. 예전에는 마커를 열 때 옛 수정본 → 원본 → 고른 수정본으로 한 번에 두 번 바뀌면, 두 번째가 첫 섞임을 버려 원본으로 끊길 수 있었다(Codex 8차).
  - 멈춘 동안의 전환은 바로 된다. 들리는 것이 없고, 재생은 고른 탭 하나로 무음에서 오른다. 예전에는 페이드가 걸린 채 남아, 멈춘 동안 R을 고르고 재생하면 원본이 잠깐 났다(같은 수정본이어도 약 −23 dBFS. Codex 9차).
  - 스템 섞기(솔로, 뮤트)의 변화는 재생 중이면 5ms에 걸쳐 옮겨 가고, 멈춘 동안이면 바로 바뀐다. 재생 중에는 무엇을 듣든(R처럼 스템을 섞지 않는 탭이어도) 옮겨 가서, 슬롯으로 돌아오면 바라던 섞기다. 예전에는 R을 듣는 동안 섞기가 그대로 멈춰 있어, 솔로하고 멈춘 채 R을 고르고 재생한 뒤 R을 끄면 옛 솔로가 잠깐 돌아왔다(Codex 10차).
- 끊기지 않는 재생(2026-11-23). 사용자: "특정 지점으로 곡을 옮겨서 시작할때랑 곡 끝날때 틱틱 튀는 경우가 있어". 소리 한가운데서 그대로 시작하거나 멈추면 딸깍이다. 예전에는 재생과 이동이 그 자리에서 바로 시작했고, 이동은 크로스페이드 없이 뛰었고, 소스는 끝에서 소리 한가운데로 끊겼고, 반복 이음새는 5ms 선형이었다. 이제 재생, 멈춤, 이동, 반복 바꾸기, 반복 이음새, 소스의 끝, 듣던 소리에 들어온 새 오디오가 페이드로 이어진다. 이 페이드들은 양끝이 꺾이지 않는 곡선(smoothstep)이고, 페이드와 그 거울은 더해서 1이다. 소스 전환, 음량 맞춤의 크기 옮김, 스템 섞기의 변화는 선형이다. 그래도 한 샘플에 바뀌는 때가 남았다: 꼬리 자리가 모자랄 때와 곡을 바꿀 때(아래).
  - 겹치는 페이드의 몫(Codex 9차): 재생은 살아 있는 길과, 이동·반복 바꾸기·듣던 슬롯의 새 오디오나 비움·전환 도중의 전환이 남긴 꼬리들이다. 그 꼬리들과 살아 있는 길의 몫은 더해서 1이다. 새 꼬리는 살아 있는 길의 지금 몫(1 − 다른 꼬리들의 몫)을 가져가고, 살아 있는 길은 꼬리들이 잦아드는 만큼 오른다. 그래서 페이드가 겹쳐도 크기가 그대로다. 예전에는 꼬리마다 따로 잦아들고 살아 있는 길이 0부터 다시 올라서, 반복하는 마커의 끝을 256프레임 사이에 두 번 끌면 지속음이 2.9dB 꺼졌다. 재생을 누른 뒤의 오름은 이 꼬리들까지 재생 전체에 곱한다(오르는 중에 이동해도 크기가 뛰지 않는다). 멈춤의 꼬리는 재생 밖이다. 들리던 크기를 쥐고 혼자 잦아들고, 다시 재생하면 그 밑에서 무음부터 오른다. 멈출 때와 멈춘 뒤 재생할 때 재생의 꼬리들도 그때 크기를 쥐고 재생 밖으로 나간다.
  - 재생: 무음에서 10ms에 걸쳐 올라온다. 소리가 들어오기 전에 누르면 눌린 채로, 듣는 탭의 소리가 들어올 때까지 시계를 멈추고 기다린다(Codex 7차: 눌림이 사라졌다. 8차: 다른 파일이 먼저 읽히면 그 길이로 무음 속을 나아갔다). 듣는 탭의 끝(더 긴 파일이 함께 있어도 그것이 아니라)이나 그 뒤에서 누르면 처음부터인데, 이것은 듣는 탭의 소리가 들어온 뒤에 정하고 듣는 위치도 거기서 다시 센다. 기다리는 동안 바꾼 스템 섞기는 첫 소리부터 그 섞기다(9차: 짧은 완성본이 먼저 읽힌 채 누르면 그 끝 뒤의 자리가 0:00으로 돌아가 원본이 처음부터 났다. 10차: 곡을 읽는 중에 끝에서 누르면 소리가 들어오자마자 끝에서 멈춰, 한 번 더 눌러야 했다. 11차: 더 긴 수정본이 있으면 원본 끝에서 누른 재생이 그 끝까지 무음으로 갔고, 기다리는 동안 솔로를 걸면 처음 몇 ms에 전체 소리가 섞였다). 초로 받은 시각은 가장 가까운 프레임으로 바꾼다. 버리면 곡 끝(6,144,064프레임)이 한 프레임 모자라게 돌아와 끝에서 누른 재생이 무음 한 프레임을 내고 멈췄다(11차).
  - 멈춤: 다시 재생할 자리는 듣던 자리다(아래 "듣는 위치"). 그동안 나던 소리는 렌더 위치에서 이어 10ms에 걸쳐 잦아든다. 렌더 위치 앞까지는 이미 장치로 보낸 소리라, 그다음 프레임부터 이어야 이음매가 없다. 진행 중이던 소스 전환은 꼬리가 가져가고 끝난다.
  - 재생 중 이동(클릭, 마커 열기, 처음으로): 옛 자리가 10ms에 걸쳐 잦아드는 동안 새 자리가 올라온다. 지금 자리로의 이동은 아무것도 바꾸지 않는다(진행 중인 소스 전환이 끊기지 않게. Codex).
  - 듣던 소리의 새 오디오(다시 만든 카드 수정본처럼. 차이 듣기의 한쪽이어도)가 재생 중에 들어오면, 옛 소리가 같은 자리에서 꼬리로 잦아들고 새 소리가 올라온다(예전에는 다음 샘플부터 새 소리였다. Codex 7차). 재생 중에 듣던 슬롯이 비어도(수정본이 지워지거나 마커를 떠날 때) 들리던 것이 꼬리로 잦아든다. 그전에는 비우면 나가는 쪽이 한 샘플에 무음이 됐다.
  - 잦아드는 소리(꼬리)는 시작할 때의 소리와 크기(듣던 쪽과 전환에서 나가던 쪽 둘 다. PCM을 쥔 채), 스템 섞기, 진행 중이던 소스 전환의 섞임, 반복 구간과 이음새를 가지고 그대로 이어 간다. 전환의 섞임은 그때 들리던 비율로 얼린다. 한 프레임도 렌더되지 않은 전환이면 나가는 쪽만이다. 예전에는 꼬리 안에서 전환이 이어져, R을 듣다 다른 곳 듣기로 옮길 때 전환과 이동이 다음 렌더 전에 함께 오면 꼬리가 떠난 자리의 원본으로 올라갔다(R과 새 자리가 모두 무음이어도 0.416. Codex 9차). 그사이 슬롯이 비거나 음량 맞춤, 스템이 바뀌어도 닿지 않는다. 살아 있는 소스가 모두 사라져도 끝까지 난다.
  - 꼬리는 정해진 수(지금 8개)까지 함께 난다(재생 위치를 끌 때처럼 페이드보다 빠른 이동). 아직 아무것도 들리지 않으면(이동 바로 뒤의 이동처럼 살아 있는 길의 몫이 0.001 아래) 꼬리를 만들지 않는다. 새 꼬리는 빈 자리, 아니면 지금 가장 작게 들리는 꼬리의 자리를 쓰고, 그 꼬리는 한 샘플에 끊긴다. 모두 새것보다 크게 들리면 새것을 만들지 않고, 살아 있는 길이 그 작은 몫 그대로 새 자리로 바뀐다. 어느 쪽이든 한 샘플에 바뀌는 것은 그중 가장 작게 들리는 소리다. 꼬리가 6개일 때 Codex가 64프레임 간격의 이동으로 0.0069(4차)와 0.0138(5차)의 단차를 쟀다. 8개면 그 간격(초당 750번)까지는 들리는 꼬리를 밀어내지 않는다(6차). 그보다 잦은 이동에서는 아직 생길 수 있다.
  - 렌더 스레드는 할당하지 않고 PCM을 마지막으로 놓지도 않는다. 꼬리 배열은 크기가 정해져 있고 원소만 제자리에서 바꾼다. 끝났거나 밀려난 꼬리는 메인 스레드가 잠금 안에서 꺼내 잠금 밖에서 놓는다. 렌더 콜백은 예전처럼 잠금을 쥔 채 돈다(아래 검토 기록).
  - 반복 이음새: 구간 끝 10ms가 구간 첫 부분으로 넘어간다(예전 5ms 선형). 짧은 반복은 구간 길이의 1/4로 줄인다(처음 판은 40ms보다 짧은 반복에서 이음새를 뺐다. Codex). 스템도 같이 넘어간다. 감은 뒤에는 이음새가 이미 낸 머리 다음부터 이어 간다.
  - 반복을 걸거나 끄거나 바꿀 때 재생 위치가 새 반복 밖이면 새 반복의 시작으로 옮긴다. 재생 중이면 지금 소리는 옛 반복대로(그 이음새와 끝대로) 잦아들고 새 반복의 시작이 올라온다. 안이면 같은 자리에서 이어 간다. 이때는 지금 들리는 것이 바뀔 때만(다음에 읽을 프레임이 두 반복에서 다르거나(옛 반복 끝에서 감기 직전), 그 프레임이 어느 쪽 반복의 이음새 안이거나 어느 소스의 끝 10ms 안) 그렇게 건너고, 아니면 소리는 그대로 두고 듣는 위치의 토막만 더한다(아래). 반복하는 마커의 끝을 끌면 같은 소리끼리 페이드가 겹쳐 약 3dB 꺼졌다(Codex 8차). 렌더가 마지막 이음새 프레임에서 끝난 바로 뒤에 반복을 끄면 감기 직전인 것을 놓쳐 0.20에서 0.80으로 튀었다(9차). 같은 반복을 다시 걸면 아무 일도 없다.
  - 자리와 반복은 한 번에 넘긴다(`Player.seek(_:loop:)`, 2026-11-23). 앱의 이동(클릭, 처음으로 …), 마커 열기, 단어 반복, 코덱의 넘친 곳, 곡 점검·비슷한 곳·다른 반복의 줄 듣기가 그렇다. 잠금 하나 안에서 반복을 먼저 바꾸고(지금 소리는 옛 반복대로 잦아든다) 그 자리로 옮기며, 듣는 위치도 그 자리부터 센다(새 반복이 이미 재생을 그 자리로 옮겼어도. Codex 8차). 따로 하면 그사이 렌더가 이동한 자리를 옛 반복의 머리로 감거나, 곡 끝까지 가는 옛 반복의 끝에서 재생을 멈췄다(Codex 4~7차. 아래 검토 기록). 반복 밖으로의 이동은 재생기에서도 바로 반복을 끈다(반복 끝 자체는 안으로 친다).
  - 이동과 탭 바꾸기가 한 번에 오는 곳(마커 열기가 다른 마커의 수정본이나 그 차이를 떠날 때, 다른 곳 듣기, 코덱의 넘친 곳, 다른 데를 듣다가 열린 마커의 줄을 누를 때)은 바꾸기와 반복과 이동을 잠금 하나로 넘긴다(`Player.seek(_:loop:tap:gains:)`). 앱은 그 동작의 첫 바꾸기에 이동을 실어 보내고(`moving`), 바꾸기가 없으면 이동만 한다. 그동안 앱의 반복 적용은 재생기를 건드리지 않는다. 듣던 탭은 옛 자리의 꼬리에서만 잦아든다. 음량 맞춤이 켜져 있으면 새 자리의 크기를 이동을 넘기는 순간 재서(그 동작이 슬롯을 바꾼 뒤의 슬롯으로) 함께 넘기고, 재생기는 옛 자리의 꼬리가 제 크기를 가져간 뒤에 넣는다(12차: 크기를 나중에 넣어, 다른 크기의 구간에 있는 코덱의 넘친 곳을 누르면 새 소리가 옛 구간의 크기로 시작해 커지거나 넘쳤다. 14차: 동작 앞에서 미리 재자, 예비 슬롯에서 듣던 수정본이 마커를 열며 숫자 키로 옮겨 간 뒤 그 키의 옛 크기(1)로 덮였다). 다른 데를 듣다 열린 마커의 줄을 누를 때는 이동을 정하지 않고 그 마커의 구간만 바꾸기와 함께 넘긴다(`Player.returnTo(_:tap:gains:)`). 재생 위치가 구간 밖이면 재생기가 그 시작으로 옮기는데, 이것을 화면의 재생 위치가 아니라 렌더 위치로 판단한다(12차: 화면 위치는 늦어서, 마커 끝 근처에서 누르면 렌더가 마커를 지난 뒤에 탭이 바뀌었다). 반복을 걸기에 너무 짧은 구간(20ms 이하)이어도 그 시작으로 옮긴다(13차: 반복에만 기대어, 10ms 마커는 클릭한 자리에서 탭이 바뀌었다). 바꾸기가 없을 때도 이동과 새 자리의 크기는 잠금 하나로 들어간다(13차: 음량을 맞춘 완성본을 들으며 마커를 열면 이동 뒤에 크기가 들어가 새 구간이 옛 크기로 났다). 클릭으로 옮길 때도 같다. 키 없는 수정본은 먼저 읽고, 들어온 뒤에야 그 마커로 가서 들려준다. 그동안 나던 소리와 반복은 그대로이고, 읽기가 실패해도 아무것도 바뀌지 않는다(13차). 듣던 예비 슬롯을 바꿔 읽을 때만 바로 그 마커로 가서, 읽는 동안 원본을 들려준다(떠나는 자리가 아니라). 따로 하면 둘 사이의 렌더가, 바꾼 뒤 이동할 때는 옛 자리에서 바꾸기를 돌려 R을 떠날 때 옛 자리의 원본이 올라왔고(Codex 10차. 9차의 테스트는 둘을 잠금 하나로 묶어 이 틈을 보지 못했다), 이동한 뒤 바꿀 때는 떠나는 수정본을 새 자리에서 옛 음량 맞춤 크기로 냈다(+12dB면 256프레임 안에 0dBFS를 넘는다. 11차).
  - 이동의 꼬리는 반복을 바꾸기 전에 뗀다(옛 반복과 이음새, 섞임 그대로. `RenderState.S.move`). 새 반복을 먼저 넣으면, 새 반복의 이음새 바로 앞에서 그 구간을 누를 때 꼬리가 옛 자리에서 새 반복의 이음새로 들어가 머리를 한 번 더 냈다(12차: 머리의 과도음이 50프레임 차로 두 번).
  - 끝: 소스마다 마지막 10ms에 걸쳐 잦아든다(곡이나 짧은 수정본이 소리 한가운데서 끝나도). 반복 구간 끝에 닿거나 넘는 소스는 이음새가 넘겨 주므로 줄이지 않는다. 둘 다 하면 곡 끝까지 가는 반복이 바퀴마다 꺼졌다(Codex, DeepSeek).
  - 차이 듣기 탭은 먼저 빼고 나중에 줄인다. 두 쪽이 같은 곳은 그대로 무음이다. 두 쪽이 다 있는 곳은 짧은 쪽이 끝나는 곳에서 잦아들고(그 끝이 반복 끝이나 그 뒤면 그대로), 긴 쪽의 나머지는 무음에서 올라와 자기 끝에서 잦아든다. 처음에는 두 쪽을 따로 줄여 같은 소리끼리도 차이가 0.25 났고, 그다음 판은 0.5인 차이가 끝에서 한 샘플에 0이 됐다(Codex).
  - 출력 장치가 바뀌어 엔진이 멈추면(헤드폰, AirPods) 꼬리를 모두 버리고 기준점을 다시 잡는다. 멈춘 동안에도 그렇다(남은 꼬리가 다음 재생에 났다. Codex). 엔진은 재생 중이었을 때만 다시 켜고, 무음에서 올라온다.
  - 곡을 바꾸면 앱은 멈춘 뒤 바로 재생기를 새로 만들고, 옛 재생기는 사라지며 엔진을 멈춘다. 재생 중이었으면 멈춤의 10ms 잦아듦이 다 나기 전에 엔진이 선다.
- 듣는 위치(타임라인의 재생 위치, 멈춘 자리, 2026-11-23): 재생이 간 길을 토막(segment)으로 적고, 렌더한 프레임 수(재생하는 동안만 가는 시계)에서 출력 지연만큼 거슬러 그 길 위의 자리를 읽는다. 토막은 반복, 기준점, 시작한 렌더 프레임이다. 멈추면 이렇게 읽은 자리에 선다.
  - 재생과 이동(자리와 반복을 함께 넘기는 이동도)은 길을 새로 시작한다. 재생 중에 반복을 바꾸면(새 반복의 시작으로 옮겨도) 토막을 하나 더한다. 그래서 이미 출력으로 보낸 소리는 옛 반복과 옛 기준점으로, 그 뒤는 바꾼 자리부터 센다. 출력 지연 안에 여러 번 바꿔도(반복하는 마커의 끝을 끌 때) 64개까지 모두 찾는다. 같은 렌더 프레임에 바꾼 것은 하나로 치고, 소리가 다 난 토막은 버린다(지금 들리는 토막은 남는다).
  - 예전에는 기준점과 지난 매핑 하나만 두어서, 지연 안에 두 번 바꾸면 멈춘 자리가 19,700에서 10,680으로 갔다(Codex 7차). 토막을 8개까지만 두자 지연 안에 여덟 번 바꾸면 아직 들리는 토막을 버렸다(8차).
  - 한 토막 안에서: 첫 토막은 출력 지연이 지나기 전에는 기준점이다(아직 그 전 소리가 나고 있다). 그 뒤 첫 바퀴는 기준점부터 반복 끝까지, 다음 바퀴들은 반복 시작 + 이음새가 낸 머리부터다. 반복 끝이나 그 뒤에 놓인 기준점은 렌더가 감는 대로 반복 머리 다음으로 읽는다.
  - 토막이 없는 상태(테스트가 직접 만든 것)는 렌더 위치에서 출력 지연을 빼고, 감은 뒤면 반복 안으로 접는다. 예전에는 늘 이렇게 접기만 해서, 넓힌 이음새에서 오차가 두 배가 됐고, 0초에서 시작하는 반복의 시작으로 이동하면 감은 것으로 읽었다(Codex).
- 음량 맞춤(토글): 반복 구간의 RMS를 원본에 맞춰 후보의 이득을 정한다. 작아진 후보가 손해 보지 않게 한다.
  - 크기는 슬롯마다 지금 나는 값을 따로 둔다(2026-11-23). 듣는 슬롯의 이득이 바뀌면(이동하거나 반복을 바꾼 뒤 다시 잰 값) 지금 크기에서 새 값으로 5ms(전환 길이)에 걸쳐 선형으로 옮겨 가고, 다른 슬롯은 바로 바뀐다. 전환과 꼬리는 위 "소스 전환"과 "끊기지 않는 재생"대로 그때의 크기를 지킨다. 듣던 수정본이 예비 슬롯에서 숫자 키 슬롯으로 옮겨 가면 듣던 크기를 가져가 새 슬롯의 크기로 옮겨 간다(Codex 8차: 꼬리가 새 크기로 시작했다).
  - 예전에는 앱이 이동한 뒤 새 이득을 써서, 오르는 소리의 크기가 한 걸음에 바뀌었다(Codex 6차). 처음 넣은 글라이드는 정해진 걸음이라 1에서 4로 갈 때 5ms에 2까지만 갔고, 전환과 멈춤이 나가는 소리의 크기를 바꿨다(A/B에서 0.5 → 0.25. Codex 7차).
- 재생 속도(0.25× / 0.5× / 0.75× / 1×): 소스 노드 뒤의 `AVAudioUnitTimePitch`가 음높이를 그대로 두고 늦춘다. 1×에서는 꺼 두어(bypass) 평소 재생은 샘플 그대로다. 재생 위치는 원본 프레임 기준이라 느리게 들어도 타임라인과 맞고, 출력 지연은 속도만큼 줄여 뺀다.
- 완성본 슬롯(2026-11-16): 슬롯 11. 그래서 차이 듣기 탭은 12~23이 됐다(코덱 슬롯이 들어온 지금은 15~29. 11을 그대로 두면 완성본이 슬롯 0의 차이 탭과 겹친다. Grok, DeepSeek, Codex). 완성본에는 차이 듣기가 없다(음량과 곡 전체 처리가 달라 곡 전체가 들린다). 음량 맞춤은 다른 수정본처럼 걸린다(+2dB 큰 완성본이 크기로 이기지 않게). 그 대신 화면에 "원본 크기에 맞춰 들려주는 중"과 "실제 크기로"를 둔다.
- 숫자 키 슬롯(2026-11-23): 슬롯 1~9는 "슬롯 주인" 마커의 수정본 1~9번을 담는다. 앱이 정하고, 엔진은 번호만 준다.
  - 주인은 열린 마커다. 마커를 닫아도 마지막에 연 마커로 남아서, 듣던 수정본이 계속 난다. 다른 마커를 열면 바뀐 슬롯만 다시 채운다(같은 수정본의 새 렌더는 제자리에서 바꾼다). candidates.json이 바뀔 때도 다시 맞춘다.
  - 다시 채울 때 듣던 다른 마커의 수정본은 먼저 떠나고(아래 "앱 화면"의 마커 열기), 그 슬롯을 쓴다. 떠나는 크로스페이드가 아직 그 슬롯을 읽고 있으면 소리를 약 50ms 더 둔다(비우면 원본이 무음에서 들어와 꺼진다).
  - 지운 마커의 수정본을 듣던 중이면 그 소리를 예비 슬롯으로 옮겨 이어서 들려준다.
  - `` ` ``와 R이 기억하는 "마지막으로 들은 것"은 슬롯 번호가 아니라 수정본 id(또는 완성본)다. 슬롯을 기억하면 다시 채운 뒤 다른 수정본으로 튄다(Antigravity, Codex).
- 예비 슬롯(2026-11-16, 2026-11-23 바뀜): 슬롯 10은 지금 숫자 키가 없는 수정본 하나를 담는다(10번부터, 마커 없는 수정본, 지운 마커의 수정본). 그 줄을 누르면 읽어 들여 바로 들려준다. 그 수정본의 마커가 열려 키를 받으면 읽어 둔 소리를 그 키 슬롯으로 옮긴다. 듣던 중이면 같은 탭 그대로 이어지고 원본을 거치지 않는다(내부 검토: 예전에는 원본으로 끊겼다가 키 슬롯이 다시 읽히면 넘어갔다). 그 수정본이 지워지면 비운다.
- 읽기와 분석 캐시(2026-11-23): 한 파일은 한 번만 읽고, 그동안 같은 파일을 원하는 슬롯은 같은 소리를 받는다. 디코드는 저마다 임시 파일에 쓰고 먼저 끝난 것이 캐시가 된다. 예전에는 두 디코드가 임시 파일 하나를 함께 써서, 마커를 빨리 오가면 숫자 키가 영영 "읽는 중"이거나 소리가 잘렸다(내부 검토). 읽기가 실패한 키는 마커를 다시 열거나 그 숫자, 줄, `` ` ``, R을 누르면 다시 읽는다. 파형과 스펙트로그램은 파일(경로, 수정 시각, 크기) 기준으로 최근 12개까지 기억해서, 전에 연 마커를 다시 열어도 다시 계산하지 않는다. 다른 곡을 열면 비운다.
- 코덱 슬롯(2026-11-22): 슬롯 12~14에 코덱 미리듣기를 담는다. 프리셋마다 정해진 자리(Apple 12, YouTube 13, Spotify 14)다. 그래서 차이 듣기 탭은 15~29가 됐다.
  - 처음에는 `codec.json` 순서대로 담았다. 그래서 다시 만든 미리듣기에서 한 가지가 빠지면, 재생 중인 슬롯에 다른 이름이 붙고 옛 소리가 나다가 딸깍 없이 바뀌었다(Codex, 내부 검토).
  - 짝: 코덱 슬롯의 짝은 원본이 아니라 완성본이다(`Player.reference(of:)`). 압축본을 들으면 위 막대가 [완성본 | YouTube · Opus 128]이 되고, `` ` ``가 둘을 오간다. 차이 듣기는 완성본 − 압축본이다.
  - 짝이 생기고 풀리는 때: 코덱 줄을 누르면 생긴다. `` ` ``로 완성본에 갔다 와도 남는다. 0이나 1~9(열린 마커의 수정본을 틀 때)를 누르거나 완성본 줄을 누르면 풀린다.
  - 음량 맞춤: 코덱 슬롯에는 완성본의 이득을 그대로 준다. 따로 맞추면 코덱이 바꾼 크기가 지워지기 때문이다(Antigravity, Codex).
  - 넘친 샘플: 그대로 재생하고, 장치에서 잘린다.
  - 그 완성본의 소리일 때만: 짝(줄 누르기, `` ` ``, R)은 완성본 슬롯과 그 코덱 슬롯이 읽어 둔 파일이 미리듣기의 `master_file`과 그 압축본 파일일 때만 된다(`codecReady`). 새 완성본이나 새 미리듣기를 읽는 동안에는 옛 소리가 나기 때문이다.
  - 새 소리가 들어올 때: 새 완성본이나, 듣던 압축본의 새 소리가 들어오면 먼저 완성본으로 옮기고 짝을 푼다. 한 번에 둘 다 들어오면 차이 듣기가 다른 세대의 완성본과 압축본을 빼서, 둘 중 하나만 맞을 때의 +0.01 대신 −0.59가 났다(Codex).
  - 짝인 완성본이 사라지면(바뀌는 중) 차이 듣기 탭은 무음이다. 예전에는 압축본을 뒤집어 들려줬다.
  - 슬롯의 소리를 바꿔 넣을 때, 바뀌는 중인 페이드가 그 슬롯을 나가는 쪽으로 읽고 있으면 페이드를 거기서 끝낸다. 차이 듣기를 멈춘 채 미리듣기를 다시 만들면, 이어 들을 때 옛 짝의 반쪽과 새 소리를 빼서 +0.6이 났다(Codex 재검토). 지금은 멈춘 동안 페이드가 남지 않는다(위 "소스 전환"). 재생 중에 비우는 것(수정본이 지워짐)은 위 "듣던 소리의 새 오디오"처럼 들리던 섞임을 꼬리로 잦아들게 한다. 처음에는 비울 때도 페이드를 끊어서, 차이 듣기 중 수정본을 지우면 0.08에서 0.80으로 한 샘플에 튀었고(Codex 마지막 재검토), 그다음 판은 페이드를 두어 나가는 쪽이 한 샘플에 무음이 됐다(2026-11-23 고침).
  - 짝을 지을 수 있는지는 `setActive`에서도 본다(디버그용 `AFTERTAKE_ACTIVE`도). 안내는 무엇을 읽는 중인지에 따라 "코덱 미리듣기를 읽는 중이에요" 또는 "완성본을 읽는 중이에요"다(Codex 재검토).
  - 재생기가 바꾸기를 거절하면(원본을 아직 읽는 중이라 수정본의 차이 탭이 없을 때) 앱의 "차이 듣기" 표시는 재생기가 실제로 들려주는 탭을 따른다. 예전에는 압축본의 차이가 계속 나는데 표시만 꺼졌다(Codex).
- 이동 범위: 시각 옮기기(클릭, 화살표)는 지금 듣는 소스와 그 짝까지만 간다. 예전에는 원본만 듣는데도 더 긴 수정본 끝까지 가서, 타임라인 밖에 마커를 찍을 수 있었다(Codex). 넘친 곳 반복도 그 짝의 끝에서 멈춘다.
- 차이 듣기(예전 이름 "뺀 소리"): 듣는 대상("탭")은 슬롯 0~14 또는 `removed(slot)` = 15~29이다. 뺀 소리는 렌더 스레드에서 그 슬롯의 짝(수정본은 원본, 압축본은 완성본) − 슬롯을 바로 계산한다(파일 없음). 음량 맞춤을 걸지 않은 원래 크기로 들려준다. 전환은 일반 소스와 같은 크로스페이드를 쓴다.

## 앱 화면

### 업데이트 확인 (Sparkle 2, 2026-12-20)

맥 앱만 Sparkle 2(MIT)를 링크한다(`AfterTakeCore`, iPhone, Windows는 아니다). `AppUpdater`는 XCTest가 아니고, 디버그·스크린숏 실행이 아니고, Info.plist에 https `SUFeedURL`과 32바이트 Base64 `SUPublicEDKey`(예시 키 아님)가 있고, 번들 ID가 `.dev`로 끝나지 않을 때만(`AFTERTAKE_SPARKLE_ALLOW_DEV=1`은 예외) `SPUStandardUpdaterController`를 시작한다. 그 밖에는 Sparkle을 시작하지 않고 업데이트 확인…이 릴리스 페이지를 연다. 메뉴는 앱 메뉴의 'AfterTake에 관하여' 아래와 도움말에 업데이트 확인…이 있고, 설정 → 업데이트에 자동 확인 스위치와 지금 업데이트 확인…(또는 릴리스 페이지 열기…)이 있다. 키는 `build-app.sh`가 `AFTERTAKE_SPARKLE_FEED_URL`과 `AFTERTAKE_SPARKLE_PUBLIC_KEY`가 둘 다 있을 때만 쓰고, 하루 한 번 확인(`SUScheduledCheckInterval` 86400), 시스템 프로필은 보내지 않는다(`SUEnableSystemProfile` false). 피드는 GitHub 릴리스의 `appcast.xml`이고 `scripts/make-appcast.sh`가 키를 만들고(`--init-key`, 개인 키는 키체인에만) 서명된 appcast를 쓴다.

### 발매 전 점검표 (2026-12-13)

노래의 파일 메뉴, 고친 곡 저장 창, 자세히 쪽 완성본, 쉽게 쪽 끝난 곳에서 **발매 전 점검표…**를 연다. 일하는 막대와 파형에서 끌어 표시하는 방법은 그대로다. 점검표는 현재 결과를 확인됨·봐야 함·아직 안 함으로 보여 준다. 여섯 줄을 합쳐 발매 가능 여부를 결정하지 않는다.

1. **곡 점검**에서 `checkup.json`의 찾은 곳과 아직 남은 곳 수를 보고 새로 점검할 수 있다.
2. **선택된 수정본 품질**에서 선택한 수정본의 멜로디 변화와 이음새 경고를 센다. 옛 수정본에 검사 결과가 없으면 미점검으로 남는다.
3. **완성본 음량 · 트루 피크**에서 `master.json`의 통합 LUFS와 dBTP를 보고 목표 음량과 한도를 확인한다. 선택이나 설정이 바뀌면 완성본을 다시 만든다.
4. **스트리밍 코덱 미리듣기**에서 현재 완성본으로 Apple AAC 256, YouTube Opus 128, Spotify Vorbis 96을 만들고 `codec.json`의 초과 샘플과 피크를 본다. 빠진 버전이나 이전 완성본 결과로 확인을 끝내지 않는다.
5. **상업 사용 라이선스 점검**은 완성본의 `stem_provenance`에서 분리 모델과 가중치 이용 조건을 읽는다. 연구용·비상업용 표시는 다시 확인하도록 알린다. 원곡과 음원의 권리는 따로 확인해야 한다.
6. **유사 구간 후보 비교**에서 직접 고른 프로젝트 폴더나 파일만 비동기로 비교한다. 취소하거나 창을 닫으면 비교 작업을 멈춘다. 결과에서 전조·빠르기와 멜로디·화성·리듬을 각각 보고 내 곡 구간 듣기와 참고곡 구간 듣기로 번갈아 확인한다. 다른 구간을 누르거나 창을 닫으면 앞의 재생을 멈춘다. 결과는 창을 열어 둔 동안만 남는다.

### 쉽게 다듬기 (2026-12-13)

사용자: "이걸 사실은 SUNO로 곡 만들기 시작해보는 40~50대들도 써볼 수 있게 하고 싶단말이지..? (나중에 윈도우도 만들 수도 있겠지만)" 그리고 시안(`.omc/ui-redesign-1211/d-easy/`)을 보고 "추가 ㄱㄱ". 12-12의 작업대는 파형을 읽고 구간을 끌 줄 아는 사람의 화면이라, 노래 화면에 두 쪽을 둔다: **쉽게 다듬기**와 **자세히 고치기**. 자세히 쪽은 그대로다.

어느 쪽에서 일할지는 앱을 처음 켰을 때 한 번 고르고, 그 뒤에는 설정…(⌘,)에서 바꾼다(`songEasy`, `askSide`, `chooseSide`). 처음에는 위 막대에 전환 스위치를 두었는데(비트 화면처럼), 사용자가 써 보고 "쉽게 다듬기, 자세히 고치기는 설정화면에 두고 앱 처음에 켰을 때 고르게 하는게 좋을거같은데. 누를때마다 UI가 움직이니 좀 이상해"라고 해서 같은 날 옮겼다. 막대, 타임라인, 오른쪽 칸이 한 번에 다 바뀌는 것은 보는 방식 전환이 아니라 다른 화면으로 가는 일이라, 일하는 자리의 스위치로는 맞지 않았다. 지금은 두 막대 어디에도 전환이 없고 보기 메뉴의 항목도 없다.
- 처음 묻는 화면(`SideChooser`): 창 전체에 "어떤 화면으로 시작할까요?"와 카드 둘(쉽게 다듬기가 왼쪽, 흰 버튼), 아래에 "나중에 설정(⌘,)에서 바꿀 수 있어요". 이 Mac에서 아직 고른 적이 없을 때만 나온다(`songEasy` 값이 없을 때). 답하기 전에는 다른 화면이 없다.
- 설정 창(`SettingsView`): "노래 화면" 아래 같은 카드 둘, 지금 쪽에 체크. 누르면 열려 있는 노래 화면이 바로 바뀐다. 메뉴와 ⌘,만으로는 찾기 어려워서("설정이 화면에서도 열 수 있었음 좋겠어", 12-13) 화면에도 여는 버튼이 있다(`SettingsButton`): 쉬운 쪽 막대의 "설정" 글자 버튼(사용법 옆), 자세히 쪽 막대와 시작 화면의 톱니 아이콘. 전환 스위치를 막대에 되돌린 것이 아니라 같은 설정 창을 여는 것이다.
- 쉬운 쪽의 "사용법"에 한 줄: 파형과 모든 도구가 있는 화면은 설정에서 자세히 고치기를 고르면 나온다.
- 이 화면은 최소 크기(960×540)를 스스로 정한다. 정하지 않으면 줄바꿈하는 글의 "너비 0일 때 높이"가 창의 최소 높이가 되어 창이 화면 밖까지 커졌다.

두 쪽은 같은 마커, 같은 수정본, 같은 `marks.json`을 쓴다. 쉬운 쪽은 화면만 다르고 새 파일이나 새 엔진 명령이 없다. 그래서 한쪽에서 한 일은 다른 쪽에서 그대로 보이고, 계약(프로젝트 폴더)은 바뀌지 않았다.

쉬운 쪽에서 사람이 하는 일은 둘뿐이다: 거슬리는 소리를 알아채는 것, 고친 것이 나은지 듣고 정하는 것. 나머지는 앱이 한다.

- 곡을 열면 곡 점검이 한 번 저절로 돈다(점검한 적 없는 곡만, `easyOpened`). 찾은 곳은 오른쪽 칸(392pt) "거슬릴 만한 곳"에 듣는 사람의 말로 적힌다(`easyText`: dB, kHz, 치찰음 같은 말이 없다). 자리가 있는 것이 먼저, 곡 전체 이야기(고음이 막힘 등)는 그 뒤에 "괜찮아요"만 달고 나온다. 한 번에 넷까지 보이고 나머지는 "N곳 더 보기".
- 찾은 곳의 "들어 보기"는 그 자리 원본을 되풀이하고, "고쳐 보기"는 마커를 만들어 엔진이 제안한 이펙트로 수정본을 만들고 바로 들려준다(`easyAccept`). 마커 이름은 쉬운 말이다("ㅅ 소리가 따가워요").
- 거슬리는 곳은 파형에서 그 부분을 끌어 알린다. 놓는 순간 그 구간이 마커가 된다(`markRange`. 끄는 동안 빨간 띠와 "1:52–2:06"이 보인다. 4pt보다 덜 움직였으면 누른 것으로 친다). 처음에는 끌기가 없고 위 막대의 "여기가 거슬려요" 버튼이 방금 들은 5초에 마커를 붙였다(곡 전체가 보일 때 1pt가 약 0.3초라 끌기는 정밀하지 않다는 이유였다). 사용자가 써 보고 "여기가 거슬려요 말고 간단한 버전에서도 드래그 형태였음 좋겠어", 이어서 "여기가 거슬려요 버튼은 없애도 되지 않아?"라고 해서 12-13에 끌기를 넣고 버튼을 뺐다. 버튼이 없으니 방법은 목록 아래 한 줄이 말한다("다른 곳이 거슬리면 파형에서 그 부분을 끌어 표시하세요."). 잡은 자리가 어긋났으면 "조금 앞부터"(2초 앞으로), "더 길게"(3초 더 앞에서부터).
- 그다음 "어떤 소리가 거슬리나요?"에서 하나를 누른다. 쉬— 하는 잡음, 톡·틱 튀는 소리, 삐— 하고 울리는 소리, ㅅ 소리가 따가워요, 차갑고 쇳소리 같아요는 각각 이펙트 하나(광대역 잡음, 틱, 고정음, 디에서, 쉬머)만 켠다. "잘 모르겠어요"는 그 마커의 기본 이펙트다. 한 번에 고치는 것은 하나다.
- "가사나 발음이 이상해요", "멜로디가 마음에 안 들어요"를 고르면 그 자리를 직접 부르거나, 시각과 가사 자리를 적은 메모를 복사해 Suno에서 다시 만들 수 있다. 마커는 kind `other`(메모가 그 말) 또는 `melody`로 남는다.
- 수정본이 오면 "원본 | 수정본" 두 칸을 눌러 바꿔 듣고, "줄이는 정도"를 약하게 / 알맞게 / 세게로 고른다(`setEasyLevel`: 켜진 이펙트의 양을 0.3 / 0.5 / 0.8의 비율로 옮기고 다시 만든다). 다시 만드는 동안 수정본 칸은 "준비하는 중…"이고 원본이 들린다. 아래 버튼은 자세히 쪽과 같은 말이다: 이걸로 선택 / 원본 유지. 이걸로 선택이 검은 주 버튼이고, 지금 듣는 것이 이미 고른 것이면 버튼 대신 "✓ 선택됨"이라고 적는다(12-13 담백한 생김새).
- 고른 뒤에는 "고르기만 해서는 파일이 바뀌지 않아요. 다 고른 뒤 고친 곡 저장…을 누르면 새 파일이 만들어져요"가 보인다(Codex 19차·Grok: 선택과 저장을 섞어 아는 것이 첫 사용의 큰 걸림돌).
- 0.2초짜리 마커(ㅅ 하나)는 그대로 되풀이하면 따다닥 소리라 판단할 수 없다. 쉬운 쪽에서는 3초보다 짧은 마커를 앞뒤와 함께 3초로 들려준다(`loopRange`, `easyLoop`). 넓어지는 것은 듣는 범위뿐이고 마커와 수정본의 범위는 그대로다. 자세히 쪽은 마커 그대로 되풀이한다.
- 쉬운 쪽에서 마커를 열면 그 자리가 되풀이되며 재생된다(목록에서 열 때). 타임라인은 곡 전체 보기를 유지한다: 마커를 열어도 확대하지 않고, 쉬운 쪽으로 넘어올 때 곡 전체로 맞춘다(확대 버튼이 없어 돌아갈 길이 없기 때문).
- 쉬운 쪽에 없는 것: AI에게 맡기기와 AI 연결, 단축키 안내, 스펙트로그램, 수정본 트랙 줄과 차이 줄, 음표 줄, 스템, 완성본 화면, 재생 속도, 확대 버튼, 구간 반복 버튼. 전부 자세히 쪽에 있다. 크기 맞추기(LUFS)는 마커가 아니라 저장할 때의 일이라 쉬운 쪽 목록에 없다(Codex 20차).
- 글자는 본문 14.5pt, 버튼 높이 36pt(마지막에 고르는 두 버튼은 44pt)다(자세히 쪽 11–13pt). "사용법"은 네 줄짜리 순서와 못 하는 것 한 줄이다.

Codex 19차·20차와 Grok이 같이 말한 것: 전환 구조, 열자마자 훑기, 끌지 않고 버튼으로 짚기, 한 번에 하나를 말로 고치기, 크기는 저장에서, AI는 쉬운 길에서 빼기, 큰 글자를 기본으로, 못 하는 것은 Suno로 넘긴다고 정직하게 말하기. 둘 다 진짜 벽은 화면이 아니라 엔진 설치(터미널, uv)라고 했다.

아직 안 한 것:
- 엔진을 앱에 넣기(지금은 `uv`와 저장소가 있어야 한다). 이게 없으면 쉬운 쪽도 그 사람들 손에 닿지 않는다. 다음 순서다.
- 저장은 기존 "고친 곡 저장…" 창을 그대로 쓴다. 쉬운 말로 된 저장 요약(크기를 맞출지 한 번 묻기)은 없다.
- 견본 곡(둘 다 처음 한 바퀴에 좋다고 했다. 배포해도 되는 곡이 있어야 한다), Suno에서 그 부분을 다시 만드는 방법 안내.
- iPhone 앱은 이 쪽을 따라오지 않았다.
- 곡 점검이 도는 동안 앱 위 띠("곡 전체 점검 중…")와 칸의 "찾는 중…"이 같이 보인다.

시험 실행: `AFTERTAKE_EASY=1`(또는 `0`)로 쪽을 정한다(처음 묻는 화면도 안 나온다). 화면 사진 실행과 단위 테스트는 따로 말하지 않으면 자세히 쪽이고 묻지 않는다. 스크립트의 `settings` 단계가 설정 창을 연다.

### 노래 마커에서 직접 다시 부르기 (2026-12-13)

자세히 고치기의 열린 마커와 쉽게 다듬기의 소리 고르기·비교 화면에서 **직접 다시 부르기…**를 누른다. 재생이 멈추고 마커 이름, 밀리초까지 표시한 구간, 그 구간에 걸치는 가사(`lyrics.json`의 단어 시각에 가사 오프셋 반영)가 나온다. 점만 찍힌 마커라면 파형에서 다시 부를 부분을 끌어 표시한다.

1. `SongVocalRetake`는 `stems.json`이 로컬 분리(`Source.isLocalSplit`: `local-mlx`·`local-onnx`, 모델 이름은 보지 않는다)이고 발매해도 되는 가중치이며(`Split.releasableWeights`: `weights_license`가 연구용·비상업이 아니어야 한다. 하이브리드 4스템은 MUSDB18-HQ라 해당하지 않는다. `weights_license`가 없거나 빈 분리는 어느 엔진 버전도 쓰지 않으므로 출처를 모르는 것으로 보고, 라이선스를 읽기 전의 게이트가 받던 `kim-melband-roformer`(MIT)만 받는다) `sample_locked`, 잔차 −100 dB 미만, 현재 오디오 해시와 맞는지 확인한다. 목소리 파트는 `pitch_ok`여야 한다. 반주는 목소리를 뺀 나머지 전부다: 2분할은 `instrumental` 한 파일, 그보다 많으면 나머지 파트 WAV의 합(무음 파트 포함, 소리가 있는데 `pitch_ok`·`fix`가 false인 파트가 있으면 거절). 스템이 없거나 Suno 스템처럼 위상이 맞지 않으면 **로컬 보컬 분리 시작**으로 같은 창에서 `stems-local --mode vocals`를 실행한다. 기존 스템이 교체되고(Suno 스템은 보관되어 되돌릴 수 있다) 첫 실행에 모델을 받는다는 점을 먼저 알린다.
2. 헤드폰으로 마커 앞 2초부터 뒤 1초까지 반주를 들으며 부른다. 곡의 양 끝에서는 있는 만큼만 들려준다. 카운트인(꺼짐·1마디·2마디)은 분석한 빠르기, 없으면 120 BPM을 쓴다. 클릭이 끝나면 `BeatPlayer`와 `BeatRecorder`가 같은 시계로 시작한다. 반복할 때는 한 바퀴마다 새 테이크가 생긴다. 입력 모니터는 처음에 꺼져 있다. 마커 끝에 닿기 전에 멈춘 마지막 바퀴는 버린다.
3. 테이크를 누르면 그 목소리만 듣고 기본 테이크로 쓴다. 다른 줄에서 파형을 쓸면 그 부분을 바꿔 부른 것으로 조합한다. 비트와 같은 `AudioTake`·`CompSegment`와 `BeatAudioClipLoader`를 써서 지연 보정 후 구간 경계를 교차 페이드한다. 선택한 테이크의 보정값과 목소리 크기(−12~+12 dB)를 조절한다. **반주 + 내 목소리 미리듣기**는 마커 안에서 새 목소리를 양 끝 10 ms(480프레임) 코사인으로 넣고 뺀다. 원래 목소리는 마커 시작에서 **경계 페이드**(10·80·150 ms, 기본 80 ms, 마커 길이로 제한)에 걸쳐 끝 울림을 줄이고, 마커 끝에서는 10 ms에 돌아온다. **공간감 맞추기**(0–0.4, 기본 0)는 새 목소리에 직접음 탭이 없는 고정 스테레오 초기 반사(7–26 ms)와 60 ms까지의 성긴 확산 꼬리(고정 시드, 단위 에너지)를 더한다. 0이면 마른 이음과 샘플 단위로 같다. 앞뒤 여유 구간에는 원래 목소리가 들린다.
4. **수정본으로 넣기**를 누르면 미리듣기와 같은 믹스를 임시 48 kHz WAV로 쓴다. 앱은 마커를 저장하고 `add-candidate --mark <id> --offset <시작초> --no-align --xfade-ms 0 --retake-range <마커시작> <마커끝> --json`을 호출한다. 엔진이 마커 밖은 원곡의 샘플을 그대로 쓰고 이음새와 멜로디를 검사한다. 저장 직전에도 마커 ID와 범위를 확인하고, 엔진만 잠금 안에서 마커별 다음 번호를 매겨 `candidates.json`을 원자적으로 저장한다. 원곡과 기존 수정본은 그대로 남는다.
5. 앱은 새 ID로 해당 마커의 재생 슬롯을 열고 Link로 iPhone에 변경을 알린다. 원본은 0, 첫 수정본은 1이다. 기존 수정본이 있으면 새 번호를 쓰며, 9번 다음부터는 비교 목록이나 원본 전환 키로 듣는다. 최종 선택은 **이걸로 선택**을 누를 때만 바뀐다. 창을 닫으면 임시 폴더의 녹음과 믹스는 정리된다. 노래에서 비트 문서를 만들거나 바꾸지 않는다.

### 담백한 생김새 (2026-12-13)

사용자: "뭔가.. 너무 딱딱해", "이전에 내가 DAW처럼 해달라 했었는데 너무 거기에 맞췄나바 ㅠ 앱이 좀 정감이 없어". DAW를 따르자던 것은 화면의 짜임(트랙 줄, 차이 줄, 한 번에 한 가지 일) 이야기였고, 검고 각진 겉모습까지는 아니었다. 색만 바꾼 시안("이게 최선이야..?"), 파형을 뺀 시안("너무 간소화야. 가운데에 파형은 그래도 전체적으로 보여야지"), 따뜻하게 꾸민 시안("오히려 정신없어 ; 깔끔해야지"), 손글씨("너무 안어울리긴 한다"), 펜 동그라미("동그라미는 좀 요상해")를 거쳐 `.omc/ui-redesign-1211/d-plain/`을 골랐다("훨 낫네"). 짜임은 12-12 그대로고 겉모습만 바뀌었다. 아래 절들의 색 설명(초록, 노랑, 칠한 깃발)과 다르면 이 절이 맞다. 바꾸기 전 소스는 `d-plain/before-src/`에 있다.

- 바탕은 흰색 하나다(어두운 화면은 시스템 회색 `#1C1C1E`. 검정에 가까운 바탕은 쓰지 않는다). 칸, 트랙, 오른쪽 칸이 같은 바탕이고 그 사이는 가는 선 하나다(`Theme.hairline`).
- 색의 역할은 셋이다. 파랑은 소리(파형은 옅은 파랑 `Theme.wave`, 지금 듣는 것과 재생이 지나간 자리는 진한 파랑 `Theme.waveNow`), 빨강은 마커와 들여다볼 곳(`Theme.markTone`), 검정은 주 버튼(`Theme.ink`). 초록과 노랑은 뺐다: 지금 듣는 수정본과 구간 반복은 진한 파랑, "선택됨"은 검정 글자다.
- 버튼은 세 가지다. 검은 주 버튼(화면에 하나), 흰 바탕에 테두리(`OutlineButtonStyle`, `Theme.edge`), 작은 글자 버튼(`TextButtonStyle`, 밑줄 없음). 켜고 끄는 버튼은 켜지면 테두리가 검어진다(색을 채우는 것은 틴트를 준 때만).
- 묶음은 테두리 없는 옅은 회색 판이다(`StudioCard`, `Theme.well`, 모서리 12). 판 안의 줄은 가는 선으로 나눈다. 고르는 스위치(`Segmented`)는 회색 홈에 흰 칸이고, 이 생김새의 그림자는 그 흰 칸에만 있다. 알약 모양, 그라데이션, 손글씨, 펜 동그라미는 없다.
- 회색 글자(`Theme.sub`)는 시안보다 한 단계 진하다(`#6E6E73`). 시안의 `#8E8E93`은 흰 바탕에서 3.26:1이라 40–50대가 읽기에 옅다(Codex 23차).

자세히 고치기:
- 위 막대(54pt): ‹ 곡 목록과 곡 이름, 처음으로와 재생, 표시 창(상자와 칸막이 없이 글자만), 마커 추가와 고친 곡 저장…은 테두리 버튼. 이름 아래 "노래 다듬기" 글은 뺐다.
- 파형: 조각 바탕과 테두리 없이 파형만 그린다. 채널 이름은 L·R이 아니라 "왼쪽", "오른쪽"이다.
- 수정본 트랙 줄: 줄 전체의 색 바탕이 없다. 듣는 조각은 흰 바탕에 진한 파랑 테두리, 나머지는 옅은 회색이다. "선택됨"은 검정 글자다.
- 마커 깃발은 막대 없는 작은 칩이다: 흰 바탕에 빨간 테두리(고를 것이 있으면 옅은 빨강 바탕, 끝난 것은 회색, 열린 것은 테두리가 굵다). 목록의 번호 핀도 같다.
- 곡 전체 줄의 보는 범위 틀은 확대했을 때만 그린다. 구간 줄은 회색 둥근 조각이다.

쉽게 다듬기:
- 가운데는 곡 전체 파형 하나다(`EasyStage`, `UI/EasyStage.swift`). 채널을 나누지 않은 가는 막대(2pt, 4pt 간격)이고, 위에 시간 눈금, 아래에 가사 한 줄이 있다. 스펙트로그램, 트랙 줄, 구간 줄, 확대는 없다.
- 들여다볼 곳(`easyPlaces`: 모든 마커와 곡 점검이 찾은 자리)은 파형 위에 옅은 띠와 글자("0:40 ㅅ 소리")로 놓인다. 기다리는 곳은 빨강(띠 안의 막대도 빨강), 끝난 곳은 회색("고친 곳", "원본 유지")이다. 띠를 누르면 그 마커가 열리거나, 찾은 자리면 그곳을 들려준다. 빈 곳을 누르면 거기로 가고, 끌면 그 구간이 새 마커가 된다(띠 위에서 끌기 시작해도 된다. 누른 것인지 끈 것인지는 마우스를 뗄 때 정한다).
- 위 막대: ‹ 곡 목록, 곡 이름, 재생과 시각, 되돌리기, 사용법, 설정, 고친 곡 저장…(고를 것이 남지 않고 고른 것이 있으면 검은 주 버튼, 그 전에는 테두리 버튼). 칸 아래에 있던 저장 줄은 없앴다.
- 오른쪽 칸(392pt)은 제목 "거슬릴 만한 곳"과 한 줄 안내, 그 아래 판 하나에 기다리는 마커와 찾은 곳이 차례로 놓인다. 기다리는 마커가 있으면 안내는 "고를 곳이 N곳 남았어요"다. 곡 전체 이야기(고음이 막힘 등)는 따로 판 하나씩이고, "끝난 곳" 아래에 끝난 마커의 판이 있다.
- ‹ 곡 목록(`closeProject`)은 곡을 닫고 시작 화면("무엇을 시작할까요?"와 최근 작업)으로 간다. 저장할 것을 먼저 쓰고, 프로젝트 폴더는 건드리지 않는다. 자세히 쪽 막대에도 같은 버튼이 있다.

검토(23차, 펜 동그라미가 있던 시안): Codex만 답했다(Antigravity는 300초 안에 답이 없었고 Grok은 무료 사용량이 끝났다). 기록은 `d-plain/consult/codex.md`.
- 받은 것: 회색 글자 대비, 어두운 화면의 파형을 한 단계 밝게, 누를 수 없는 큰 "이걸로 선택" 대신 "✓ 선택됨".
- 두고 간 것: 안내가 "먼저 들어 보세요"인데 검은 버튼은 고쳐 보기다(들어 보기를 주 버튼으로 하자는 의견). 빨강이 마커, 찾은 곳, 차이 줄에 다 쓰인다. 곡 전체 이야기가 세 번째 찾은 곳처럼 보인다(판을 따로 둔 데서 멈췄다). 자세히 쪽에서 재생선이 조작부와 범위 끝을 가로지른다.

아직 안 한 것: 비트 화면은 색과 버튼만 따라왔다(자기 화면의 짜임과 쉽게 만들기 | 자세히 고치기 스위치는 그대로). iPhone. 영어·일본어·중국어 화면은 글자만 넣고 눈으로 보지 않았다.

### 작업대 개편 (2026-12-12)

사용자: "마스터링이나 DAW앱들같은걸 좀 본따야지." 아홉 가지 배치 중 "트랙 줄 + 차이 줄 + 스펙트로그램 두 장"을 골랐고("네 의견대로 ㄱㄱ"), 시안은 `.omc/ui-redesign-1211/d-final/`에 있다. 아래의 예전 설명과 다르면 이 절이 맞다.

- 모양: 평평한 면과 가는 선. 그림자, 볼록한 버튼 면, 빛 번짐은 없다. 버튼은 세 종류 그대로지만 글자 버튼에 밑줄이 없다(굵은 글자와 옅은 판). 사용자가 밑줄 링크를 "옛날 웹페이지"처럼 봤다.
- 색은 상태만 말한다.
  - 파랑은 원본, 초록은 지금 듣는 수정본과 고른 것, 산호색은 마커, 노랑은 구간 반복, 옅은 빨강은 차이다.
  - 마커의 색은 유형이 아니라 상태다. 칠한 산호색은 고를 수정본이 있는 마커, 테두리만 있는 것은 아직 고를 것이 없는 마커(새 마커, 요청 대기), 회색은 끝난 마커. 유형은 글자로만 적는다.
- 위 막대: 곡 이름, 처음으로와 재생, 표시 창, 구간 반복(`L`), 좌우 레벨, 속도, 확대, 되돌리기, 마커 추가(`M`), 고친 곡 저장….
  - 표시 창은 폭이 고정이다: 시각과 곡 길이, "듣는 중"(원본, 수정본 N, 차이: 수정본 N, 완성본), 작업 중인 구간(열린 마커, 선택, 반복). 마커를 열어도 재생 버튼이 자리를 옮기지 않는다.
  - 레벨은 재생 위치에서 앞으로 40ms의 최대값을 −48~0 dBFS로 그린다(`AppModel.levels(at:)`). 재생기의 출력을 재는 것이 아니라 듣는 소리의 파형을 읽는다. 멈추면 비어 있다.
  - 창이 좁아지면 차례로 뺀다: 속도 버튼 네 개(메뉴가 된다), 단축키 글자와 확대 아이콘, 레벨과 "듣는 중", 그리고 곡 이름과 "구간 반복" 글자와 두 번째 저장 버튼. 960pt에서도 한 줄이다.
  - 원본 | 수정본 스위치는 완성본이 있거나, 마커 없는 수정본이 있거나, 수정본을 듣는 중일 때만 위 막대에 있다. 수정본이 있는 마커를 열면 타임라인으로 간다.
- 타임라인: 왼쪽 196pt는 줄 이름 칸이다.
  - 고정 줄(위에서부터): 곡 전체(지금 보는 자리의 틀, 마커 점. 누르거나 끌면 보는 자리가 옮겨진다), 시간 눈금(반복 구간은 노란 띠), 구간, 마커(번호 깃발. 열린 마커는 메모까지), 가사.
    - 구간 줄은 가사에 구간 이름(`section`)이 하나도 없으면, 가사 줄은 가사가 없으면 줄 자체가 없다(높이 0, `TimelineLayout.hasSections` / `hasLyrics`). 둘 다 없으면 고정 줄은 158pt가 아니라 96pt이고 남은 자리는 아래 줄이 쓴다. 빈 줄은 "아직 안 읽힌 것"처럼 보였다.
  - 줄 접기와 줄 이름 칸(2026-12-13). 사용자: "목록(row)이 진짜 많잖아? 뭐 아이콘같은걸 그려준다거나, 접고 펼칠 수 있게 해주거나 하면 좋을거같아." 수정본이 일곱 개인 마커를 열면 줄이 스무 개쯤 되고 스펙트로그램이 화면 밖으로 밀려났다.
    - 접는 묶음은 넷이다(`TimelineLayout.Group`): 열린 마커의 수정본, 스펙트로그램, 음표, 스템. 원본과 차이는 접지 않는다(차이는 비교하는 수정본이 무엇을 바꿨는지 보는 줄이라 늘 있어야 한다).
    - 묶음 머리는 줄 이름 칸의 한 칸이다: 높이 28pt(수정본 묶음은 스위치가 놓여 36pt), 칸 바탕만 한 단계 짙은 회색(`Theme.well`), 화살표(접힘 ▸, 펼침 ▾), 아이콘, 이름. 포인터를 올리면 그 칸만 더 짙어지고(`wellShade`) 손가락 커서가 된다. 접힌 묶음은 이 한 줄만 남는다. 스펙트로그램과 음표는 펼쳤을 때 줄 맨 위 28pt가 머리다.
    - 수정본 묶음을 접으면 비교 중인 수정본 한 줄(`compareFix`, 없으면 첫 수정본)과 차이만 남는다. 숫자 키는 줄이 안 보여도 그 수정본을 틀고, 그러면 남은 한 줄이 그 수정본으로 바뀐다.
      - 수정본이 4개 이상인 마커는 접힌 채로 열리고 3개까지는 펼친 채로 열린다(`AppModel.takeFoldAt`). 손으로 접거나 편 것은 그 마커에 한해 앱을 끌 때까지 남는다(`takeFoldChoice`, 저장하지 않는다). 다른 곡을 열거나 곡을 닫으면 지운다.
      - 마커를 연 채로 수정본이 늘어 4개가 되어도 접지 않는다. 새로 온 줄이 오자마자 사라지기 때문이다. 다시 열면 규칙대로 접힌다.
      - 수정본이 하나뿐인 마커는 접을 것이 없다: 화살표를 그리지 않고 머리를 눌러도 아무 일이 없다(⌘1도 꺼져 있다).
    - 음표는 보이는 악기가 없으면(`notePart == nil`) 접힌 줄이다. 펼치면 마지막에 보던 악기, 없으면 보컬, 그것도 없으면 첫 악기다. 접으면 고른 음은 놓는다. 악기가 여럿인 곡에서는 머리의 화살표와 아이콘 자리(x < 36)가 접기이고 악기 이름 쪽은 악기 메뉴다.
    - 스템을 접어도(`showStems`, 앱을 꺼도 남는다) 솔로와 뮤트는 그대로다. 그래서 접힌 줄 오른쪽에 "솔로 N"(파랑), "뮤트 N"(주황)을 적는다. 적지 않으면 소리가 달라진 까닭이 화면에 없다. 펼친 스템의 머리에서는 버튼 열 이름(음표 · 솔로 · 뮤트) 왼쪽이 접기다.
    - 열린 마커에서 스펙트로그램 아래에 접힌 줄만 있으면 스펙트로그램이 그 줄 높이(28 또는 56pt)만큼만 자리를 남겨, 스크롤 없이 보인다. 펼친 줄이 있으면 전처럼 34pt 띠만 남기고 스크롤로 닿는다.
    - 보기 메뉴: ⌘1 수정본 줄 모두 보기, ⌘2 스펙트로그램 보기, ⌘3 음표 보기, ⌘4 스템 줄 보기. 위에서 아래로 줄 순서와 같다. 메뉴와 `AFTERTAKE_TAKES`는 뒤집지 않고 상태를 정해 준다(`setTakesFolded`, `setNotesShown`).
    - 줄 이름 칸은 세 열이다: 화살표(가운데 x 8), 그림(14~32: 숫자 키캡이나 아이콘), 글자(x 40부터). 스템 줄의 악기 이름은 묶음 머리의 아이콘 아래(x 16)에서 시작한다.
    - 아이콘은 줄의 종류만 말한다. 회색 한 가지(`Theme.sub`), 11pt, 가는 굵기의 SF Symbol이다: 곡 전체 `map`, 시간 눈금 `metronome`(BPM이 있을 때), 구간 `rectangle.split.3x1`, 마커 `flag`, 가사 `text.alignleft`, 원본 `waveform`, 수정본 묶음 `rectangle.stack`, 차이 `plusminus`, 음표 `music.note`, 스템 `slider.vertical.3`. 스펙트로그램은 맞는 기호가 없어 가로 막대 셋(위가 옅고 아래가 진함)을 직접 그린다. 수정본 줄은 숫자 키캡이, 스템 줄은 버튼이 이미 있어서 아이콘이 없다. 악기마다 다른 아이콘은 두지 않는다(14개 악기 중 기호가 있는 것은 4개뿐이었고, 무지개 아이콘은 담백한 생김새에 어긋난다).
    - 듣는 줄은 줄 이름 칸에서 스피커 그림 하나로만 표시한다(파랑). "듣는 중" 글자는 위 막대의 표시 창과 툴팁에 있다. 글자를 빼서 수정본 이름이 30pt쯤 더 보인다. 차이를 듣는 동안에는 차이 줄에만 빨간 스피커가 붙는다.
    - 글자 위계: 고정 줄 이름은 12pt 보통 굵기의 한 단계 옅은 색, 원본과 차이와 묶음 머리는 12.5pt 굵은 글씨다. 묶음과 묶음 사이의 선은 `Theme.hairline`, 묶음 안의 선은 더 옅은 `Theme.line2`다.
    - VoiceOver: 깃발 다음에 묶음 머리가 위에서 아래로 버튼으로 읽힌다(이름, "펼쳐짐" 또는 "접힘").
  - 원본: 좌우 채널을 따로 그린다.
  - 수정본이 있는 마커를 열면 원본 아래에 이어진다.
    - 접는 줄 "마커 N의 수정본 M개": `[원본 0 | 수정본 N]` 스위치, "` 오가기", "차이 듣기 `R`"이 여기 한 곳에만 있다. 접혀 있어도 똑같이 있다(접는 규칙은 위 "줄 접기").
    - 수정본마다 한 줄: 그 수정본이 바꾼 구간에만 조각이 놓인다. 듣는 줄만 초록이고 줄 이름 칸에 스피커가 붙는다(조각뿐 아니라 줄 전체에 옅은 초록 바탕이 깔린다. 밝은 화면에서 조각만으로는 눈에 덜 띄었다). 줄을 누르면 그 수정본을 듣는다. 강도 묶음도 줄을 따로 가진다(약하게, 보통, 세게가 각각 한 줄). 묶음의 첫 줄은 이름 아래에 강도를 적고, 바로 이어지는 같은 묶음의 줄은 이름을 되풀이하지 않고 강도만 적는다("치익 소리 줄임 / 약하게", "보통", "세게"). 툴팁은 온전한 이름이다.
    - "차이" 줄: 원본과 비교하는 수정본의 차이. 줄 높이에 맞춰 키워 그리므로 끝에 "최고 −24 dB (확대)"처럼 실제 크기를 적는다(원본 줄 옆에서 고친 양이 커 보이지 않게). 줄 이름은 "원본과 수정본 N의 차이"다. 음을 옮긴 수정본에서는 "덜어낸 소리"가 틀린 말이다. 누르면 차이를 듣는다.
    - 스펙트로그램 두 장: 위는 원본, 아래는 비교하는 수정본. 마커의 대역은 테두리만 있는 네모이고, 마커 구간은 양 끝의 가는 선이다(색을 덮지 않는다). 다른 줄에서는 마커 구간이 옅은 산호색으로 칠해진다.
    - 음표와 스템 줄은 그 아래에 있고 스크롤로 닿는다(접어 두면 스크롤 없이 보인다). 마커를 열면 세로 스크롤은 맨 위로 온다.
  - 스템 줄은 회색이다. 파랑은 원본 한 줄만 쓴다.
  - 마커를 열면 그 구간이 화면 가운데로 확대된다(길이의 6배, 최소 3초).
  - 스펙트로그램 스위치(보기 메뉴 ⌘2, 묶음 머리)는 하나지만 기억은 두 가지다. 수정본이 있는 마커를 연 동안에는 켜짐이 기본(`showSpectrumAtMarker`), 그 밖에는 예전처럼 꺼짐이 기본(`showSpectrum`)이고 접힌 줄로 남는다.
- 오른쪽 칸(344pt)은 한 번에 한 가지 일만 보인다(2026-12-13). 쉬는 화면은 마커 목록, 도구 하나를 열면 그 도구, 마커를 열면 그 마커다.
  - 왜: 12-12 판은 목록을 늘 보이게 하고 그 아래에 열린 마커를, 닫혀 있으면 곡 점검·스템·완성본을 펼쳐 두었다. 만든 앱을 쓴 사용자의 말: "우측 마커 pane이 너무 복잡한거같아. 선택 안했을때도 뭐가 많아서 뭐가뭔지 모르겠는데, 선택을 한 상태에서도 뭐가뭔지". 한 칸에 마커 고르기, 곡 전체 도구, 마커 하나 다루기가 같은 무게로 있었다. 시안은 `.omc/ui-redesign-1211/d-pane/`(지금과 제안을 나란히), 사용자: "이 방향이 나은듯".
  - 쉬는 화면: 머리 "마커 목록 N"과 "N곳 중 M곳 끝남", 고를 것이 있으면 주 버튼 "다음 고를 곳"(갈 마커의 번호와 이름), 목록, 마커 없는 수정본. 맨 아래에 도구 세 줄(`PaneTools`: 곡 점검, 스템, 완성본)과 저장 막대.
    - 목록은 상태별 묶음이다: 고를 것, 요청 대기, 새 마커, 끝남. 한 줄에 깃발, 이름, 시각, 상태("수정본 N개", 선택됨, 원본 유지).
    - 도구 줄은 이름, 지금 상태, ›. 상태 글: 곡 점검은 "아직 안 함 / 점검 중… / 원곡에서 확인할 것 N개 / 문제 없음 / 모두 확인함", 스템은 "없음 / N개 / 나누는 중…", 완성본은 "3:58, −16.6 LUFS / 선택이나 설정이 바뀌었어요 / 선택한 수정본 N개 / 만드는 중…". 사용자가 볼 것이 있는 줄만 진한 글씨와 강조색이다("확인할 것", "바뀌었어요"). "원곡에서"는 끝난 마커 수 옆에서 모순처럼 읽히지 않게 넣었다(Codex 18차).
  - 도구 화면: 줄을 누르면 그 도구만 칸에 열리고 머리는 "‹ 마커 목록"이 된다. 내용은 전과 같고 접는 머리가 제목이 됐다(`DisclosureHeader(folds: false)`). 세 도구는 보이지 않을 때도 살아 있어서 점검이나 분리가 돌던 상태가 남는다. 스템 버튼 설명(솔로, 뮤트, 음표와 두 문단)은 한 번 읽으면 되는 글이라 `?` 뒤로 갔다.
  - 마커 화면: 목록은 머리 한 줄로 접힌다: "‹ 마커 목록"(`Esc`), "다음 고를 곳", "1 / 6 ⌄", ∧ ∨(`↑` `↓`).
    - "1 / 6"을 누르면 목록 전체가 칸 안에서 마커 위로 내려온다(높이 336pt까지, 아래는 어둡게). 줄을 누르면 그 마커로 가고 접힌다. 12-12에 목록을 늘 보이게 한 이유(다른 마커로 바로 가기)는 이것으로 남긴다. ∧ ∨만으로는 1번에서 5번으로 갈 때 사이 마커를 다 열어야 하고, 이제 여는 것마다 소리가 바뀐다(Codex 18차). 팝오버가 아니라 칸 안에 그린다.
    - 위에서부터: 깃발과 이름과 `•••`, 한 줄 사실(가사 위치, 구간, 유형)과 음·대역(있을 때)과 메모, "들어 보고 고르기", "수정본 더 만들기"(`AI에게 맡기기`, `직접 수정`).
    - "들어 보고 고르기"는 이 마커에서 들을 수 있는 소리를 줄로 놓는다(`ListenRow(bar: true)`): 0 원본, 그리고 수정본마다 숫자 키, 이름, 한 일 한 줄. 줄을 누르면 그 소리가 난다. 듣는 줄은 왼쪽 띠와 밝은 바탕, 고른 줄은 "✓ 선택됨"(원본이면 "✓ 원본 유지")이다. 듣는 것과 고른 것은 다른 표시라 둘이 달라도 헷갈리지 않는다. 듣는 줄에는 차이 듣기와 멜로디·빠진 소리 알림이 붙는다. "선택 취소"는 제목 줄 오른쪽에 있다(고른 수정본이 지워져 줄이 없어도 되돌릴 수 있게). 타임라인의 수정본 줄과 겹치지만, 타임라인은 어디가 다른지를, 이 줄들은 무엇을 남길지를 보인다.
    - 결정 버튼 `이걸로 선택 | 원본 유지 | 보관`(Mac과 iPhone이 같은 순서)은 칸 맨 아래에 붙어 있다(`DecisionBar`). 수정본이 많거나 직접 수정 카드를 펼쳐 화면이 길어져도 닿는다. 자리는 늘 같고, 지금 듣는 소리를 받는 버튼 하나만 채운 버튼이다. 시안은 듣는 줄에 따라 이름이 바뀌는 버튼 하나였는데, 숫자 키로 듣는 소리를 바꾸면 포인터 밑 버튼의 뜻이 바뀌어서 자리를 고정했다(Codex 18차).
    - `•••`: 유형 바꾸기, 비슷한 곳 찾기(누르면 화면 아래에 열린다. 전에 찾은 것이 있으면 누르지 않아도 보인다), 마커 삭제(`Delete`).
    - 비교할 것이 없는 마커(새 마커, 요청 대기)는 정보(유형, 위치, 구간, 메모)가 펼쳐진 채로 먼저 오고, `원본 유지` 하나와 "새 수정본"이 그 아래다. 다음에 할 일이 유형과 메모이기 때문이다. 아래 결정 막대는 비교할 것이 생기면 나온다. 순서는 마커를 열 때 정해지고, 연 채로 수정본이 생겨도 바뀌지 않는다.
  - 마커를 지운 뒤의 "되돌리기"는 밑줄 글자가 아니라 버튼 면이다(밑줄 금지, 12-12).
  - 좁은 창에서는 위 막대가 `고친 곡 저장…`을 뺀다(칸에 하나 있다는 전제). 그런데 마커를 열면 칸 아래가 결정 버튼으로 바뀌어 저장 버튼이 어디에도 없었다(⌘S뿐). 위 막대가 저장을 뺀 폭에서는 마커를 연 채로도 결정 버튼 아래에 저장 막대가 남는다(`BarHasSave`, Codex 19차가 짚음).
  - 저장 막대의 설명 글은 가운뎃점 대신 쉼표로 잇는다("원곡 다듬기, 파일로 저장", "마커 N 위치 변경됨, 다시 만들기 필요"). 완성본 화면 안과 연결 시트, 비트 화면에는 가운뎃점으로 이은 글이 아직 남아 있다(남은 일).
  - iPhone은 아직 12-12 구조다(같은 줄 목록으로 옮기는 것은 남은 일).
  - 12-12 판은 칸에서 비교 듣기 목록을 없애고 "듣는 중" 한 덩어리만 두었다(고르는 곳은 타임라인의 줄과 숫자 키). 12-13에 줄 목록이 돌아왔다: 칸만 보고는 무엇을 들을 수 있고 무엇을 골랐는지 알 수 없었다. "보관"은 듣는 수정본을 접어 두고, 보관한 것은 줄 목록 아래에 남는다.

- 2026-12-13, 앱 안에서 클릭과 키 입력을 재생하는 점검(README "Debugging"의 `AFTERTAKE_SCRIPT`)으로 찾아 고친 것:
  - 노래 화면의 위 막대는 자리가 모자라면 키 표시(L, M, 0)를 먼저 빼고 확대 버튼은 그다음에 뺀다. 완성본이 생겨 `원본 | 완성본` 스위치가 들어오면 1440pt 창에서 확대 버튼이 사라졌었다.
  - 오류 알림(창 맨 위)의 설명 글은 4줄까지만 보인다. 전부 보이게(fixedSize) 두면 창의 최소 높이를 잴 때 글이 한 글자씩 줄바꿈된 높이로 계산되어, 가져오기에 실패하는 순간 창이 1440×2227로 늘어났다.
- 2026-12-13, 그 점검과 고친 것을 Codex가 리뷰했다(17차). 받아들인 것:
  - 점검용 코드(`DebugScript`, `AFTERTAKE_SCRIPT_BACKGROUND`, `AFTERTAKE_SILENT`)는 디버그 빌드에만 들어간다(`#if DEBUG || AFTERTAKE_TESTHOOKS`). `scripts/build-app.sh`가 만드는 배포용 묶음에는 없다. 점검이 클릭한 뷰의 클래스에 건 첫 클릭 받기는 마지막 단계가 끝나면 되돌린다. 잘못 적은 숫자와 `#0`은 앱을 멈추지 않고, 저장하지 못한 그림과 파일은 로그에 `FAILED`로 남는다. 정해진 시간만큼 기다리는 대신 `until`로 상태를 기다린다.
  - engine 폴더가 없을 때(앱만 다른 곳으로 옮겼을 때)는 uv를 실행하기 전에 "엔진 폴더를 찾지 못했어요"라고 알린다. 그전에는 uv의 영어 오류가 그대로 떴고, 안내 시트는 uv가 있는데도 uv를 설치하라고 했다. 시트는 이제 uv가 없을 때만 설치 명령을, engine 폴더가 없을 때는 찾은 경로와 앱을 원래 자리에 두라는 말을 보인다.
  - 수정본을 고른 마커를 다시 열어 원본을 듣는 중이면 `원본 유지`는 채운 버튼이 아니라 테두리 버튼이다. 가장 눈에 띄는 버튼이 고른 것을 되돌리는 버튼이었다. 같은 날 사용자가 고른 수정본부터 들리게 정했다(아래 "수정본을 고른 마커를 열면").
  - 고친 곡 저장 시트의 "수정본을 아직 고르지 않은 마커는 원본 그대로 저장돼요"는 고를 것과 같은 색이다(주석 색이라 지나치기 쉬웠다).
  - 믹서: 채널(`BeatMixerStrip`), 리턴, 마스터가 비트 모델을 지켜본다(`@ObservedObject`). 들고만 있어서, 채널을 눌러 고르거나 트랙 머리에서 골라도 고른 표시(밝은 바탕과 윗줄)가 앞서 고른 채널에 남았다(리뷰 뒤 점검에서 찾음). 고른 채널을 보이게 하는 계산은 하나다(`reveal`): 이미 다 보이면 움직이지 않고, 왼쪽에 있으면 그 채널을 왼쪽 끝에, 오른쪽에 있으면 그 채널이 들어오면서 왼쪽 끝에 채널 하나가 온전히 오는 자리로 간다. 믹서를 열 때와 다른 곳에서 고를 때가 같다.
  - 오토메이션의 `대상`은 고른 채널을 따라간다(고른 채널이 없으면 마스터). 킥을 고른 채 열어도 마스터였다.
  - 받아들이지 않은 것: 오른쪽 끝에서 잘린 채널(가로로 더 있다는 표시다. 채널을 모두 온전히 맞추면 스크롤 막대가 숨는 설정에서 더 있다는 것을 알 수 없다), 위 막대의 구간 이름이 고른 구간이 아니라 재생 위치의 구간인 것(위치 표시다), 저장한 곡이 마커 밖 0.75초까지 달라지는 것(`PAD`, 위 "렌더"대로다).

#### 비트 화면 (같은 작업대, 2026-12-12)

시안은 `d-final/mac-beat-easy-*`, `mac-beat-mixer-*`. 아래 "비트부터" 절의 화면 설명과 다르면 여기가 맞다.

- 위 막대는 두 모드가 같고 노래 화면의 막대와 같은 모양이다: 이름과 "비트", `쉽게 만들기 | 자세히 고치기`, 처음으로와 재생, 표시 창(시각과 길이, 구간, 마디, 빠르기, 키), 구간 반복(`L`), 좌우 레벨, MIDI 내보내기, 반주 파일 만들기.
  - 자세히 고치기에는 메트로놈, 녹음(`R`), 되돌리기, ⋯ 메뉴가 더 있다. ⋯ 메뉴: 카운트인, 입력 모니터, 빠르기와 키…, MIDI 기기 설정…, 곡에서 오디오 가져오기…, 곡 다듬기로 열기.
  - 정확한 빠르기와 키는 표시 창의 빠르기나 키 칸을 누르면 뜨는 창에서 고친다(두드려 맞추기 포함).
  - 재생 버튼과 Space는 두 모드 모두 그냥 재생과 멈춤이다. "전체 듣기"와 "이 구간만 계속 듣기"는 없앴다. 곡 전체는 구간 반복을 끈 것이다.
  - 창이 좁아지면 노래 화면처럼 차례로 뺀다. 최소 창은 960×540이다.
- 타임라인도 두 모드가 같다. 왼쪽 줄 이름 칸은 196pt(창이 1180pt보다 좁으면 150pt).
  - 마디 눈금(반복하는 구간 위에 노란 띠, 줄 머리에 "트랙 추가"), 구간(고른 구간이 밝다. 줄 머리에 "구간 추가". 이름 바꾸기, 복제, 옮기기, 지우기는 고른 구간의 ⋯와 오른쪽 클릭, 길이는 오른쪽 끝), 코드, 그리고 트랙마다 한 줄.
  - 트랙 줄에는 실제 음표가 구간 조각 안에 작게 그려진다. 고른 구간의 조각만 파랑이고 나머지는 회색이다(트랙마다 색을 주지 않는다).
  - 쉽게 만들기는 드럼이 한 줄, 자세히 고치기는 드럼 소리마다 한 줄이고 줄 머리에 솔로와 뮤트가 있다.
- 쉽게 만들기:
  - "소리 세기" 줄: 구간마다 조용히, 보통, 꽉 차게의 계단이다. 누르면 그 구간을 고르고, 위아래로 끌면 세기가 바뀐다.
  - 구간을 고르면 그 구간이 반복된다(구간 반복 켜짐).
  - 오른쪽 칸의 "3단계 중 N단계"는 한 번 듣거나 고치거나 구간을 고르면 2단계, 반주 파일을 만들면 3단계다.
  - 타임라인 아래에 고른 구간의 칸: 소리 세기 카드 세 장, 길이(조금 짧게, 조금 길게), 복제, 구간 관리.
  - 오른쪽 칸(344pt)은 세 단계다: 느낌 고르기(한 줄 요약과 "고치기"; 펼치면 스타일, 빠르기, 두드려 맞추기, 분위기), 구간 세기 다듬기(구간 목록), 반주 파일 만들고 AI에게 요청. 그 아래에 안내 한 줄과 "AI와 같이 고치기 복사", 맨 아래에 되돌리기.
- 자세히 고치기: 타임라인 아래에 편집 탭 넷이 있다. 구간과 패턴(드럼 패턴, 드럼 칸, 칸별 설정, 필인, 코드 진행), 피아노 롤, 트랙과 샘플, 믹서.
- 믹서: 트랙마다 세로 한 줄이고 줄끼리 높이가 맞는다(이펙트 칸, 센드, 팬, 음량 페이더와 레벨, 솔로와 뮤트, 이름). 리턴은 채널 뒤에 이어지고 마스터는 오른쪽에 고정이다.
  - 오른쪽 칸(344pt)은 고른 트랙이다: 음량, 팬, 이펙트(EQ와 컴프의 "고치기"와 스위치, 이펙트 추가), 센드. 채널의 센드는 읽기만 하는 막대이고 고치는 곳은 이 칸이다.
  - 탭 줄 오른쪽의 오토메이션 스위치를 켜면 채널 아래에 오토메이션 줄이 열린다.
  - 팬은 "가운데", "왼쪽 10"으로 읽는다. 페이더 눈금은 앱의 실제 범위다(트랙 +12~−24 dB, 마스터 +6~−12 dB).
  - 재는 것만 보여 준다: 순간과 단기 LUFS, 피크, 레벨은 앱의 미터이고 소리가 없으면 −∞다. 리미터 값은 잰 값이 아니라 설정("리미터 상한")이다.
  - 고른 채널과 오토메이션 스위치는 화면 상태이고 저장하지 않는다.
  - 채널은 한 줄씩 통째로 멈춘다(왼쪽 이름 칸 밑에 반만 걸린 채널은 잘린 것처럼 보였다). 믹서는 첫 채널(킥)부터 보이게 열리고, 채널을 고른 적이 있으면 그 채널이 보이는 자리에서 시작한다.
  - 페이더 길과 빈 레벨 막대는 `Theme.rail`이다. 밝은 화면에서 `Theme.well`(흰색)로 그리면 칸 바탕과 구별되지 않았다.

#### iPhone (같은 작업대, 2026-12-12)

시안은 `d-final/phone-*`. 색과 그 뜻은 12-12의 Mac과 같다(`ios/.../UI/StudioTheme.swift`). 12-13에 Mac이 담백한 생김새로 바뀐 뒤로는 따라오지 않았다(초록과 노랑이 iPhone에는 남아 있다).

- 화면 넷이 차례로 쌓인다: 곡 목록 → 재생 → 마커 목록 → 마커.
- 곡 목록: 곡마다 곡 전체 띠와 마커 점(칠한 산호색은 고를 것, 테두리만 있는 것은 아직 고를 것이 없는 마커, 회색은 끝난 것), 상태 한 줄("고를 것 N", "마커 N곳 모두 끝남", "마커 없음"). 띠는 이 폰에서 열어 본 곡에만 있다. 맨 위에 Mac 연결 상태가 있고, 누르면 연결 시트가 열린다.
  - Mac은 아직 비트를 폰에 보내지 않는다(`linkProjectSummaries`가 비트를 건너뛴다). 시안의 비트 줄(구간별 세기 막대)은 그 뒤의 일이다.
- 재생: 곡 전체 띠(보는 자리의 틀과 마커 점), 눈금, 마커 깃발, 원본 좌우 파형, 지금 부르는 낱말, 가사 줄(들어가는 만큼), 시각, 조작 줄(처음으로, −5, 재생, +5, 구간 반복), 마커 추가. 속도, 음량 맞추기, 듣는 소리(완성본, 코덱 미리듣기, 마커 없는 수정본), 새 마커 유형, Mac에서 완성본 만들기는 "…" 메뉴에 있다.
  - 좌우 파형은 폰이 푼 원본 소리에서 그린다. 풀기 전에는 Mac이 보낸 한 줄 윤곽이다.
- 마커 목록: 진행 막대, 상태별 묶음(고를 것, 요청 대기, 새 마커, 끝남), 아래에 작은 재생 막대와 마커 추가.
- 마커: 눈금(구간 반복의 노란 띠), 원본, 차이(비교할 수정본이 있을 때만. "최고 −24 dB (확대)"), 부르는 낱말, 하나뿐인 `원본 | 수정본 N` 스위치, 수정본마다 한 줄(작은 파형. 폰에서 한 번도 안 들은 수정본은 소리를 받기 전까지 빈 칸), 재생과 시각과 구간 반복, 결정 버튼 `이걸로 선택 | 원본 유지 | 보관`.
  - 수정본이 없으면 "원본 유지" 하나만 회색으로 있다(폰에서 다음 할 일은 수정본을 요청하는 것이다). 끝난 마커는 "선택됨"과 "다시 열기".
  - 메모, 유형, 강도, 앞뒤 끝 옮기기, 다시 열기, 삭제는 "…"의 "마커 자세히"에 있다.
  - 구간 반복의 노란 띠는 눈금 맨 위의 얇은 줄(4pt)이다. 두꺼우면 눈금의 시각 글씨를 덮는다.
- 보관은 연결 작업 `archive_candidate`(`mark_id`, `candidate_id`)다.
  - Mac은 `AppModel.archive`와 같은 일을 한다. 열려 있지 않은 프로젝트면 그 `app.json`의 `archived_candidates`에 더한다(읽을 수 없는 `app.json`은 덮어쓰지 않고 거절한다). 고른 수정본은 거절한다(`candidate_chosen`).
  - Mac이 폰에 보내는 수정본 목록에서 보관한 것은 빠진다. 남은 것에는 수정본 번호(`number`)가 채워져 가므로, 목록에 빈 번호가 있어도 폰의 번호가 Mac과 같다.
  - 폰에서는 보관한 수정본이 목록에서 사라지고, 듣던 것이면 그 마커의 다음 수정본(없으면 원본)을 듣는다. 다시 꺼내는 것은 Mac에서 한다.

디자인 기준은 `~/Desktop/design-references/natural-plain`(흰 바탕, 버튼 세 종류. 메모의 손글씨는 다른 글자와 어울리지 않는다는 사용자 의견으로 2026-11-15에 뺐다).

누르는 것과 읽는 것은 모양으로 가른다(2026-11-22). 예전에는 상태 꼬리표, "선택" 버튼, 목록 상자, 메모 칸이 모두 같은 옅은 테두리였고, 글자 버튼은 설명과 같은 회색이었다. 사용자는 "마커 많아지고 수정본 많아지면 뭐가 버튼이고 뭐가 뭔지 하나도 모르겠음"이라고 했다.
- 버튼은 세 종류다: 검은 주 버튼, 테두리 버튼, 밑줄 친 글자 버튼.
- 테두리 버튼의 테두리는 `Theme.edge`다. 바탕과 3:1 이상이어서, 이 테두리가 보이면 누르는 것이다. 칸과 구분선은 옅은 `Theme.line`만 쓴다.
- 글자 버튼은 진한 글자에 늘 밑줄이다. 지우는 버튼("마커 삭제", "대역 지우기")은 같은 모양의 빨강이다. 회색 글자는 누를 수 없다.
- 주 버튼은 한 화면이나 블록에 하나이고, 다음 할 일이다.
- 상태(요청 대기, 수정본 N개, 선택됨)는 상자 없는 글자다. 사용자를 기다리는 것만 진한 글자와 점이다.
- 줄의 모양:
  - 왼쪽의 숫자 키나 ▶는 누르면 들리는 줄이다.
  - 오른쪽의 ›는 누르면 열리는 줄이다.
  - 왼쪽의 진한 막대는 지금 듣는 줄이다.
  - 누를 수 있는 줄은 마우스를 올리면 옅게 칠해진다.
- 설명 글자의 회색은 밝은 테마에서 #6E6E73이다(흰 바탕에서 5:1). 예전 #8E8E93은 3.3:1이었고, 버튼 테두리와 같은 회색이었다.
- 작은 빨간 글자(지우는 링크, 경고, 문제 상태)는 밝은 테마에서 #C4443B다(4.6:1). 강조색 #E5655B는 3.1:1이라 핀과 타임라인 그림에만 쓴다(Codex).
- 분할 버튼(`[AI에게 맡기기 | 직접 수정]`, 요청 강도 등)의 홈은 `Theme.groove`다. 예전처럼 패널 색이면 회색 바탕 위에서 홈이 사라져, 고르지 않은 칸이 회색 설명 글자로 보였다(내부 검토).

색은 곡에 대한 질문에만 답한다. 파랑은 곡 그대로(파형, 스펙트로그램, 가사 띠), 진한 파랑은 구간 반복, 초록은 고친 곳과 "선택됨", 마커는 유형 색(잡음 주황빨강, 박자 파랑, 멜로디 보라, 엔딩 청록, 그 외 회색). 수정본을 고른(선택됨) 마커는 회색. 버튼과 바탕은 검정·회색이다.

앱 아이콘(2026-11-22, 사용자: "앱 아이콘도 좀 야물딱지게", 첫 그림을 보고 "디자인 별론디..?"):
- 그림: 흰 판 위에 곡의 파형(흑연색 막대 7개)이 있고, 가장 큰 막대 위로 산호색 마커가 책갈피 리본처럼 판 위 가장자리에서 걸려 내려온다. 리본 아래로 나온 그 막대만 초록(고친 소리)이다. 앱이 하는 일 그대로: 곡의 한 자리에 마커를 두고 그곳을 고친다.
- `scripts/make-icon.swift`가 크기마다 따로 그려 `app/Resources/AppIcon.icns`를 쓴다. 16·32px는 막대 5개의 가운데(가장 큰) 막대에 더 넓은 리본을 걸고, 막대와 리본의 그림자와 윤기는 뺀다. `build-app.sh`가 앱에 넣는다.
- 판은 애플의 아이콘 모양 그대로다. 1024 안의 824 둥근 사각형이고, 모서리는 연속 곡률에 반지름 185.4다. macOS 27은 .icns의 판을 이 모양과 견주고, 다르면 512px보다 크게 그릴 때(Finder의 큰 아이콘, 미리보기) 회색 squircle 안에 줄여 넣는다. 처음 쓴 초타원(지수 5)은 1~3px 달라서 그 틀에 들어갔다. 첫 아이콘도 같았다.
- 그림자는 그리는 단위(1024)가 아니라 장치 픽셀로 정해지므로 크기에 맞춰 줄인다. 첫 아이콘은 줄이지 않아서, 128px에서 판 둘레에 캔버스 끝까지 번진 회색 구름이 생겼다.
- macOS 27은 아이콘을 자기 squircle로 다시 자르고, 자기 그림자와 위 가장자리의 밝은 테를 입힌다. 흰 바탕(Finder 창, 밝은 배경화면)에서 흰 판의 가장자리를 지키는 것도 이 시스템 그림자다(음악 앱과 같은 모습). 그림에 넣은 판 그림자와, 그림자를 드리우는 어두운 판이 흰 판 가장자리에 비치는 가는 회색 테는 그림이 그려진 그대로 보일 때(PNG, 아마 macOS 26 이전. 확인하지 않음)만 보인다. 판 안쪽 테두리(위는 밝고 아래는 차가운 회색)는 큰 크기의 아래쪽에서만 보이고, 그림에서는 리본이 그 위를 덮는다. Finder에서는 시스템의 밝은 테가 리본 윗끝을 덮는다.
- 1x 화면에서는 시스템이 16·32pt의 .icns 아이콘을 모두 회색 틀에 넣어 줄인다. 에셋 카탈로그(`Assets.car`)로 아이콘을 넣는 앱(음악, Spotify)은 틀에 들어가지 않았다. 레티나 화면에는 해당하지 않아 그대로 둔다.
- 첫 그림은 흑연색 판, 얇은 파랑 막대 13개, 초록 띠, 작은 깃발이었다. Dock에서는 음성 메모의 흐린 복사본처럼 보였다. 그래서 네 방향을 그려 다시 물었다(아래 검토 기록 "앱 아이콘 2차"). 그 그림에서 번호 원("1")은 알림 배지로, 지도 핀은 지도 앱으로 읽혀 깃발이 됐었다.

용어(2026-11-15, 사용자가 고른 "작업툴 용어"): 버튼은 명사형, 설명은 짧은 해요체, 알림은 "마커 추가됨"처럼 짧게. 마커(예전 짚기·짚은 곳), 수정본(고친 소리), 차이 듣기(뺀 소리), 스템(악기별 소리), 솔로·뮤트(만 듣기·빼기), 구간 반복(반복), AI에게 맡기기·요청 목록에 추가·요청 대기(부탁. "AI 요청"은 바로 보내는 것처럼 읽혀서 바꿨다), 직접 수정·이펙트(카드로 고치기·카드), 선택·선택됨(고르기·골랐어요), 원본 유지, 제외(아니에요), 강도(세기·얼마나), 유형(문제), 대역(높이), 스펙트로그램(주파수 그림), 엔딩(끝), 점검 항목(잰 것). 번역의 용어표는 `app/translations.py` 머리말.

- 위: 곡 제목, 처음으로(재생 왼쪽의 아이콘 버튼, `Home`. 2026-11-23), 재생(검은 원), 시간, 구간 표시("구간 0:30.00–0:32.00 2.00초", 마커를 열면 "마커 3 …", 드래그하는 동안에도 바뀜, 반복 중이면 ↻), `[원본 | 수정본]`(수정본이 있을 때. 수정본 쪽 키 캡은 그 수정본이 열린 마커의 1~9번일 때만). 오른쪽에 속도 `0.25× | 0.5× | 0.75× | 1×`, 확대 아이콘 세 개(전체 / 축소 / 확대), "↻ 구간 반복 L"(켜면 진한 파랑으로 채워짐), "📍 마커 추가 M"(검은 주 버튼). 단축키 글자를 버튼 안에 보인다. 창이 좁으면 단축키 글자와 "속도" 이름, 확대 아이콘 순으로 빠지고, 마지막엔 속도가 "1× ▾" 메뉴가 된다(최소 창 960pt, 영어에서도 잘리지 않게)
- 가운데: 타임라인. 왼쪽 여백에 줄 이름(가사, 소리, 스펙트로그램). 스템이 있으면 여백이 144pt로 넓어지고 스템 줄마다 이름과 음표·솔로·뮤트 아이콘 버튼(DAW 트랙 헤더처럼)
  - 눈금: 위 줄은 시각. 선택한 구간(반복 중이면 반복 구간)은 위 줄에 "0:30.00–0:32.00 · 2.00초" 꼬리표와 눈금 아래 막대(반복 중이면 진한 파랑, 꼬리표에 ↻). 아래 줄은 마커 번호 핀(유형 색, 자리가 있으면 옆에 유형 이름)과 열린 마커의 "비슷한 곳" 제안(회색 빈 마름모)
  - 가사: 맨 위 줄에 구간 이름(1절, 후렴 …)과 그 시작에서 아래로 내려가는 가는 선. 멀리 보면 줄마다 첫 단어 시작부터 끝 단어 끝까지의 띠이고, 글자는 그 띠 안에 들어가는 만큼만. 마우스를 올리면 줄 전체. 지금 부르는 줄은 띠가 재생 위치까지 차오르고, 아래 줄에 전체 글이 굵게 나오며 지금 단어에 밑줄. 가까이 보면 단어마다 그 시작에 글자와 아래 가는 띠
  - 소리: 원본은 파랑. 수정본을 듣는 중이면 바뀐 구간만 초록으로 그린다. 높이는 260pt로 고정(스템 줄이 있으면 남는 만큼)
  - 스템 줄: 소리 줄 아래에 스템마다 한 줄(2개면 48pt, 4개까지 36pt, 그 이상 26pt. 버튼을 누르기 쉽게). 줄마다 자기 가장 큰 소리에 맞춰 그린다. 듣지 않는 스템은 파형과 이름이 흐리다. 버튼은 왼쪽부터 음표·솔로·뮤트 아이콘(음표, 헤드폰, 빗금 친 스피커. GarageBand와 같은 그림)이고, 스템 줄 바로 위 거터에 열 이름 "음표 솔로 뮤트"가 있다(S·M 글자는 뜻을 몰랐다는 사용자 의견, 2026-11-15). 솔로는 여러 개 켜지고 ⌥-클릭은 그것만, 뮤트는 그 스템을 끄고, 음표는 그 스템의 음표를 음표 줄에(음표가 있는 스템만, 스템 소리를 못 읽어도 눌림). 솔로와 뮤트는 DAW처럼 따로 켜진다: 솔로가 있으면 솔로 중 뮤트 아닌 스템만, 솔로가 없으면 뮤트 아닌 스템이 들리고, 둘 다 없으면 원곡이다. 솔로·뮤트는 원곡의 스템을 들려줄 뿐이라 그동안은 어떤 수정본도 들리지 않는다(11-15에 "그대로 들린다"를 세 번 말한 원인). 그래서 수정본으로 가면(숫자 키, 줄, 위 막대) 솔로·뮤트가 풀리고 "수정본을 들으려고 솔로·뮤트를 풀었어요", 수정본을 듣는 중에 솔로·뮤트를 켜면 원본으로 바뀐다(2026-11-16, 사용자가 고름. Grok은 자동으로 풀지 말자고 했지만 그 상태로는 수정본이 들리지 않는다) 하나라도 켜져 있으면 거터 왼쪽 위에 "솔로·뮤트 해제". 고칠 수 없는 스템은 이름에 마우스를 올리면 "듣기 전용" 안내
  - 음표 줄(`melody.json`이 있을 때): 소리 줄과 스템 줄 사이의 피아노 롤. 한 번에 한 스템(처음엔 보컬). 반음마다 한 칸, 검은 건반 칸은 옅은 회색, C마다 선과 이름. 클릭하면 그 음을 선택, 더블클릭하면 마커 추가(위 "음 짚기"). 보컬은 잰 음높이를 가는 선으로 겹친다
  - 스펙트로그램: 기본은 꺼짐(보기 메뉴 ⌘2, 또는 직접 수정의 "스펙트로그램 켜기")
  - 클릭: 이동(열린 마커는 유지). 드래그: 구간 선택. 단어 클릭: 이동. 단어 더블클릭: 그 단어 반복
  - 핀치나 ⌘+스크롤: 확대(커서 기준). 두 손가락 가로 스크롤: 이동
- 키
  - `Space` 재생/일시정지(무음에서 올라오고, 멈출 때 잦아든다. 위 "재생 엔진"). `Home` 처음으로. `L` 구간 반복. `[` / `]` 느리게 / 빠르게(1×까지). `0` 원본. `1`~`9` 열린 마커의 수정본. `` ` `` 원본과 마지막 수정본 사이를 오간다
  - `1`~`9`(2026-11-23): 열린 마커의 그 번호 수정본이다. 읽혀 있으면 바로 튼다. 아직 읽는 중이면 "N번 수정본을 읽는 중이에요"라고 하고, 다 읽히면 튼다(다른 수정본이나 완성본을 듣는 중이어도). 그 번호가 없으면 "N번 수정본이 없어요". 열린 마커가 없으면 아무것도 틀지 않고 "마커를 열면 숫자 키로 그 마커의 수정본을 들어요"라고 한다(이미 떠 있으면 다시 띄우지 않는다). 번호가 마커마다 1부터라, 마커 없이 누른 숫자는 어느 수정본인지 정할 수 없다(설계 검토 여섯 곳 모두 같은 의견. 마지막에 연 마커의 것을 틀면 화면에 없는 수정본이 난다). 10번부터의 수정본은 줄을 눌러 듣는다. 위 막대와 상태줄의 "N번"도 열린 마커의 번호다
  - `Home`(노트북은 fn ←)과 위 막대의 처음으로 버튼(2026-11-23. 사용자: "재생 버튼 말고도 맨 왼쪽으로 보내버리는 버튼도 넣어줘."): 재생 위치를 0:00으로 옮기고, 타임라인을 같은 확대 그대로 곡의 처음으로 스크롤한다. 다른 이동처럼 0:00이 구간 반복 밖이면 반복이 꺼진다(0:00을 품은 반복은 그대로). 재생 중이면 옛 자리가 잦아드는 동안 처음이 올라온다
  - `M` 마커 추가: 선택이 있으면 구간, 없으면 커서 위치에 점. 유형은 마지막 값을 유지한다. 스펙트로그램에서 끌어 만든 네모가 있으면 대역도 함께
  - `B` 이 대역만 듣기(열린 마커의 대역, 또는 네모). 다시 누르면 전체 대역
  - 마커를 고른 상태에서 `←`/`→`는 10ms, `Shift`를 함께 누르면 1ms 옮긴다. `F` 전체 보기
  - `↑`/`↓`는 목록 순서로 이전·다음 마커를 연다. 열린 마커가 없으면 `↓`는 재생 위치나 그 뒤의 가장 가까운 마커, `↑`는 그 앞의 가장 가까운 마커를 연다. 그쪽에 마커가 없으면 아무것도 열지 않는다(2026-11-22)
  - `Esc`는 "‹ 마커 목록"과 같다. 마커 화면을 닫고 목록으로 돌아가며, 선택과 반복도 함께 끈다(Codex: 목록 단추는 반복을 남겼다). 메모를 쓰는 중이면 `Esc`가 쓰기를 끝내고, 키를 타임라인에 돌려준다. 한글을 조합하는 중의 `Esc`는 입력기의 것이라 그대로 둔다. 글 칸은 `Esc`를 SwiftUI에 넘기지 않아서, 앱의 키 감시가 처리한다
  - `Delete`는 열어 둔 마커를 지운다. ⌘Z로 되돌린다
  - `` ` ``는 열린 마커에서 그 마커의 수정본과 원본을 오간다. 그 마커에서 마지막으로 들은 수정본, 없으면 고른 것, 없으면 번호가 가장 작은 수정본(보관하지 않은 것)이다. 숫자 키가 없는 수정본이면 읽어서 튼다. 완성본과 원본을 비교하던 중이면 그 짝을 그대로 둔다(Codex). 그 마커에 수정본이 없으면 원본에 머물고 "이 마커에는 아직 수정본이 없어요"라고 한다. 다른 마커의 수정본은 이 자리에서 원본과 같은 소리라서다(Grok). 숫자 키가 있는데 아직 읽는 중이면 "N번 수정본을 읽는 중이에요"라고 하고, 다 읽으면 튼다(예전에는 원본을 반복해 틀었다, 내부 검토). 위 막대의 `[원본 | …]`와 `R`도 같은 수정본을 쓴다. `` ` ``와 R로 들어도 ←→는 마커를 옮기지 않고 재생 위치를 옮긴다
  - 열린 마커가 없을 때(2026-11-23): `` ` ``는 마지막으로 들은 수정본과 오간다. 지금 숫자 키 슬롯에 없으면 예비 슬롯으로 읽어서 튼다. R은 그 수정본의 차이, 위 막대의 이름도 그 수정본이다(내부 검토: `` ` ``만 그랬다). 위 막대의 수정본 쪽에는 키 캡이 없다(열린 마커의 1~9번일 때만이라, 원본 쪽 0만 보인다). 아무것도 듣지 않았거나 들은 수정본이 지워졌으면, `` ` ``와 R은 숫자 키 슬롯의 가장 작은 키(보관하지 않은 것 먼저), 곧 마지막에 연 마커의 수정본으로 가고 위 막대도 그 이름이다. 그런 키가 없으면 `` ` ``는 완성본으로 가고, R은 "수정본이 없어요"다. 그래서 마커를 열었다가 아무것도 듣지 않고 닫은 뒤 `` ` ``를 누르면, 숫자 키와 달리 화면에 없는 마커의 수정본이 난다. "마커를 열면 그 마커의 수정본과 비교해요"는 수정본은 있는데 키 슬롯에도 없고 완성본도 없을 때만 뜬다(곡을 막 열어 아직 마커를 열지 않았고 완성본도 없을 때처럼). 마커를 열기만 하는 것은 마지막으로 들은 수정본을 바꾸지 않는다(Codex: 연 마커의 수정본으로 바뀌어서, 닫은 뒤 `` ` ``가 듣지 않은 수정본으로 갔다)
  - 기다리는 전환은 하나뿐이고, 가장 나중의 선택이 이긴다. 키 없는 줄을 눌러 두고 `` ` ``나 R을 누르면, 줄의 수정본이 먼저 읽혀도 `` ` ``나 R의 수정본을 기다린다(Codex: 먼저 읽힌 쪽이 새 요청을 지웠다). 차이를 기다리는 전환은 수정본과 원본이 둘 다 읽힐 때까지 기다린다(수정본이 먼저 읽힐 수 있다)
- (2026-12-13부터 셋은 접는 줄이 아니라 쉬는 화면 아래 도구 줄에서 여는 화면이다. 위 "오른쪽 칸(344pt)은 한 번에 한 가지 일만". 아래 두 항목의 접고 펼치는 규칙은 그전 것이고, 상태 글만 도구 줄로 옮겨 갔다.) 오른쪽 맨 위 "곡 점검", "스템", "완성본"은 한 줄씩 접힌 채 시작한다(2026-11-22). 접힌 줄에는 제목 옆에 지금 상태가 있다. 마커 목록이 패널 위쪽(약 120pt)에서 시작하게 하려는 것이다. 예전에는 셋이 펼쳐져 "마커" 제목이 210–996pt 아래에 있었다.
- "곡 점검": 마커가 없을 때, 점검하는 동안, 점검이 막 끝났을 때만 펼쳐진다. 사용자가 접거나 펼치면 그대로 둔다(점검 중에 접었으면 끝나도 접힌 채). 접힌 줄에는 "N개", "✓ 문제 없음"(찾은 것이 없음), "✓ 모두 확인함"(찾은 것을 모두 마커로 만들었거나 제외함), "아직 안 함" 중 하나와 "다시 점검"이 있다. 다른 곡을 열면 목록의 접힘과 스크롤은 처음부터다. 처음엔 무엇을 찾는지 한 줄과 "점검 시작". 결과는 곳마다 한 줄이다: 제목, 시각 · 견준 값, 그 아래 "+ 마커"와 "제외". 5곳이 넘으면 "N곳 더 보기". 줄을 누르면 원본을 그 자리에서 반복해 들려준다. 곡 메모는 "확인"으로 접는다. 아래에 "점검 항목: …"
- 오른쪽 "완성본"(2026-11-16. 12-13부터는 쉬는 화면 아래 도구 줄에서 여는 화면이고 접지 않는다. 아래 "접혀 있을 때"의 글은 그 도구 줄의 상태 글이고, 시간과 음량 사이는 가운뎃점이 아니라 쉼표다): 접혀 있을 때 제목 옆에 "선택한 수정본 N개" / "3:23 · −14.0 LUFS" / "● 선택이나 설정이 바뀌었어요". 바뀐 것은 빨강이 아니라 진한 글자와 점이다. 문제가 아니라 다음 할 일이기 때문이다(펼친 안의 같은 알림도 진한 글자). 펼치면 한 줄 설명, 들어가는 수정본(번호 핀, 위치, 수정본 이름, 끝에 ›. 누르면 그 마커가 열린다), 알림 문장, "곡 전체 처리"(노이즈 줄이기, 고역 부드럽게 스위치와 그 값), "음량"(−14 LUFS로 맞추기, 최대 −1 dBTP · 리미터 없이), "완성본 만들기"(처음이나 바뀌었을 때 주 버튼) / "다시 만들기", "내보내기…"(폴더를 고르면 그 안에 새 폴더. 처음엔 저장소의 `exports/`, 그다음엔 마지막 폴더), 완성본 줄(누르면 재생. 3:23 · −14.0 LUFS · 최대 −1.9 dBTP), 천장에서 멈췄으면 그 말, 듣는 중이면 음량 맞춤 안내와 전환, 내보낸 뒤 "내보낸 곳 · Finder에서 보기". 만드는 동안 스위치와 버튼은 잠긴다. 카드 수정본을 만드는 중이면 끝난 뒤 다시 누르라고 한다. 위 막대의 `[원본 | …]`는 완성본을 들으면 "완성본"이 되고 `` ` ``로 원본과 오간다(수정본이 하나도 없으면 처음부터 완성본으로 간다). 새 완성본마다 파일 이름이 바뀌어서, 앱은 새것을 읽을 때 옛 완성본의 PCM 캐시를 지운다. 듣는 동안 타임라인은 고른 수정본이 바꾼 곳만 초록으로 그린다(곡 전체 처리와 음량은 곡 전체라 그리지 않는다). 완성본 줄 아래에 "코덱 미리듣기"(2026-11-22)가 있다.
  - 칸에 있는 것:
    - 한 줄 설명.
    - 만들기 / 다시 만들기: 미리듣기가 없으면 주 버튼이다. 미리듣기가 있거나 완성본이 바뀌었으면 테두리 버튼이다. 만드는 동안 "만드는 중…"이 뜨고, 완성본 버튼과 함께 잠긴다. 접힌 제목 옆에는 "코덱 미리듣기 만드는 중…"이 뜬다.
    - 압축마다 한 줄:
      - 이름, 그리고 "최대 −0.7 dBTP · 완성본보다 +0.3 dB".
      - 넘친 곳이 있으면 그 아래 강조색으로 "0 dBFS를 넘는 곳 N곳"과 처음 세 시각을 링크로 보인다. 시각을 누르면 그곳 ±0.5초를 그 압축본으로 반복한다(차이 듣기 중이었어도 압축본 그대로). 재생기가 반복할 수 있는 20ms를 넘지 않는 범위면 반복을 끄고 그 자리에서 튼다. 앞서 켜 둔 다른 곳의 반복이 남지 않게 한다(Codex 재검토).
      - Apple 줄의 설명: FFmpeg AAC로 만들었으면 그 까닭을 적는다. 이 Mac에 Apple 인코더가 없음, 또는 Apple 인코더가 이 곡을 압축하지 못함이다. 샘플레이트 탓이라고 단정하지 않는 것은, 실행이 안 된 경우도 같은 줄이기 때문이다(Codex 재검토). "압축하지 못해"는 실패한 실행이 있을 때만 쓰고, 짧게 돌아왔거나 시간을 맞출 수 없던 것이면 "Apple 인코더로 만든 소리를 쓸 수 없어"라고 쓴다(Grok).
      - true peak만 0 이상이면 "재생 환경에 따라 소리가 잘릴 수 있어요"라고 쓴다.
      - 들으면 "재생 중", 차이를 들으면 "차이 듣는 중". VoiceOver도 같은 말로 읽는다.
    - 실패하면 엔진이 쓴 문장을 그대로 보인다("만들지 못했어요"가 두 번 붙던 것, 내부 검토).
    - 듣는 중이면 "` 키로 완성본과 바꿔 들어요. R 키는 둘의 차이예요."
    - 빠진 압축, 까닭별로: "이 Mac에서 만들 수 없는 것", "소리가 짧게 돌아와 뺀 것", "시간을 맞출 수 없어 뺀 것", "압축하다 실패한 것"(Grok).
  - 줄을 누르면 그 압축본을 듣고, 위 막대가 [완성본 | 압축본]이 된다. 짝인 완성본 쪽에서 완성본 줄을 누르면(멈춤/재생) 짝이 풀린다. 그 줄은 완성본 자체이기 때문이다(Codex, 내부 검토).
  - 압축본을 듣는 동안 타임라인은 완성본처럼 고른 수정본이 바꾼 곳을 그린다. 바뀐 곳을 모른다는 뜻의 nil을 주면 곡 전체를 칠하기 때문이다(Antigravity).
- 오른쪽 "스템"(접힘. 접힌 줄에 "없음" 또는 "N개"): 없으면 할 수 있는 일과 "보컬·반주 (10크레딧)", "12트랙 (50크레딧)"(둘 다 테두리 버튼, AI 요청문 복사), 그 아래 "누르면 AI에 보낼 요청문이 복사돼요. 크레딧은 AI가 다시 물어본 뒤에 써요." 있으면 거터와 같은 아이콘으로 "솔로: 이 스템만 듣기", "뮤트: 이 스템 소리 끄기", "음표: …" 범례와 Suno 스템에 대한 안내, 음표 줄의 출처
- 오른쪽 "마커"(2026-11-22 개편): 목록이거나 마커 하나의 화면이다. 마커를 누르면 목록 안에서 펼쳐지지 않고, 패널 전체가 그 마커의 화면이 된다(오른쪽에서 밀려 들어오고, 동작 줄이기를 켜면 흐려지며 바뀜).
  - 목록은 화면 밑에 그대로 있다. 그래서 돌아오면 스크롤과 접힘이 그대로다. 가려진 동안에는 누를 수도, Tab이 갈 수도, VoiceOver가 읽을 수도 없다. 돌아오면 VoiceOver는 그 마커의 줄에 선다(내부 검토).
  - 메모를 쓰는 중에 화면이 바뀌면(⌘Z가 지운 마커를 되돌려 그 화면을 열 때 등) 키를 타임라인에 돌려준다. 예전에는 키가 어디에도 가지 않았다(내부 검토).
  - 11-12의 "펼쳐지는 상세"를 되돌린 것이다. 마커가 20개를 넘으면 열린 마커가 360–840pt로 길어져서 이름이 스크롤로 사라졌고, 열고 닫을 때마다 목록이 밀렸다.
  - 목록:
    - 제목 "마커 N" 오른쪽에 "고를 것 N", "요청 대기 N", "끝남 N"이 있다(0이면 빠진다). "고를 것"은 링크로, 수정본이 있는데 아직 고르지 않은 마커를 차례로 연다.
    - 줄마다 번호 핀(유형 색)과 이름, 오른쪽에 상태와 ›가 있다. 이름은 메모의 첫 줄이고, 메모가 없으면 가사 기준 위치다. 실제 곡에서 마커 9개 중 8개가 「방은」 중간이었다.
    - 둘째 줄은 시작 시각(고정폭 숫자), 유형 이름(유형 색)이다. 그 뒤에 메모가 이름이면 위치를, 아니면 대역을 붙인다. 같은 단어에 있는 마커를 시각과 대역으로 가르기 위해서다.
    - AI가 만든 마커(`source: "ai"`)는 유형 이름 뒤에 회색 "AI"가 붙는다(2026-11-23). 버튼이 아니라 글자이고, 마우스를 올리면 "AI가 추가한 마커예요". VoiceOver는 줄 이름 끝에 "AI"를 읽는다.
    - 상태: 새 마커는 비워 둔다. "요청 대기"는 회색, "● 수정본 N개"는 진한 글자다. 사용자를 기다리는 것은 이것뿐이다. 끝난 마커는 "✓ 선택됨" / "✓ 원본 유지"(회색)다. 고른 수정본이 지워졌으면 "수정본 지워짐"(빨강)이고, 고를 것으로 센다(Codex).
    - 끝난 마커는 한 줄이다(회색 이름과 시각). 고른 수정본이 지워진 마커는 끝난 것이 아니라서 두 줄 그대로이고, 타임라인 핀도 유형 색이다(Grok, 내부 검토).
    - 마커 화면에서 돌아오면 그 줄이 1초 밝아진다. 목록에서 누른 마커가 아니면(핀, ↑↓, M) 그 줄로 스크롤한다.
    - VoiceOver는 줄을 "마커 N, 유형, 이름, 시각"으로 읽고 상태를 값으로 읽는다. 줄은 그대로 버튼이라 눌러 열 수 있다(Codex: 줄 요소를 바꾸면 열리지 않았다).
  - 마커 화면 머리(스크롤해도 고정):
    - "‹ 마커 목록"(Esc). 오른쪽에 "다음 고를 곳"(다른 마커에 고를 것이 있을 때), ∧ ∨(이전·다음 마커, ↑↓. 끝에서는 흐림).
    - 번호 핀, 이름(15pt), 상태. 선택됨은 여기서만 초록이다.
    - 그 아래 유형(AI 마커면 회색 "AI"), 위치(메모가 이름일 때), 구간과 길이.
  - 블록 순서는 화면을 열 때 정한다.
    - 비교할 수정본이 있거나 고른 마커: 비교 듣기 → "수정본 더 만들기"(접힘) → 정보.
    - 새 마커: 정보 → 새 수정본. 수정본이 생기면 비교 듣기가 그 사이에 나온다.
    - 열어 둔 채 수정본이 생겨도(직접 수정) 작업하던 블록이 자리를 옮기지 않는다. 반대로 비교할 것이 없어지면(원본 유지의 선택 취소, 마지막 수정본이 지워짐) 새 마커의 순서가 된다. 그러지 않으면 새 수정본이 접힌 채 남았다(내부 검토).
    - 그 아래 비슷한 곳 찾기(접힘), 가는 선, 그리고 "원본 유지"(테두리. 수정본이 없고 고르지 않았을 때)와 빨간 "마커 삭제".
  - 정보:
    - 유형, 음(음표 마커), 대역("이 대역만 듣기", 빨간 "대역 지우기")이 있다.
    - 메모는 이름표 아래의 칸이다. 안내는 "무엇이 거슬리는지 (마커 이름이 되고, AI 요청에도 들어가요)"다.
    - 구간은 머리에 있다. 눈금자의 핀 가장자리를 끌거나 ←→로 옮긴다.
  - 새 수정본: 오른쪽 분할 버튼 `AI에게 맡기기 | 직접 수정` 중 하나만 보인다. 이펙트 설정이 있는 마커는 직접 수정 쪽으로 열린다.
    - AI 쪽: "여기서 AI에 바로 보내지는 않아요…" 한 줄, "요청 강도"(약하게 / 보통 / 세게), "요청 목록에 추가", "요청문 복사"가 있다. "요청 목록에 추가"는 `requested`를 기록하고, AI에 "요청한 곳 고쳐 줘"라고 하면 `get_requests`로 읽는다. 수정본이 없을 때만 주 버튼이고, 있으면 고르기가 다음 일이라 테두리다.
    - 추가한 뒤: "요청 대기"(답이 오면 "요청 목록에 있어요"), "요청문 복사", "목록에서 빼기".
    - 고른 뒤: "선택을 취소하면 다시 요청할 수 있어요."
    - 강도는 고를 것이 남아 있을 때 요청 바로 옆에만 있다. 예전에는 고른 뒤에도 혼자 남아 아무 일도 하지 않았다.
  - 비교 듣기: 원본과 수정본.
    - 줄 맨 앞에 그 줄을 재생하는 숫자 키(원본 0, 수정본은 그 마커의 번호 1–9)가 있고, 키가 없으면(10번부터) ▶다. 키가 읽는 중이면 돌아가는 표시이고, 읽기가 실패한 키는 누르면 다시 읽는다. 이 키 모양은 버튼이라 Tab과 VoiceOver로도 튼다(Codex). VoiceOver는 듣는 줄을 멈춘 동안에도 "선택된 줄"로 읽는다.
    - 줄을 누르면 그 자리를 반복해서 들려준다. 듣는 줄은 왼쪽 진한 막대와 굵은 이름이고, 재생 중일 때만 이름 아래에 "재생 중"(차이면 "차이 듣는 중")이 붙는다. 비슷한 곳이나 기준 반복을 듣는 동안에는 원본 줄을 듣는 줄로 치지 않는다. 다른 자리의 원본을 듣는 중이기 때문이다(Codex). 마커의 줄을 다시 누르면 `Delete`와 ←→가 다시 그 마커에 듣는다.
    - 듣는 줄의 버튼들은 한 줄에 들어가면 한 줄, 아니면 위아래로 놓는다(영어는 308pt 카드에 안 들어갔다).
    - 고르기는 듣는 줄에만 있는 테두리 버튼 "이걸로 선택"이다(원본 줄은 "원본 유지"). 누를 것이 한 번에 하나라서 뜻이 글자로 보인다.
    - 고른 줄은 옅은 초록 바탕에 "✓ 선택됨"(원본이면 회색 "✓ 원본 유지")이고, 누를 수 없다. 취소는 제목 옆 "선택 취소"다.
    - 예전에는 줄마다 "선택" 버튼이 있었고, "선택됨"을 다시 누르면 취소됐다(실수로 지워짐).
  - 강도 묶음은 한 줄이다. 듣는 줄에만 `약하게 | 보통 | 세게`(숫자 키 포함)가 있고, 다른 줄은 "강도 3가지"다. 고른 묶음은 이름에 고른 강도를 붙인다. 보통을 고른 뒤 세게를 들으면 그 줄에 "이걸로 선택"이 다시 나오고, 전환 아래에 "선택됨: 보통"이 있다(DeepSeek).
  - 듣는 줄에는 "차이 듣기"(`R`)가 있다. 원본과 이 수정본의 차이만 들려주고, 목소리나 악기가 들리면 너무 강하게 수정한 것이다. 소리만 빠진 수정본의 회색 안내와 "이펙트로 열기"도 듣는 줄에만 있어서, 쉬는 줄은 한 줄씩이다
  - 듣는 줄에는 "보관"도 있다(오른쪽 클릭 메뉴에도). 보관한 수정본은 목록 맨 아래 "보관한 수정본 N개"(접힘)로 가고, 펼치면 줄을 눌러 듣고 "꺼내기"로 돌린다. 고른 수정본은 보관하지 않는다. 보관해도 번호와 숫자 키는 그대로다(2026-11-23. 그전에는 키 9개가 차면 보관한 것 중 가장 오래된 것의 키를 새 수정본이 이어받았다). 숫자 키가 없는 수정본은 키 자리에 재생 표시가 있고 줄을 누르면 듣는다. 이펙트를 바꿔 카드 수정본을 다시 만들면 보관에서 저절로 나온다
  - 멜로디 지킴 확인에서 걸린 수정본은 빨간 글씨 "멜로디가 바뀌었을 수 있어요 (시각)", 들을 때 가사 줄 아래에 빨간 점선. 소리만 빠진 것(`removed`)은 회색 글씨와 회색 점선
  - 마커에 묶이지 않은 수정본과 지운 마커의 수정본은 "마커 없는 수정본". 이 목록은 숫자 키를 보이지 않고 ▶로 튼다(2026-11-23): 숫자 키가 틀지 않고, 여러 마커의 1번이 섞여 같은 숫자가 여럿 보인다(Antigravity, Grok, Codex)
  - 직접 수정: 고칠 수 있는 스템이 있으면 맨 위에 "수정 대상 [곡 전체 | 보컬 | …]". 그 아래 "배음 제한 [없음 | 배음만 | 배음 사이]"(배음만은 음높이를 알 때만. "전체"는 수정 대상의 "곡 전체"와 헷갈려서 "없음", Grok). 이펙트 일곱 개(클릭 제거, 고정음 제거, 기준만큼 줄이기, 노이즈 제거, 디에서, 쇳소리 제거, EQ. 스위치, 이름, 쉬운 설명, 켜면 강도 슬라이더). "수정본 만들기"(만든 소리가 없을 때), "기본값"(바꾼 뒤. 모두 마커 추가로 옮긴 카드처럼 아직 만들지 않았으면 둘 다. 내부 검토). 만든 소리는 비교 듣기의 "이펙트 수정본". AI 수정본 줄에는 "이펙트로 열기"
    - 기준만큼 줄이기를 켜면 강도 아래에 "기준 [앞뒤 | 다른 반복]". 앞뒤인데 대역이 없으면 빨간 글씨로 네모를 그려 대역 마커를 새로 만들라고 한다(있는 마커에 대역을 더할 수는 없다). 다른 반복을 고르면 반복을 찾고(엔진 `donors`, 한 번에 하나) 최대 3곳을 "후렴 · 1:48.54"로 보인다. 줄을 누르면 원본에서 그 반복을 되풀이해 들려주고(표시는 열린 채), "기준으로"를 누르면 그 반복을 카드에 넣어 다시 만든다. 지금 쓰는 반복은 "지금 기준"(초록은 수정본 선택에만 쓴다). 처음엔 카드에 고른 반복이 없어 엔진이 가장 잘 맞는 곳을 쓰고, 그것을 "지금 기준"으로 보인다. 저절로 쓸 반복이 없으면(모두 표시가 있거나 맞춤이 0.5 아래) 빨간 글씨로 "저절로 쓸 만한 곳이 없어요. 들어 보고 하나를 골라 주세요."(내부 검토, Grok). 지금 목록으로만 정한다(목록은 엔진이 고르는 순서라 고를 것이 있으면 그 안에 있다. 옛 후보의 저절로 고른 기록은 표시를 옮기기 전 것일 수 있다, Codex 재검토). 표시가 있는 반복은 "조가 다를 수 있어요", "편곡이 달라 보여요", "박자가 조금 어긋나요", "같은 소리가 있을 수 있어요". 표시를 옮기거나 대역이나 가사 오프셋을 바꾸면 찾은 결과는 버리고 "다른 반복 찾기"를 다시 보인다. "선택"은 수정본을 고르는 말이라 쓰지 않았다(Codex, Qwen, Antigravity는 "기준으로", Grok은 "이 반복으로 맞추기").
    - 고정음 제거가 켜져 있고 대역이 없는데 엔진이 높이를 남겼으면 "5215Hz는 노래 배음일 수 있어 남겼어요. 그 높이에 네모를 그려 새 마커를 만들고 고정음 제거를 켜면 깎아요."
    - 타임라인에 고른 반복을 따로 그리지는 않는다(줄을 누르면 그 자리가 선택으로 보인다. Antigravity의 줄이기)
    - "대역 지우기"를 누르면 이펙트 수정본을 다시 만든다(대역에 맞춰 만든 소리가 남지 않게. 앞뒤 기준이면 대역이 없다고 알린다)
  - 비슷한 곳 찾기(12-13부터 `•••` 메뉴에서 연다. 찾은 것이 있으면 보인다): "곡 전체에서 찾기". 결과 줄을 누르면 원본을 그 자리에서 반복해 들려주고, "+ 마커" / "제외", "모두 마커 추가"(한 번 되돌릴 수 있음). "기준 소리: 시각 듣기"
  - 지우기: "마커 삭제"나 `Delete`로 지운다.
    - 패널 아래에 "마커 N 삭제됨", 그 이름, "되돌리기"가 8초 보이고, VoiceOver도 읽는다.
    - ⌘Z(편집 메뉴 "마커 삭제 실행 취소")도 같다.
    - 마커를 그대로 돌려놓으므로 메모, 대역, 이펙트 설정, 요청, 선택이 함께 돌아온다. 수정본은 `candidates.json`에 남아 있어 마커 id로 다시 붙는다. 열려 있던 마커면 다시 연다. 제 번호 자리로 돌아온다(같은 시각의 마커와 자리가 바뀌지 않게, Codex).
    - 열린 마커의 구간을 반복하던 중에 지우면 반복도 끈다.
    - 패널의 "되돌리기"가 ⌘Z의 마지막 단계가 아닐 때(그 사이 메모를 썼을 때)는 마커를 바로 돌려놓고, ⌘Z에서 마커 단계를 지운다. 다시 지우는 단계가 남지 않게 하려는 것이다.
    - 지운 뒤 AI 마커가 들어오면 ⌘Z는 그 묶음을 먼저 뺀다. 그래서 알림은 "⌘Z로도 되돌려요"를 말하지 않고, 알림의 "되돌리기"는 묶음의 ⌘Z 단계를 남긴 채 마커를 바로 돌려놓는다(2026-11-23, 내부 검토: 그 단계까지 지웠다).
    - 다른 곡을 열면 되돌릴 것은 사라진다(그 곡에 넣지 않게). 같은 곡을 다시 열면 남는다.
    - 확인 창은 두지 않았다(아래 검토 기록).
  - AI 마커가 들어올 때(2026-11-23, 위 "AI가 만든 마커"):
    - 열린 마커, 반복, 커서, 듣는 소리, 키보드 초점은 그대로다. M이나 "+ 마커"처럼 새 마커를 열면 AI의 묶음이 듣던 것을 가로채게 된다(Grok).
    - 상태줄에 "AI가 마커 N개를 추가했어요", VoiceOver도 읽는다. 줄을 깜빡이지 않는다(Codex).
    - ⌘Z 한 번(편집 메뉴 "AI 마커 추가 실행 취소")이 그 묶음을 모두 뺀다(영수증은 남는다). 다시 실행하면 돌아온다. 그사이 사용자가 그 자리에 마커를 만들었으면 그 마커에 합친다(한 자리에 마커 둘이 생기던 것, DeepSeek). 하나씩 지우고 되돌리는 것은 다른 마커와 같다.
  - 저장 멈춤(2026-11-23): marks.json이 있는데 읽히지 않으면(손으로 고치다 깨졌거나 다른 빌드가 쓴 파일) 마커를 화면에 둔 채 아무것도 쓰지 않는다. 예전에는 빈 목록으로 읽어 다음 저장이 모든 마커 위에 썼다.
    - 패널 아래에 "marks.json을 읽지 못해 저장을 멈췄어요 / 파일을 고치거나 다른 곳으로 옮기면 다시 저장해요"가 멈춘 동안 내내 있고, VoiceOver도 읽는다. 처음 안은 한 번 뜨는 알림이었는데, 그 뒤 바꾼 것이 저장된 것처럼 보였다(내부 검토).
    - 이 알림과 삭제 알림은 목록과 마커 화면 아래에 자리를 잡는다. 위에 겹치면 목록의 마지막 줄을 가렸다(DeepSeek).
    - 쓰기 직전마다 marks.json을 다시 읽어 본다. 지난 0.5초 확인 뒤에 깨졌으면 그 위에 쓰지 않고 멈춘다(Codex).
    - marks.json을 읽는 엔진 실행(완성본 만들기와 내보내기, 이펙트 수정본, 비슷한 곳 찾기, 다른 반복)은 시작하지 않고 까닭을 말한다. 화면의 마커가 아니라 파일의 옛 마커와 카드로 일하게 되기 때문이다(내부 검토). 그동안 바꾼 카드는 다시 저장되면 만든다(DeepSeek: 줄에서 빠지고 다시 만들지 않았다). 코덱 미리듣기는 완성본만 읽어서 그대로 된다.
    - AI 마커는 멈춘 동안 받지 않는다(영수증을 쓸 수 없다). 다시 저장되면 그 확인의 맨 끝에, 새로 읽은 스템까지 보고 받는다(Codex: 먼저 받아 막 고칠 수 있게 된 스템의 마커를 영영 거절했다).
    - 파일이 다시 읽히면 합친다. 기준은 이 앱이 마지막으로 읽거나 쓴 marks.json의 마커다. 그 뒤 파일이 바꾸거나 더한 마커는 파일대로(앱도 바꿨어도) 둔다. 파일이 그대로 둔 마커는 앱 것이다(앱이 고친 메모, 선택, 요청, 카드, 지운 것). 앱이 더한 마커는 시간 자리에 넣는다(파일에 같은 id나 같은 자리의 마커가 있으면 뺀다). 영수증은 앱 것을 지키고, 파일과 다르면 바로 쓴다. 처음에는 멈춘 동안 새로 만든 마커만 옮겨서, 고친 메모는 파일의 옛것으로 돌아가고 지운 마커는 되살아났다(Codex).
    - 깨진 파일을 치우면 앱의 마커를 바로 쓴다(내부 검토: 지켜 둔 마커를 버리고 빈 목록을 썼다). 다시 저장되면 "marks.json 저장을 다시 시작했어요".
  - `M`으로 만든 마커도 다른 방법으로 연 마커처럼 연다. 다른 마커의 수정본을 듣던 중이면 원본으로 바꾸고, 반복은 새 마커의 구간으로 옮긴다. 재생 위치는 그대로다(Grok).
  - `M`을 같은 자리(구간 ±10ms, 같은 대역과 음)에서 또 누르면 새로 만들지 않고 있는 마커를 연다("같은 곳에 이미 마커가 있어서 열었어요", Grok). 재생 위치는 그대로다. 점 마커를 열 때처럼 0.2초 앞으로 가면 다음 M이 그 자리에 새 마커를 만들었다(Codex).
  - 수정본을 고른 마커를 열면 그 수정본부터 들린다(2026-12-13, 사용자 결정). 원본을 듣던 중이어도 그렇다. 그전에는 원본에 머물러서, 끝난 마커를 다시 열면 원본이 들리고 버튼은 고른 것을 되돌리는 `원본 유지` 하나였다. 고른 것이 없는 마커는 듣던 소리 그대로 연다. 스템을 솔로·뮤트해 듣는 중이면 바꾸지 않는다. 수정본 하나를 들으려고 그 마커를 여는 경우(타임라인의 줄, 목록의 줄)는 그 수정본으로 한 번만 바꾼다(`selectMark(hearChoice: false)`).
  - 다른 마커의 수정본을 듣다가 마커를 열면, 소리를 바꾼다. 그 수정본은 이 자리에서는 원본과 같은 소리이기 때문이다.
    - 원본으로 바꾸고, 이 마커에서 고른 수정본이 있으면 그것으로 바꾼다. 아직 읽는 중이면 다 읽히는 대로다(2026-11-23. 그전에는 읽혀 있지 않으면 원본에 머물렀다). 차이를 듣던 중이었어도 수정본 소리로 바꾼다(Codex: 다른 마커의 차이가 이어졌다).
    - 마커를 열면 숫자 키 슬롯이 이 마커의 수정본으로 다시 채워진다(위 "재생 엔진"). `` ` ``와 R은 이 마커의 수정본으로 간다(위 "키").
    - 완성본, 코덱 미리듣기, 마커 없는 수정본은 그대로 둔다.
    - 키가 없는 수정본을 읽는 중에 다른 마커로 옮기면, 다 읽은 뒤에 앞 마커를 다시 열지 않는다(Codex).
- 처음 한 번 말풍선 두 개: 마커 추가 안내, 수정본이 처음 생겼을 때 위의 분할 버튼 아래 안내
- 화면 확인용 실행(`AFTERTAKE_SNAPSHOT`)은 사용자의 보기 설정을 저장하지 않는다
- 가사 오프셋: 메뉴에서 0.01초 단위로 당기거나 민다

## 곡을 비트로 보내기 (2026-12-13)

- 자세히 고치기 → 스템 → **비트로 전부 보내기…**에서 현재 스템을 새 비트의 첫 마디에 맞춘다. 원본 믹스와 편집할 MIDI는 선택 사항이다. 스템과 함께 넣은 원본 트랙은 처음에 음소거한다. 스템 없이 원본만 넣으면 바로 들린다. 비트의 오디오 트랙 한도는 원본을 포함해 16개다.
- 앱은 같은 부모 폴더의 숨김 작업 디렉터리에 복사본과 비트 문서를 완성한 다음 이름이 겹치지 않게 한 번에 게시한다. 새 비트가 가진 `beat.json.linked_song`과 곡의 앱 소유 `app.json.linked_beat`로 돌아간다. 엔진 소유 곡 `project.json`은 그대로 두고, 비트에서 만든 기존 곡의 `project.json.linked_beat`도 계속 읽는다.
- 열린 비트에서는 **곡에서 오디오 가져오기…**로 여러 스템을 체크한다. 첫 파일은 고른 트랙, 나머지는 각각 새 트랙에 놓인다. Finder에서 여러 오디오 파일을 놓아도 첫 마디부터 나란히 놓인다. 단일 오디오는 재생 위치에서 시작한다. 한 묶음은 ⌘Z 한 번으로 되돌린다. 중간에 실패하거나 편집 내용이 달라지면 이번에 복사한 파일만 지운다.
- `stems.json.audio_sha256`과 현재 원본 파일에서 직접 구한 SHA-256을 대조한다. 해시가 없거나 다르거나, `stale`이 표시된 스템은 복사하지 않는다. 파일이 없거나 `present: false`인 파트는 제외한다. 복사 뒤에도 원본과 목록을 다시 확인한다. 비트에서 곡을 만들 때도 원본의 해시를 기록한다.
- `tempo.json`에 원본 해시가 있으면 검증한다. BPM은 50–200으로 제한한다. 첫 다운비트 시각을 `offset_s`로 두고 `start_bar = 0`, `length_bars = (길이(초) − offset_s) × BPM / 240`으로 놓는다. 앞부분은 복사본에 그대로 남는다. 박·마디 간격 또는 마디별 BPM의 최댓값이 최솟값보다 5% 넘게 크면 “박자 분석에서 곡 템포가 흔들려 고정 격자와 어긋날 수 있어요”라고 알린다. 오디오를 늘이거나 줄이지 않는다. 이후 빠르기를 바꿀 때 기존 클립 길이에 새 BPM / 이전 BPM을 곱해 재생 시간을 유지한다. 256마디 한도를 넘으면 변경을 거절하고 이유를 알린다.
- `midi/*.mid`는 `beat-import-midi --preview --song-clock`으로 변환한다. MIDI마다 템포 변화를 반영해 초로 바꾸고, 스템 기준 MIDI에는 `midi/manifest.json`의 지연 보정도 적용한다. 같은 첫 다운비트를 빼고 초 × BPM / 15로 스텝을 정한 뒤 기존 드럼·클립 변환을 쓴다. 분석 BPM이 없는 MIDI 전송은 120 BPM으로 환산한다. 첫 마디 전에 끝난 음은 제외하고 걸친 음은 첫 마디부터 남긴다. 소수 스텝 음표는 스윙이나 사람 손맛으로 다시 움직이지 않는다.

### 긴 오디오 클립의 재생과 내보내기

빌드 큐는 클립을 48 kHz 인터리브 float32로 만들며 모노는 믹스할 때까지 한 채널로 둔다. 8 MiB 미만은 기존 메모리 버퍼, 그 이상은 524,288프레임씩 처리해 프로젝트의 `cache/clips/`에서 만든 임시 `.pcm` 파일에 쓴다. 디렉터리와 파일을 `openat`·`O_NOFOLLOW`로 열고 같은 inode인지 확인한다. 쓰기 전에 파일 이름을 지우고, 쓰기를 닫은 뒤 읽기 전용 파일과 `mmap(PROT_READ, MAP_SHARED)`을 `VoiceBuffer`가 보유한다. 재생 중 파일을 교체하거나 잘라 매핑이 깨지지 않는다.

세션 캐시는 클립의 소리 설정과 프레임 수, 소스별 장치·inode·크기·수정 및 변경 시각으로 재사용을 판단한다. 트랙 음량이나 위치만 바꾸면 다시 만들지 않는다. 사라진 클립은 캐시에서 빼고, 스냅샷을 회수해 마지막 참조가 사라지면 매핑과 파일이 해제된다. 일반 버퍼 한도(512 MiB와 RAM의 1/8 중 작은 값)와 매핑 한도(4 GiB)는 별도다. 3분짜리 스테레오 12–16개가 함께 들어간다. 콜백은 준비한 포인터만 읽고 파일 작업이나 힙 할당을 하지 않는다. 내보내기는 전체 믹스의 게인 곡선을 공유해 스템을 한 개씩 쓴다. 이펙트와 자동화가 없는 단일 클립 트랙은 오프라인에서 들리지 않는 행을 건너뛴다.

## 외부 MIDI를 비트에서 편집하기 (2026-12-13)

비트가 열려 있으면 파일 → **MIDI 가져오기…**(⇧⌘I), 비트 막대의 메뉴, 트랙의 악기 칸에서 선택한다. `.mid`·`.midi` 여러 개나 Suno의 악기별 MIDI 폴더를 창이나 트랙 위에 놓아도 된다. 파일마다 첫 마디를 맞춘다. 빈 비트는 원래 MIDI의 빠르기로 시작한다. 이미 편곡한 비트에는 기존 빠르기와 연주 설정을 유지한 채 마지막 구간 뒤에 추가한다. 가져온 첫 클립을 피아노 롤에서 열고 드럼만 있으면 스텝 격자를 연다. 트랙·클립·드럼 수와 조정하거나 생략한 건수를 표시한다.

- `midi.midi_to_beat_spec`은 SMF 0/1의 PPQ를 쓴다. SMPTE 시간 분할은 거절한다. 첫 빠르기를 정수 50–200 BPM으로 제한하고 지정이 없으면 120 BPM을 쓴다. 이름, 원래 트랙 번호, 채널, GM 프로그램을 구분한다. 건반과 베이스는 빈 비트의 기본 줄을 쓸 수 있고 나머지는 별도의 악기 트랙이다. 음표 시작은 `4 × tick / PPQ − 16 × 클립 시작 마디` 스텝, 음높이는 21–108, 길이는 0.25–64 스텝이다. 64마디 경계를 넘는 클립과 걸친 음을 나누고 마지막 음이 끝나는 마디까지 구간을 만든다.
- 채널 9(0부터 셈)와 드럼 파트는 GM 음을 킥·스네어·햇 등 드럼 줄에 배치한다. 가까운 16분음표와의 차이를 `offset`(−0.45에서 +0.45)으로 남긴다. 같은 줄 같은 칸에는 가장 센 한 번을 남긴다. 최대 4마디 패턴을 쓰고 32구간을 넘길 때는 같은 구간의 뒤쪽을 교체 필인으로 기록해 다른 마디가 반복되지 않게 한다. 문서 한도를 넘으면 일부만 잘라 넣지 않고 오류를 알린다.
- `report.tracks`는 원본과 대상 줄을 연결한다. `report.warnings`는 4/4 이외의 박자, 도중 빠르기 변경, 서스테인 페달, 피치 벤드, 겹친 드럼, 음표 범위 조정 등을 종류별로 센다. 비트에서는 한 빠르기와 4/4 격자로 재생한다.
- CLI `aftertake-engine beat-import-midi <파일 또는 폴더> --title <새 이름>`은 새 프로젝트에만 첫 `beat.json`을 쓴다. `--project <기존 비트>`와 MCP `import_midi_to_beat(path, project=...)`는 엔진 소유 `beat_proposals.json`에 제안을 남긴다. Mac은 저장한 문서에 `--project … --preview`를 써서 파일을 쓰지 않는 JSON 변환을 요청한다. 변환 도중 프로젝트나 편집 내용이 바뀌면 적용하지 않는다. 앱이 한 번의 `BeatModel.change`로 적용하고 ⌘Z 한 번으로 되돌린다. 기존 비트의 `beat.json`은 앱만 쓴다.

## 비트부터 (2026-11-25)

사용자: "이거 DAW처럼 비트부터 까는 형태로도 할 수 있게 해줘. 그렇게 해서 약간 기반이 조금은 만들어진? 걸 기반으로 곡을 뽑아내볼수도 있게".
- 사용자가 고른 것: 패턴 찍기(마디마다 16칸 드럼, 마디별 코드, 코드를 따라가는 베이스, 구간), 소리는 내장 소리와 Suno Sounds, 만들기 전에 Suno로 먼저 시험.

**시험** (기록 `.omc/research/beat-first/README.md`, git 제외)
- 내장 소리로 합성한 90 BPM 붐뱁(87초)을 올렸다. 커버, 연장, 악기 추가를 등록한 래퍼 목소리와 시험 가사로 한 번씩 뽑았다.
- 첫 비트는 합친 소리가 +8.7 dBFS였는데, 마지막에 tanh로 눌러 "째지게 깨졌다".
  - 그 비트로는 비트 소리를 그대로 쓰는 연장과 악기 추가를 쓸 수 없었다.
  - 커버는 비트를 다시 연주해서 "이 스타일로 바로 하나 뽑아도 될 정도"였다(원래 비트 같지는 않음).
- 깎지 않고 부드러운 리미터로 맞춘 v2로는 "커버도, 연장도, 악기 추가도 다" 비트가 살았다.
- 악기 추가(audio-create, reference_audio_ids)를 내려받아 비트를 빼 봤다. 올린 비트를 샘플 하나 어긋남 없이 두되 5~10 dB 줄이고, 그 위에 목소리와 새로 연주한 드럼, 베이스, 건반을 얹는다.
- Suno Sounds:
  - 템포는 지키지만 "한 방 소리"와 요청한 코드는 지키지 않는다. 드럼 루프와 다른 코드가 나왔다.
  - 루프를 소리 시작점에서 자르면 쓸 만한 조각이 나온다. 하지만 낮은 소리 비율로 킥이라 고른 조각이 사용자에게는 셰이커처럼 들렸다.
  - 그래서 내장 소리가 기본이고, Sounds는 들어 보고 고르는 뒤 단계다.
- 비용: 곡 호출 한 번(2곡)에 15크레딧, 다운로드는 MP3도 다운로드 크레딧 하나.

**파일** (위 표)
- `project.json`은 엔진의 `new-beat` 또는 `create_beat`가 쓴다. `new-beat`는 `project.json`만 쓰고 앱이 시작 `beat.json`을 채우며, `create_beat`는 입력 검증을 마친 뒤 `beat.json`을 먼저 원자적으로 쓰고 `project.json`을 써서 불완전한 폴더가 보이지 않게 한다.
- `project.json`이 생긴 뒤 `beat.json`은 앱만 쓴다. 0.3초 묶음 저장이고, 앱을 끌 때와 다른 곡을 열 때는 바로 쓴다. 저장이 실패하면 알리고 다음 편집 때 다시 쓴다. 읽을 수 없으면 아무것도 저장하지 않는다. 읽은 값은 범위 안으로 맞춘다(템포 50~200, 마디 1~64, 패턴 1·2·4마디, 칸은 패턴 안, 구간 id 고유화).
- `beat_proposals.json`은 엔진(`propose_beat`, 잠금 안)만 쓴다. 기존 비트에 대한 AI의 수정 제안(`{id, label, note, created, base_updated, beat}`)이 쌓이고, 앱이 0.5초마다 변경을 감지해 들어 보고 `적용하기`(단일 ⌘Z 단계) 또는 `버리기`로 처리한다. 앱은 영수증을 `app.json`의 `handled_proposals`에 남기고(`applied`/`dismissed`), 다음 `propose_beat`가 처리된 항목을 `beat_proposals.json`에서 걷어 낸다.
- 비트 저장은 `bases/beat-<hash>.wav`와 `.json`이다.
  - `<hash>`는 비트 내용(저장 시각은 빼고)과 소리 판(`rendererVersion`)의 SHA-256 앞 12자리다.
  - 같은 비트는 같은 이름, 같은 샘플이다.

**BeatDocument** (`Beat/BeatDocument.swift`)
- 모양: `{schema_version, tempo, swing, key: {root, mode}, tracks: [{id, name, sound, gain_db, pan}], sections: [{id, name, bars, pattern: {bars: 1|2|4, hits: {트랙: [{step, vel}]}}, chords: [기호|null], mute: [트랙 id, "keys", "bass"]}], keys: {sound, rhythm, gain_db}, bass: {sound, rhythm, gain_db}, humanize, seed, updated, room?}`.
- `room`(0…1, 2026-12-06): 선택적 스튜디오 룸 리버브 send. `nil`이면 레거시 드라이 프로젝트를 그대로 유지하고, 새 템플릿은 `0.22`를 기본값으로 쓴다. `BeatMixer`가 행별 send 비율(`rowRoomSend`: 킥/베이스 0, 스네어/클랩/림/건반 등 룸 비율 반영)에 따라 vendored MIT `CFFTConvolver`와 결정론적 `BeatRoomIR`로 오디오 스레드 무할당 룸 버스를 합성한다.
- 구간은 순서대로 이어진다.
  - 드럼 패턴은 구간마다 따로다. 복제하면 따로 고친다.
  - 패턴이 구간보다 짧으면 되풀이하고 구간 끝에서 자른다.
- 코드는 구간마다 1~8마디를 되풀이한다.
  - 기호는 "Dm9", "B♭maj7"처럼 쓴다.
  - null은 앞 코드를 잇고, "N.C."에서는 건반과 베이스가 쉰다. 쉰 뒤의 null도 쉰다.
  - 키를 바꾸면 코드도 같이 옮겨진다. 장조·단조는 코드 고르는 창에서 먼저 보이는 코드만 바꾼다.
- 건반의 음:
  - 5음 이상 코드에서는 근음을 뺀다(베이스가 친다). 13화음은 5도도 뺀다.
  - 남은 음을 쌓는 순서 중 반음 간격이 없고 가운데가 B3에 가까운 것을 쓴다. 그래서 Dm9는 F3 A3 C4 E4로, 시험 비트와 같다.
  - 베이스는 근음을 E1~D#2 사이에서 친다.
- 재생되는 소리는 모두 칸에 있다. 시제품에 숨어 있던 고스트 스네어는 칸이 되었다(붐뱁 90의 1절, 2마디째 16번째 칸).
- 스윙은 곧게 0.5, 약간 0.57, 많이 0.64다.
- 사람 손맛:
  - 칸마다 정해진 값(seed, 마디, 칸, 줄)으로 타이밍을 ±3ms 안팎, 하이햇·셰이커·건반 세기를 조금 흔든다.
  - 다시 렌더해도 같다. 한 마디를 고쳐도 다른 마디는 그대로다.
- 시작용 비트: 붐뱁 90(시험 비트 v2), 로파이 80, 빈 비트(코드만).

**소리와 재생** (`Beat/`, `BeatSoundBank.swift`, `CTinySoundFont`)
- 기본 내장 신스(`ep` FM 전자 피아노, 사인 `808` 베이스, 드럼 7종)는 시제품 v2와 비트 단위까지 완전히 같게 유지된다.
- 2026-12-06부터 실제 악기 음색을 오프라인 빌드 큐에서 미리 렌더한다(재생 스레드 무잠금):
  - **macOS 내장 DLS (`AVAudioUnitSampler`)**: `/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls`로 `piano`, `rhodes`, `pad`, `acoustic-guitar`, `finger-bass`, `synth-bass`, `upright-bass` 제공(OS 버전에 따라 다를 수 있어 RenderTests 바이트 동등성 검사에서는 제외하며, DLS가 없으면 기본 신스로 안전하게 폴백한다).
  - **TinySoundFont (`CTinySoundFont`, MIT)**: `~/Library/Application Support/AfterTake/soundfonts/`의 `.sf2` 파일(`"sf2:<파일>[:프리셋]"`, 여기 프리셋 번호는 TinySoundFont의 정렬된 프리셋 인덱스)을 오프라인에서 결정론적으로 렌더한다.
  - `BeatScheduler` 음표 캐시 키와 `BeatModel.hash`는 `sound`와 뱅크 SHA-256 내용 지문(파일 크기+해시+프리셋 인덱스; `mtime`은 디스크 캐시 무효화에만 사용)을 함께 포함하며, **MIDI 내보내기**(`aftertake-engine beat-midi`)와 스트러델식 리듬 문자열(`"x..X.o"`)도 지원한다.
  - 잡음은 소리마다 정한 씨앗을 써서 늘 같다.
  - 드럼은 마지막 15ms에 걸쳐 0이 된다.
  - tanh는 소리 하나 안의 포화에만 쓴다. 합친 소리는 깎지 않는다.
- 재생기 구조(검토에서 갈린 것, 아래 검토 기록):
  - 소리는 편집마다 빌드 큐에서 미리 만든다(`BeatSnapshot`). 드럼 한 방, 건반과 베이스의 음 하나하나를 길이별로 만들고, 바뀐 음만 새로 만든다.
  - 재생기(`BeatMixer`)는 그 소리를 박자에 맞춰 섞기만 한다.
  - 칸을 누르면 그 칸이 다음에 올 때 들린다. 릴리스 빌드에서 처음부터 다시 만드는 데 0.05초, 저장할 소리를 만드는 데 0.08초 걸린다.
- 반복은 정확한 프레임에서 감는다.
  - 곡 재생기의 10ms 이음새를 쓰면 감을 때마다 첫 박이 10ms 당겨진다(Antigravity, Codex).
  - 감는 순간 울리던 소리는 그대로 울린다.
- 페이드:
  - 재생 시작, 멈춤, 이동은 10ms 페이드다.
  - 그 자리에서 이미 울리고 있어야 할 소리(앞에서 시작한 화음)는 10ms에 걸쳐 들어온다.
- 편집이나 템포가 바뀌면:
  - 재생 위치는 같은 구간의 같은 박 자리로 옮긴다.
  - 울리던 소리는 옛 소리로 끝까지 운다. 옛 스냅숏은 아무 소리도 그것을 읽지 않을 때 메인 스레드에서 놓는다.
- 리미터:
  - 5ms 앞을 보고, 0.5ms에 내려가고 120ms에 돌아온다. 천장은 −1 dBFS다.
  - 깎지 않고 줄인다.
  - 샘플마다 처리해서, 버퍼를 어떻게 나눠도 결과가 같다.
- 비트 파일은 같은 재생기를 오프라인으로 처음부터 돌린 것이다. 그래서 들은 것과 같다. 시험 비트 v2와 크기가 같다(RMS −13.6 dBFS, 크레스트 12.6 dB).
- 곡 재생기(`Player`)는 건드리지 않았다.
- 솔로는 들을 때만 쓰고, 저장하는 비트에는 영향이 없다. 구간에서 빼기(스피커 아이콘)는 비트의 일부다.

**화면** (`UI/BeatView.swift`, 2026-11-26 1차 재설계, 2026-12-04 초보자용 `쉽게 만들기` 기본화): 비트를 열면 곡 화면 대신 나온다.
- 다시 만든 까닭: 1단계 화면은 고른 구간의 드럼 칸을 첫 화면으로 보였고, 11-26 재설계는 DAW 타임라인(6줄 레인)과 드럼/코드 기호를 그대로 노출해 음악 이론이 없는 사용자에게 *"어떻게 써야 하는지 하나도 모르겠다"*는 반응을 얻었다. 12-04 재설계(Claude·Codex 공동 검토)는 기본 화면을 **쉽게 만들기**로 단순화하고 기존 화면은 **자세히 고치기** 전환 뒤에 남겼으며(`beat.json` 스키마와 오디오 엔진은 그대로 유지), 이어서 사람이 혼자 찍는 흐름뿐 아니라 AI가 비트를 생성(`create_beat`)하고 수정안을 보내(`propose_beat`) 앱에서 바로 A/B 비교해 들은 뒤 한 번에 적용/되돌리기하는 협업 흐름을 붙였다.
- AI 협업 UI (`BeatView.swift`, `AppModel.swift`):
  - 새 AI 비트 알림(`IncomingProjectBanner`): 앱이 2초마다·활성화 시 `projects/`를 확인해 AI가 `create_beat`로 만든 새 비트를 찾으면 상단에 `AI가 새 비트를 만들었어요: 제목` + `[열기]` / `[닫기]` 줄을 띄운다.
  - AI 제안 비교 막대(`BeatProposalBar`): `beat_proposals.json`에 대기 제안이 있으면 Vibe Picker·쉽게 만들기·자세히 고치기 위쪽에 표시된다. 제안 1개면 `[내 비트 | AI 제안 `]` 스위치로, 2개 이상이면 `[내 비트]` + 번호별 제안 알약과 `` ` `` 키로 즉시 A/B 비교 재생한다(`BeatModel.activeDoc`). 미리 듣는 동안에는 수동 편집·내보내기를 잠그고(수동 편집을 코드로 부르면 미리 듣기를 빠져 `doc`을 고친다), `[적용하기]`는 `⌘Z` 1단계로 반영하며 `[버리기]`와 함께 영수증을 `app.json`에 남긴다.
  - 안내 막대의 `[AI와 같이 고치기 복사]`는 현재 비트를 `get_beat`으로 읽고 `propose_beat`으로 다듬어 달라는 프롬프트를 복사한다.
- 첫 느낌 고르기(`BeatVibePickerView`, 새 비트를 만들 때): `새 비트` 창에서 이름만 받고 열면 전체 창 6개 스타일 카드(`새벽 감성 힙합`, `잔잔한 발라드`, `느긋한 로파이`, `밝은 팝`, `신나는 댄스`, `어두운 랩`)를 눌러 후렴을 바로 들어 보고 시작한다(또는 빈 비트에서 시작).
- **쉽게 만들기** (기본 화면, `1100×760`에서 스크롤 없이 한눈에):
  - 위: 제목, 처음으로, `[▶ 전체 듣기]`/`[⏸ 멈추기]`, 지금 자리, 반복 중일 때만 보이는 상태칩(`🔁 구간만 듣는 중 · 전체 듣기`), `[되돌리기]`, `[쉽게 만들기 | 자세히 고치기]` 전환, `[반주 파일 만들기]`/`[반주 파일 준비됨]`.
  - 단계 안내줄: `① 느낌 고르기 → ② 구간 세기 다듬기 → ③ 반주 파일 만들고 AI에게 요청`과 상태에 따라 바뀌는 `💡` 한 줄 안내(저장 후에는 `[AI에 보낼 말 복사]`, `[Finder에서 보기]`).
  - 전체 느낌: 스타일(`BeatVibe`, 구간 구조·길이는 유지한 채 스타일 교체 또는 들어 보고 고르기), 빠르기(`느리게`/`보통`/`빠르게` + `두드려 맞추기`), 분위기(`BeatMood`: 장/단조와 코드 진행을 함께 바꾸며 `따뜻하게`·`아련하게`·`밝게`·`어둡게` + `더 보기`).
  - 노래 흐름(`EasyFlowMap`): 마디 눈금·6줄 레인 없이 구간 블록 한 줄만 보여 주며, 블록 높이가 실제 소리 채움(`BeatEnergy.density`)을, 너비와 시간(`약 N초`)이 길이를 나타낸다. 재생 중/편집 중을 글자와 색으로 구분하고 재생선이 지나간다. 끝에 `+ 구간 추가`.
  - 고른 구간(`EasySectionCard`): `[▶ 이 구간만 계속 듣기]`, 소리 세기 3단(`조용히`·`보통`·`꽉 차게`, 한 번의 되돌리기로 패턴+뮤트 동시 적용, 자세히에서 고쳤으면 `직접 고침`), 길이 `[조금 짧게]` / `[조금 길게]`, `[복제]`, `[구간 관리]`(이름·옮기기·삭제).
- **자세히 고치기** (`BeatTopBar` + `BeatTimeline` + `SectionPanel`): 기존의 마디 눈금, 6줄 레인, 드럼 카드 8개, 코드 진행 카드와 마디별 코드, 드럼 직접 고치기(16칸), 곡 전체 설정, BPM·키를 그대로 유지한다.
- 위(`자세히 고치기`): 제목, 처음으로(0:00으로 가고, 0:00에서 시작하지 않는 구간 반복은 푼다), 재생, 지금 자리(구간 · 0:08. 마디 번호는 눈금에), 빠르기(바깥을 누르면 적용되고 Esc는 취소), 키(장조·단조), 이 구간만 반복(L), `[쉽게 만들기 | 자세히 고치기]`, 비트 저장(지금 비트가 저장된 상태면 "비트 저장됨", 고치면 다시 "비트 저장").
- 곡 타임라인(전체 너비): 왼쪽에 줄 이름(마디, 구간, 코드, 드럼, 건반, 베이스).
  - 눈금: 누르거나 끌면 재생 위치가 그 마디로 간다(재생을 시작하지는 않는다).
  - 구간 블록: 마디 수만큼 길다. 가장 짧은 구간도 72pt 이상이 되게 넓히고, 넘치면 옆으로 넘긴다. 누르면 그 구간을 고른다. 오른쪽 끝을 끌면 마디 수가 바뀐다(마디 단위, 끄는 동안 "16 → 18", 끌기 한 번이 되돌리기 한 번). 고른 블록의 ⋯에 이름 바꾸기, 복제, 옮기기, 삭제. 끝에 구간 추가(고른 구간 뒤에).
  - 코드 줄: 마디마다 그 마디에서 나는 코드(앞 코드 그대로와 쉬기를 풀어서). 구간의 코드가 다시 시작하는 곳에 긴 선. 이름이 마디에 안 들어가면 작게, 그다음 maj를 M으로 줄인다.
  - 드럼 줄: 구간마다 패턴 이름과 "2마디씩 반복", 반복마다 눈금.
  - 건반·베이스 줄: 실제로 치는 마디만 색칠(그 구간에서 끄지 않았고 코드가 쉬지 않는 마디).
  - 재생선이 곡 전체를 지나간다.
- 고른 구간(아래):
  - 이름, 마디 수, 여기서부터 듣기, 복제·앞으로·뒤로·삭제(글자 단추).
  - 드럼: 이름 붙은 패턴 카드 8개(붐뱁, 하프타임, 트랩, 네 박 킥, 잔잔하게, 킥과 하이햇, 하이햇만, 드럼 없음). 카드마다 한 줄 설명과 첫 마디 모양. 멈춰 있을 때 고르면 그 구간을 반복해서 들려주고, 다른 구간이 재생 중일 때 고르면 이 구간으로 옮겨 들려준다(새 빌드가 끝난 뒤 첫 박부터). 카드와 다르면 "직접 고친 패턴". 드럼 직접 고치기를 열면 1단계의 칸(되풀이 길이 1·2·4마디)이 나온다.
  - 코드: 이름 붙은 진행 카드(장조: 재즈풍 힙합 2516, 아련한 발라드 4536, 밝은 팝 1564, 감성 팝 6415, 내려가는 로파이 4321, 두 코드 41. 단조: 1637, 16, 1765, 1451). 카드에는 지금 키로 쓴 코드가 먼저 나온다. 고르면 그 구간의 코드 순환이 된다. 그 아래 마디마다 코드 단추와 "4마디마다 되풀이".
  - 악기: 건반, 베이스를 이 구간에서 켜고 끄는 스위치.
  - 곡 전체 설정(접힘): 튀는 느낌(스윙), 사람이 친 느낌, 건반 치는 방식, 베이스 치는 방식, 건반·베이스 크기. 모든 구간에 똑같이 적용된다고 적는다.
  - 곡 만들기: 비트 저장을 누르고 Claude에게 "이 비트로 곡 뽑아 줘"라고 하라는 한 줄과, 저장한 파일의 Finder 링크(저장 뒤 비트를 고쳤으면 다시 저장하라는 안내).
- 프리셋은 파일 형식을 바꾸지 않는다(`Beat/BeatPresets.swift`): 카드를 고르면 그 DrumPattern이나 코드 순환을 구간에 쓴다. 이름은 패턴이 프리셋과 같을 때만 보인다. 시작 비트(붐뱁 90, 로파이 80, 빈 비트)도 프리셋으로 만들어서 처음부터 이름이 보인다. 붐뱁 꽉 차게와 로파이는 프리셋으로 남지만 카드는 아니다.
- 비트를 열면 1절이 있으면 1절을 고른다(전주는 하이햇만이라 카드 첫인상이 나쁘다). 자동 재생은 하지 않는다. 접힌 곳은 닫혀 있다.
- 단축키: Space, Home, L, ⌘Z.
- 설계 검토(2026-11-26, Codex, Grok, DeepSeek). 브리프: `.omc/research/beat-first/redesign-brief.md`.
  - 셋이 같은 점: 곡 타임라인을 첫 화면으로. 두 번 눌러 재생은 빼고(누르기와 부딪힌다) 듣기는 단추로. 이름 붙은 드럼 카드는 누르면 적용하고 들려준다. 코드 진행 카드는 지금 키의 코드를 먼저 보이고 숫자 표기는 작게. 오른쪽 패널은 빼고 곡 뽑기는 한 줄로. 어려운 설정은 접는다. 카드가 빠르기를 몰래 바꾸지 않는다.
  - 갈린 것과 고른 것:
    - 블록 끝 끌기: DeepSeek, Grok은 넣되 숫자 표시와 되돌리기, 최소 너비. Codex는 나중에. → 넣었다(72pt 최소 너비, 끄는 동안 숫자, 끌기 한 번이 되돌리기 한 번). 마디 수 단추도 그대로.
    - 카드 목록: 붐뱁 꽉 차게는 DeepSeek, Grok이 빼자고 했다(커버는 셰이커 하나를 남기지 않는다). 로파이는 Grok이 빼자고 했다(대부분 곡 전체의 스윙이다). Codex는 기본 팝, 느긋한 R&B를 넣자고 했다. → Grok의 8개를 따랐다.
    - 진행 이름: Grok은 4536, 6415 같은 숫자 이름, Codex와 DeepSeek은 느낌 이름에 숫자를 곁들이기. → 느낌 이름 + 숫자(로마 숫자는 쓰지 않음).
    - 건반·베이스 줄: Grok은 블록 위 글자로, Codex는 한 줄로 합치자, DeepSeek은 줄 이름을 붙이자고 했다. → 얇은 두 줄에 이름을 붙였다(어디서 쉬는지가 보인다).
    - 드럼 칸 위치: Grok은 열면 카드 자리를 대신하게(카드로 돌아가기). → 카드 아래에 펼친다.
    - 멈춰 있을 때 카드를 고르면: Grok은 그 구간 반복을 켜고 재생, Codex는 그 구간에서 들려주기. → 구간 반복을 켜고 재생.
  - 받지 않은 것: 빠르기 제안(카드가 "90 근처"라고 알려 주기, DeepSeek, Codex는 확인을 받고 바꾸기)은 나중에. 처음 한 번만 보이는 안내(DeepSeek)는 지금은 늘 보이는 한 줄.

**MCP**
- `get_beat`: 템포, 스윙, 키, 건반·베이스 설정, 구간마다 id·마디·시작 마디·초·마디별 코드·패턴·실제로 나는 드럼·건반·베이스, AI 제안 목록(`proposals`, 대기 수 `pending_proposals`), 그리고 저장한 비트 파일(최신순).
  - 비트 파일마다 지금 비트와 같은지(`current`) 알려 준다. 다르면 그때의 템포와 구간을 함께 준다.
  - 사본이 없는 WAV(다 쓰지 못한 저장)는 내놓지 않는다.
- `create_beat`(2026-12-04): AI가 새 비트를 처음부터 만든다(`vibe`, `tempo`, `swing`, `key`, `mood`, `keys_rhythm`, `bass_rhythm`, `sections` 등; `beat.py`에 14개 드럼 프리셋·10개 코드 진행·6개 스타일·유효성 검증을 앱과 1:1로 구현). 폴더 생성 전 모든 입력을 검증하고, `beat.json`을 먼저 쓴 뒤 `project.json`을 써서 앱이 불완전한 프로젝트를 열지 않게 한다.
- `propose_beat`(2026-12-04): 기존 비트의 수정안을 `beat_proposals.json`에 제안한다(`beat.json`은 절대 직접 덮어쓰지 않음). `vibe`/`tempo`/`swing`/`key`(전조)/`mood`와 `sections`(전체 교체) 또는 `section_edits`(`update`, `add`, `remove`, `move`)를 받아 변화 요약을 반환하며, 변경 사항 없는 제안은 거절하고 `app.json`에 처리된 제안은 다음 제안 시 정리한다.
- 곡 도구는 비트를 거절하고 get_beat으로 안내한다. `list_projects`는 `kind`를 준다.
- 안내문에는 비트가 있다는 한 줄(`get_beat`, `create_beat`, `propose_beat`)만 둔다(3,200자 제한). 곡 뽑는 법은 get_beat 설명에 있다.

**다음 단계 & DAW 고도화 로드맵 (2026-12-09)**
- **DAW Phase 1 완료 — 작곡·편곡 코어 (`Beat/` · `UI/PianoRollView.swift` · `UI/BeatTracksView.swift`)**:
  - **파일 계약 확장 (100% 하위 호환)**: `beat.json`의 모든 신규 필드는 선택(`Optional`)으로 추가되어 레거시 파일 디코드와 `BeatModel.hash` 이름을 그대로 유지한다.
    - `StepHit`: 선택적 `offset?`(-0.45..0.45 16분음표), `ratchet?`(2/3/4/6/8연 롤), `prob?`(0.1..1.0, `doc.seed` 기반 결정론적 확률).
    - `BeatTrack`: 드럼 12종(`kick`, `808-kick`, `snare`, `clap`, `rim`, `tom-hi`, `tom-lo`, `hat`, `openhat`, `crash`, `shaker`, `perc`), 최대 24트랙, 선택적 `pitch_semi?`(-24..24), `sample?`(심볼릭 링크·탈출을 차단한 프로젝트 내 `samples/<파일>` 커스텀 원샷 WAV/AIFF/MP3), `room_send?`.
    - `BeatSection.fills`: 특정 마디에 교체(`replace`) 또는 덧입힘으로 들어가는 `DrumFill` (`snare-roll`, `trap-roll`, `tom-fill`, `buildup`, `dropout`, `crash-in` 프리셋 또는 직접 편집).
    - `InstrumentTrack` & `MidiClip` / `MidiNote`: 최대 16개 멜로디/화음 트랙(내장 신스 `lead`, `pluck`, `pad-synth`, `bell`, `sub-bass` + 확장 DLS + `.sf2`) 및 최대 128개 마디 단위 루프 가능한 MIDI 클립. `"keys"`/`"bass"`에 클립을 두면 해당 마디 범위는 자동 반주를 대체하며, 기존 코드/베이스를 피아노 롤 클립으로 변환(`convertChordsToMidiClip`)할 수 있다.
  - **UI & 내보내기**: `자세히 고치기` 아래 `[구간 · 패턴 | 피아노 롤 | 트랙 · 샘플]` 탭 전환, 스케일 가이드/스케일 맞춤·벨로시티 레인·다중 선택 피아노 롤, 타임라인 클립 드래그 이동/리사이즈/분할(`⌘D` 복제), 드럼 트랙 원샷 샘플 드래그 앤 드롭, 트랙별 24-bit WAV 스템 일괄 내보내기(`bases/stems-<hash>/`), 다중 채널 Type-1 MIDI 내보내기(`aftertake-engine beat-midi`)와 `create_beat`/`propose_beat` MCP 협업을 지원한다.
- **DAW Phase 2 — 믹서, 오토메이션, 음량 계측**
  - `자세히 고치기 → 믹서`에서 드럼·건반·베이스·악기 스트립을 가로로 스크롤한다. 우측 마스터는 자리를 지킨다. 채널 스트립에서 페이더·팬·센드·뮤트·솔로와 EQ·컴프 팝오버를 쓴다. 오토메이션 패널에서 새 레인의 대상·파라미터·곡선을 고르고 레인을 추가한 뒤 그래프를 클릭해 점을 만든다. 활성 레인이 제어하는 페이더·팬·센드에 `AUTO`를 표시한다. 점은 드래그로 옮기고 더블 클릭이나 우클릭 메뉴로 지운다. 드래그 전체는 한 번의 ⌘Z로 되돌린다.
  - `beat.json`의 선택 필드 `mixer`, `delay`, `master`, `automation`은 비어 있으면 생략한다. 기존 비트의 해시와 기본 리미터 상한 `0.891`(약 −1 dBFS)을 유지한다. 건반·베이스의 선택 필드 `pan`(−1…1)과 `room_send`(0…1)는 각 스트립에서 편집한다. 기본 룸 센드는 건반 0.35, 베이스 0이다.
  - `mixer`는 드럼 트랙 ID, `"keys"`, `"bass"`, 악기 트랙 ID를 키로 쓴다. 트랙 ID는 서로 고유하며 `keys`, `bass`, `master`는 예약 ID다. 채널의 `eq?`, `comp?`, `delay_send?`(0…1), `mute?`를 저장한다. 솔로는 세션에서만 적용한다.
  - `eq`는 RBJ 하이패스 `hp_hz?`(20…500), 저음 셸프 `low_db`(−12…12), `low_hz?`(40…400, 기본 100), 중음 피크 `mid_db`(−12…12), `mid_hz?`(250…6000, 기본 1000), `mid_q?`(0.3…8, 기본 1), 고음 셸프 `high_db`(−12…12), `high_hz?`(2000…16000, 기본 6000), `bypass?`를 갖는다. `hp_hz`를 생략하면 하이패스를 끈다.
  - `comp`는 스테레오 소프트 니 컴프레서다. `threshold_db`(−48…0), `ratio`(1…20), `attack_ms`(0.5…100), `release_ms`(20…1000), `makeup_db?`(0…24), `sidechain_source?`(트랙 ID), `bypass?`를 갖는다. 외부 키는 EQ·컴프·페이더 앞의 원신호에서 읽으므로 솔로와 채널 뮤트 중에도 동작한다. 키가 없거나 자기 자신을 가리키면 해당 컴프레서의 입력으로 작동한다.
  - `delay`는 `enabled?`, `division?`(`1/4`, `1/8`, `1/8d`, `1/16`, `1/4t`), `feedback?`(0…0.85), `mix?`(0…1), `hp_hz?`(40…1000), `lp_hz?`(1000…16000), `ping_pong?`를 갖는다. 기본값은 꺼짐, 8분음표, 피드백 0.35, 리턴 0.25, 120 Hz/6000 Hz다. 핑퐁은 좌우 입력의 평균을 왼쪽에 넣고 반복마다 반대편으로 보낸다. 이동·정지 시 짧게 페이드한다. 딜레이 꼬리는 리턴과 필터 감쇠를 반영해 −60 dB까지 계산하고 곡 끝에서 최대 6초를 더한다.
  - `master`에 `gain_db?`(−12…6), `eq?`, `comp?`, `limiter_drive_db?`(0…12), 룩어헤드 리미터(`limiter_ceiling_db?`, −3…0)를 적용한다. 클립 표시는 드라이브 전 피크가 0 dBFS에 닿으면 켜진다. 출력에 ITU-R BS.1770-4 K-weighting을 적용해 순간(400 ms)·단기(3 s) LUFS를 읽는다. [ITU-R BS.1770-4](https://www.itu.int/rec/R-REC-BS.1770-4-201510-S)
  - `automation` 레인은 `{id, target, param, points, muted?}`를 갖는다. `target`은 트랙 ID 또는 `master`다. 각 점은 `{id, step, value, curve?}`이며 `step`은 곡 시작부터의 16분음표 위치(0 이상)다. 점에서 다음 점까지 `linear`, `step` 또는 `exp`를 적용하고 양 끝 바깥에서는 끝값을 유지한다. `exp`는 같은 부호에서 지수 보간을, 0이나 부호가 바뀌는 선분에서 제곱 이징을 쓴다.
  - 오토메이션 파라미터는 `gain_db`(채널 −24…12, 마스터 −12…6), `pan`(−1…1), `room_send`·`delay_send`(0…1), `eq_low_db`·`eq_mid_db`·`eq_high_db`(−12…12), `hp_hz`(20…500)다. 마스터의 룸 오토메이션은 룸 리턴 음량을, 딜레이 오토메이션은 채널 센드를 합친 뒤의 양을 조절한다. 대상과 파라미터가 같은 레인을 추가하면 기존 레인을 선택한다. 저장된 값에 중복이 있으면 마지막 레인을 남긴다.
  - 재생·반주 WAV·스템 WAV는 같은 믹서를 거친다. 스냅샷을 만들 때 이벤트, 음원 포인터, 채널 설정, 오토메이션 점을 연속 버퍼로 준비한다. 오디오 콜백은 트랙별 원신호를 먼저 만들고 EQ 목표를 최대 64샘플 간격으로 갱신한다. 피크·컴프 게인 감소·LUFS는 원자적 스냅샷으로 믹서 미터에만 초당 약 30회 전달한다.
  - 스템 일괄 내보내기는 전체 믹스를 한 번 렌더해 마스터 컴프·드라이브·리미터의 샘플별 게인을 기록한다. 각 스템의 채널 처리와 리턴에 마스터 게인·EQ를 적용한 뒤 기록한 게인을 룩어헤드에 맞춰 곱한다. 채널 뮤트 행은 건너뛰며, 스템의 PCM 합은 부동소수점 반올림 오차 안에서 전체 믹스와 같다. 24-bit WAV는 각 스템을 풀스케일 안에서 양자화한다.
  - MCP `create_beat`는 네 믹서 필드의 전체 값을 받는다. `get_beat`는 들어 있는 값만 반환한다. `propose_beat`의 `mixer_edits`는 `{"bass": {"comp": {"sidechain_source": "kick"}}, "hat": null}`처럼 행별 필드를 병합하고 `null`인 행을 지운다. `automation_edits`는 레인 ID로 `add`, `update`, `remove`를 실행하고 `points`를 주면 그 레인의 점을 교체한다. `mixer` 또는 `automation` 전체 교체도 지원한다. `delay`·`master`는 필드를 병합하고 `{}`로 초기화한다. 새 입력의 범위를 검증하고 제안은 `beat_proposals.json`에만 기록한다.
- **DAW Phase 3 — 녹음, 오디오 클립, 곡·비트 연결**
  - 자세히 고치기의 녹음 버튼이나 `R`로 녹음을 시작하고 멈춘다. 입력 채널을 고르고, 녹음할 오디오 트랙의 `R`을 켠다. 카운트인은 꺼짐·1마디·2마디를 지원한다. 카운트인 뒤의 메트로놈은 따로 켜고 끌 수 있다. 입력 모니터와 트랙 모니터를 쓰고 입력 피크와 현재 테이크 시간을 본다. 반복 중에는 구간을 한 번 돌 때마다 테이크가 추가된다.
  - 타임라인은 마디 기준 오디오 클립과 파형을 표시한다. 블록을 끌어 옮기고 양 끝을 끌어 자른다. 더블 클릭이나 테이크 배지에서 클립의 페이드와 컴프를 편집한다. 테이크를 눌러 듣고, 파형을 가로질러 해당 구간을 고른다. 선택이 없는 구간은 활성 테이크나 원본 파일을 재생한다. 컴프 확정은 처리된 WAV를 새로 쓰고, 되돌리면 이전 편집과 테이크를 다시 쓴다.
  - `beat.json`에는 선택 필드 `audio_tracks`(최대 16개), `audio_clips`(최대 128개), `linked_song`, `stems_weights_license`를 저장한다. `stems_weights_license`는 곡에서 연구용(`#327`) 스템을 가져올 때 그 라이선스를 남기고(값이 있을 때만 쓰며 렌더 해시에서 빼므로 기존 해시 `159074523662`는 그대로), 그 비트로 만든 곡의 `stems.json` `source.weights_license`로 옮겨져 발매 점검이 계속 경고한다. 각 오디오 클립에는 소스 파일이나 테이크(최대 32개), 활성 테이크, 컴프 구간을 담는다. 소스 파일은 프로젝트의 `recordings/` 또는 `samples/`에 두고 심볼릭 링크와 상위 경로를 거부한다. 링크는 같은 프로젝트 디렉터리 안의 단일 폴더 이름이다. 기존 파일의 렌더 해시는 유지하며 오디오가 있으면 소스의 SHA-256도 해시에 넣는다.
  - 입력 콜백은 채널별 고정 크기 SPSC 버퍼와 원자적 피크를 갱신한다. 쓰기 큐가 입력을 고품질로 리샘플링하고 48 kHz WAV를 완성해 `recordings/`에 게시한다. 장치 지연과 리미터 룩어헤드를 테이크의 재생 시작 위치에 반영하며, 뒤 테이크의 시작을 겹쳐 저장해 반복 경계의 보정에 쓴다. 오디오 클립은 빌드 큐에서 리샘플링과 교차 페이드를 마치고 Phase 2 채널 경로를 함께 쓴다. 카운트인, 메트로놈과 입력 모니터는 마스터 리미터와 미터 뒤의 실시간 출력에만 섞는다. 재생에 필요한 클립을 읽지 못하면 WAV·스템 내보내기와 곡 만들기를 중단한다.
  - 곡 다듬기로 열기는 연결된 곡이 없으면 48 kHz·24-bit 스테레오 믹스, 편집 가능한 채널별 또는 묶음 스템, Type-1 MIDI를 담은 곡 폴더를 만든다. `stems.json`의 출처는 `aftertake-beat`이고, 스템은 `fix: true`와 지연 0을 기록한다. 곡의 `linked_beat`와 비트의 `linked_song`으로 두 화면을 오간다. 새 Song으로 다시 만들기를 선택하면 이전 곡을 보존하고 비트의 연결을 새 곡으로 갱신한다. 비트에서 같은 디렉터리의 곡 원본이나 스템을 가져오면 별도 녹음 파일과 클립이 생긴다.
  - MCP `get_beat`는 오디오 트랙·클립·테이크·컴프·연결된 곡 정보를 준다. `propose_beat`는 전달된 `audio_track_edits`와 `audio_clip_edits`만 반영해 `beat_proposals.json`에 쓴다. 제안 뒤 앱에서 바꾼 오디오 항목은 적용할 때 보존한다.
- **DAW Phase 4 — Audio Unit과 하드웨어 MIDI**
  - 자세히 고치기의 악기 음색 메뉴에서 설치된 macOS AUv3/AUv2 악기를 고른다. 채널과 마스터 믹서에서 AU 이펙트를 슬롯 순서대로 최대 네 개 사용하며, 각 슬롯에서 바이패스, 순서 변경, 제거를 한다. 플러그인 창은 제조사가 제공한 UI나 파라미터 슬라이더를 표시한다. 바이패스, 팩토리 프리셋, 파라미터 편집을 되돌림으로 관리한다.
  - 악기 트랙의 `au_instrument`와 채널·마스터의 `au_inserts`는 선택 필드다. 각 기술자는 UInt32 FourCC `type`, `subtype`, `manufacturer`와 `name`, `manufacturer_name`을 저장한다. `bypass`, `preset_name`, `state_b64`를 선택으로 저장한다. 상태는 플러그인의 plist를 엄격한 Base64로 인코딩하며, 디코딩 후 2 MiB 및 인코딩 시 2,796,204바이트를 상한으로 둔다. 잘못된 상태는 건너뛴다. 설치되지 않거나 준비할 수 없는 악기는 트랙의 `sound`로 재생하고, 이펙트는 건너뛰며 상태 메시지를 표시한다. 같은 상태인지는 적힌 바이트가 아니라 풀어 본 값으로 견준다(2026-12-22): Swift 사전은 같은 값이라도 키 순서가 달라 plist 바이트가 매번 다를 수 있고, 바이트로 견주면 되돌린 직후의 읽기가 새 편집으로 잡혀 다시 실행이 사라진다.
  - 빌드 큐에서 AU 악기의 다성 MIDI 클립을 48 kHz 음원 버퍼에 렌더하고, 예약된 MIDI 타이밍·템포·옥타브·플러그인 상태가 같으면 재사용한다. 일반 재생, 반복, A/B, WAV·스템 내보내기는 같은 클립 버퍼의 프레임을 참조한다. 채널 인서트는 EQ·컴프·페이더 앞에서, 마스터 인서트는 리턴 합산과 마스터 EQ 뒤에서 동작한다. 인서트 인스턴스와 입출력 버퍼는 스냅샷과 회수 풀에서 소유한다. 오프라인 렌더링은 별도의 인스턴스를 사용한다. 마스터 AU의 처리는 각 스템에도 적용하며, 비선형 마스터 플러그인을 사용하면 개별 스템 합과 전체 믹스가 달라질 수 있다.
  - MIDI 기기 설정에서 입력(특정 기기 또는 모든 기기), 24 PPQN 클럭과 Start/Stop을 보낼 출력, 입력 퀀타이즈(끄기·1/16·1/8), 오버더빙 또는 교체, QWERTY 건반을 고른다. 키보드와 하드웨어 MIDI로 고른 파트를 연주한다. MIDI 녹음 대기 버튼을 켠 트랙은 녹음 버튼의 대상으로 지정된다. 카운트인 중 입력은 기록에서 제외하고, CC64로 음표 길이를 페달에서 발을 뗄 때까지 유지한다. 한 번의 녹음을 하나의 되돌림으로 피아노 롤에 저장한다.
  - `midi_mappings`는 최대 64개의 선택 필드다. 각 항목은 `id`, `cc`(0…127), 선택 `channel`(0…15, 생략하면 옴니), `target`(행 ID 또는 `master`), `param`(오토메이션 파라미터), 선택 `min_val`과 `max_val`을 가진다. MIDI Learn으로 장치 조절기를 움직이면 같은 CC·채널 또는 같은 대상·파라미터의 기존 매핑을 교체한다. 채널이 일치하는 매핑을 우선하며, 연속 CC 변경은 한 되돌림으로 묶는다. 비어 있는 Phase 4 필드는 JSON과 해시에서 생략한다.
  - `create_beat`는 AU 기술자와 MIDI 매핑을 검증한다. `get_beat`는 기술자와 경로 정보를 반환하며 `state_b64`는 응답에서 생략한다. `propose_beat`는 편집과 무관한 AU 상태를 그대로 보존한다. `au_bypass_edits`는 트랙 또는 마스터의 인서트 인덱스로, `midi_mapping_edits`는 매핑 ID로 변경한다. 제안은 `beat_proposals.json`에만 기록하고 사용자가 앱에서 적용하면 `beat.json`이 갱신된다.
- Suno 연결/곡 뽑기·가져오기 연동: 요청 영수증과 테이크 비교 흐름은 별도 단계로 이어간다.

## 검토 기록

2026-11-11 설계 초안을 Codex, Grok, Antigravity, Qwen, GLM에게 검토받았다. 반영한 것:
- 재생: 다중 PlayerNode에서 소스 노드 하나로 바꿨다. 시작 시각이 어긋나는 문제, 볼륨을 바꿀 때 나는 틱 소리, 메모리 문제를 피한다(Codex, GLM).
- 후보: 지연 자동 보정(GLM), 바뀌지 않는 슬롯, 고친 구간 표시, 기준 후보 위에 쌓기, 구간 추출 도구(Antigravity), WAV 먼저 쓰고 JSON 나중에(Qwen, Antigravity).
- 짚기: 점 표시와 1ms/10ms 이동, 자동 기준 단어, 강도와 지킬 것(Grok), 채택 상태(Antigravity, Grok), 가사 오프셋(GLM, Grok).
- 상태: session은 이벤트 때만 쓰고, 앱이 살아 있는지 표시하고, 선택이 아니라 표시를 고칠 대상으로 삼는다(GLM, Grok, Antigravity).
- 반영하지 않은 것: 단어 정렬을 v0에서 빼자는 의견(Antigravity). 이미 구현했고, 시험 곡 201단어 중 추정은 1개였다.

같은 날 코드 리뷰(Codex, DeepSeek는 앱 / Antigravity는 엔진. Devin은 두 번 빈 응답이라 Antigravity로 대신했다). 고친 것은 모두 회귀 테스트를 붙였다.
- 앱: 프로젝트를 바꿀 때 저장 대기 중이던 표시가 새 프로젝트에 쓰이던 문제, 슬롯이 재사용될 때 이전 소리가 새 라벨로 들리던 문제, 표시를 드래그하는 중 화면이 스크롤되던 문제, 음량 맞춤 이득이 위치 이동 뒤 갱신되지 않던 문제, 0초에서 시작하는 반복의 경계 클릭, 반복이 출력 지연보다 짧을 때 위치 계산, 표시를 추가한 뒤 session에 남던 선택, 같은 초 안에 바뀐 파일의 캐시 키, 렌더 잠금 안에서 PCM을 해제하던 문제(Codex, DeepSeek).
- 엔진: 음수 지연 구간에 무음이 덧붙던 문제, 단어 시각이 뒤집히던 경계 경우, 곡 끝 구간의 지연 보정, 병렬 add_candidate의 슬롯 중복(프로젝트 잠금), 좌우 역위상 차이가 changed에서 빠지던 문제, get_project 줄 시각의 가사 오프셋(Antigravity).
- 남은 것: 렌더 스레드는 여전히 짧은 잠금을 잡는다. 메인 스레드 쪽 임계 구역을 포인터와 숫자 대입으로 줄였다. 원자적 스냅샷 구조는 처리 체인을 붙일 때 다시 본다.

2026-11-12 UI/UX 리뷰(Codex, Antigravity, Grok, Qwen, GLM, DeepSeek. Devin은 빈 응답). 여섯 곳이 모두 꼽은 것: Claude에게 부탁하는 길과 진행 상태가 없음, 듣기(점)와 고르기가 헷갈림, 전체 보기 가사가 숫자 줄처럼 보임, 파형 위아래 빈 공간. 반영한 것: 부탁하기와 복사 두 가지, 듣는 줄 표시와 "고르기 → 골랐어요"(다시 누르면 취소), 원본 그대로 고르기, 줄 번호 삭제, 파형 높이 고정, 바뀐 구간만 검게, 핀 전용 줄, 짚기를 주 버튼으로, 듣는 소리 전환 버튼, 펼쳐지는 상세, "고칠 세기", 클릭해도 선택 유지, 확대 버튼, 처음 한 번 말풍선, 밤 메모 색, 분할 버튼 접근성.

같은 날 바뀐 코드를 Codex가 리뷰했다. 고친 것: 왼쪽 여백에서 끌면 생기던 크래시, 슬롯 없는(10번째부터) 후보가 원본을 틀면서 골라지던 문제, 복사한 요청문이 slug만 담아 다른 프로젝트를 가리킬 수 있던 문제(이제 폴더 경로), 고른 후보가 지워지면 취소할 길이 없던 문제(상세에 "다시 고르기"), 같은 초에 만든 후보가 새 부탁의 답으로 세어지던 문제(양쪽 시각을 밀리초로), 멈춘 반복 안을 클릭하면 시작점으로 돌아가던 문제, 바뀐 곳이 없는 후보가 통째로 검게 그려지던 문제. 직접 찾은 것: 클릭해도 선택이 남게 바꾼 뒤 화살표와 Delete가 엉뚱하게 짚은 곳을 옮기거나 지울 수 있어서, 짚은 곳을 막 고른 때만 듣게 했다.

2026-11-12 뺀 소리 듣기, 세기 묶음, 멜로디 지킴 확인을 넣고 DeepSeek와 Codex가 리뷰했다. 고친 것: MCP `add_candidate`가 새 인자를 받지 않아 모든 호출이 실패하던 문제(Codex), 플레이어 전환이 실패해도 "뺀 소리 듣는 중"으로 남던 문제(둘 다), 듣던 뺀 소리의 후보가 지워지면 원본 전체로 튀던 문제(Codex, 이제 무음에서 페이드), 원본 쪽 크기만 보고 비교 프레임을 고르던 문제(DeepSeek, 이제 곡 기준 바닥과 새 소리 규칙), 좌우 반대 위상 소리를 못 보던 문제와 0.15초 안쪽 음 변화를 놓치던 문제(Codex). 반영하지 않은 것: 짧아진 끝을 멜로디 변화로 치기(끝 처리와 구별 불가), 옥타브 비교(Suno 재생성에서 드묾, 한계로 적음), 렌더 함수 무한 재귀 의심(DeepSeek. 오버로드가 맞게 풀린다. 이름만 `tapValue`로 바꿈), 모노 파일에서 깨짐(DeepSeek. decode는 늘 (n, ch)).

2026-11-12 비슷한 곳 찾기 설계를 Codex와 Grok에게 물었다(GLM은 실행 환경 오류로 답 없음). 둘 다 같은 점: ±0.15초에서 가장 센 소리를 기준으로 고르면 스네어를 잡는다(실측으로도 그랬다 → 25ms 거리 가중, ±0.05초), 다시 찾을 때 id가 바뀌면 뺀 제안이 되살아난다(→ 자리 기준 id 유지), 긴 잡음 구간은 같은 방식으로 안 된다(→ 1초 제한, 다음에 질감 비교), 제안은 표시가 아니고 겹침은 표시 규칙. Codex: 기준 소리를 들려줄 것(→ "이 소리로 찾았어요"), 모두 짚기 되돌리기. Grok: 앱이 suggestions.json을 다시 읽어야 한다(→ 폴링에 추가), 받을 때 문제·메모·세기를 옮기고 부탁은 하지 않는다. 구현 뒤 Codex와 DeepSeek가 코드를 리뷰했다. 고친 것: 타임라인의 제안 핀을 누른 뒤 Delete를 누르면 멀리 있는 원래 표시가 지워지던 문제(Codex), 제안을 들은 뒤 원래 표시의 소리를 누르면 제안 자리를 계속 반복하던 문제(Codex), 다시 찾을 때 두 제안이 같은 id를 받던 문제(Codex, DeepSeek), 엔진이 이미 짚은 자리를 파일에서 빼서 되돌리기 뒤에 제안이 돌아오지 않던 문제(Codex), 다른 소리로 바꿔도 "듣는 중"이 남던 문제(Codex). 반영하지 않은 것: 제안을 들은 뒤 반복이 켜진 채 남는 것(DeepSeek. 고친 소리 듣기와 같은 동작), 반영하지 않은 설계: 결함 종류별 다른 특징(Codex, Grok. 하나의 "솟은 모양"으로 세 종류를 시험에서 함께 잡아서 v1은 하나로 둠), median+k·MAD 문턱(시험에서 맞는 곳과 다른 소리의 점수가 겹쳐 고정 바닥 0.55와 순위로 둠).

2026-11-12 주파수 대역 짚기 설계를 Codex에게 물었다(Grok은 답 없음). 반영한 것: 고친 대역을 그대로 더하지 말고 원래와의 차이만 대역으로 걸러 더할 것(아무것도 안 고치면 그대로, 대역 밖에 생긴 소리 차단), EQ 듣기는 경계에서 6dB 줄어드니 필터를 경계 바깥에 둘 것, 둘 다 있거나 둘 다 없는 대역. 구현 뒤 Codex와 DeepSeek가 코드를 리뷰했다. 고친 것: 대역만 남긴 파일이 24비트 정수로 저장되어 ±1을 넘는 대역이 잘리던 문제(Codex. 이제 32비트 실수), 곡 끝을 넘는 꼬리가 대역을 거치지 않던 문제(Codex, DeepSeek), 대역을 듣는 중에 새 네모를 그리면 듣기가 꺼지던 문제(Codex), marks.json을 다시 읽은 뒤 대역 듣기가 옛 대역에 남던 문제(Codex). 사실이 아니었던 것: 짚은 뒤 네모가 남는다(DeepSeek. 선택을 비우면 네모도 지워지고 테스트가 확인한다). 의도한 동작: 대역을 듣는 중 다른 표시를 열면 그 표시의 대역으로 넘어간다(DeepSeek). 설계에서 반영하지 않은 것: 정확한 대역 듣기용 오프라인 렌더(EQ 듣기는 확인용으로 충분하다고 봄), 부분적으로 걸친 띠에 가중치(비슷한 곳 찾기는 띠 중심으로 안팎을 나눔).

2026-11-12 처리 카드 설계를 Codex, Grok, GLM에게 물었다. 셋이 같은 점: 고정음 카드는 길게 끄는 노래 음을 잡으니 기본 끔·얕게·개수 제한, 쇳소리는 주변 평균 아래로 깎지 말고 얕게·시간 평활, 짧은 구간의 afftdn은 목소리를 잡음으로 보니 약하게, 렌더 중엔 이전 소리를 유지하고 실패해도 남길 것, 같은 표시의 카드 소리는 슬롯 고정, 자동 전환은 그 자리를 듣고 있을 때만. 반영: 위 수치, 카드 소리 id 고정(고른 것도 따라감), ±2초 문맥 처리 후 자르기(GLM), 양끝 50ms 페이드(Codex, Grok), 카드를 다 끄면 지우기(Codex, Grok), 카드별 시작 세기. 갈린 것: 대역이 있을 때 클릭 수리도 대역 안으로 제한할지(Grok은 대역 밖 클릭이 남는다고 반대) → 사용자가 그린 네모를 따른다. 반영하지 않은 것: 렌더마다 판(rev) 번호(GLM, Grok. 앱이 한 번에 하나만 돌리고 끝난 뒤 최신 카드로 다시 만들어서 늦은 결과가 이길 수 없음), afftdn 잡음 견본 고정(Codex. 다음에), 쇳소리를 넓은 대역 다이내믹 EQ로(Codex, Grok. 지금 방식으로 시험에서 멜로디 변화가 없었다). 구현 뒤 코드 리뷰(DeepSeek, Codex. Codex는 도중에 사용량 한도로 멈췄지만 재현한 것까지 받음). 고친 것: 좌우 반대 위상 소리에서 바탕 잡음 카드의 지연을 못 맞추던 문제(Codex. 이제 큰 채널로 잰다), 카드 소리를 만드는 중 프로젝트를 바꾸면 만들기가 영영 멈추던 문제(Codex), AI 초안 두 개를 동시에 만들면 임시 파일이 겹치던 문제(Codex), 자동 전환이 다른 표시로 옮긴 뒤 늦게 걸리던 문제(DeepSeek). 사실이 아니었던 것: 지연 부호가 반대(DeepSeek. 실제 정렬 시험 통과), 대기 중인 표시가 하나만 다시 만들어진다(DeepSeek. 끝날 때마다 하나씩 꺼내 모두 돈다). 시험 결과 ffmpeg adeclick은 40ms 칙을 줄이지 못해, 비슷한 곳 찾기와 같은 "양옆보다 솟은 것" 방식으로 바꿨다.

2026-11-13 악기별 소리. 사용자가 "받은 음원을 midi처럼 악기나 멜로디별로 추출해서 보여주고 편집하게는 못해?"라고 물었고, 1단계(악기 줄, 듣기, 한 악기에서 고치기)를 하기로 했다. 설계를 DeepSeek, Qwen, Antigravity, Grok에게 물었다(GLM은 세 번 실패, Codex는 사용량 한도).
- 같은 점
  - 처음 시험은 `two`(보컬·반주, 10크레딧). 분리가 깨끗하고 핵심인 "보컬에서만 고치기"를 시험하기에 충분하다.
  - 두 테이크는 평균하지 않는다(빗). 원곡에 더 맞는 것 하나를 자동으로 고른다.
  - 스템은 생성된 것이라 빼기(원곡 − 스템)는 잔상이 남는다. 쉬운 말로 미리 알린다.
  - 치찰음은 보컬에만. 드럼 스템에 클릭 카드는 위험하다.
- 갈린 것과 정한 것
  - 고치는 법: 처음 안(`원곡 + 고친 스템 − 스템`)을 Antigravity와 Grok이 반대했다. 3kHz 위에서 위상이 다르면 빗을 만들거나 키운다. 스템의 칸별 이득을 원곡에 옮기는 방식(`guided`)으로 바꿨다. 실제 스템에서 3kHz 위 상관이 0.3~0.4로 재어져 맞았다.
  - 맞는지 판단: DeepSeek, Qwen은 파형 투영과 상관, Grok은 크기 흐름(`mag_r`). 파형은 위상이 다르면 맞는 스템도 떨어뜨려서 `mag_r`로 했다.
  - 맞지 않는 자리: Qwen은 곡 전체로 바꿔 경고, DeepSeek은 사용자에게 고르게, Grok은 거절. 하이햇을 지키려고 고른 것이라 몰래 곡 전체로 바꾸지 않고 거절했다(0.6 아래, 스템에만 있는 소리). 0.6~0.8은 경고.
  - 악기 줄: Qwen과 Antigravity는 줄 없이 고르는 칸만, DeepSeek은 듣기 줄 먼저. 사용자가 "보여주고"를 원해서 줄을 넣었다.
  - 스템에서 쓸 카드: 바탕 잡음은 Qwen 찬성, Antigravity와 Grok 반대(모음을 끌어내림). 클릭·칙, 치찰음, 쉬머만 쓴다.
  - 크기 맞춤: DeepSeek과 Antigravity는 짧은 EQ 필터, Qwen과 Grok은 한 숫자. 한 숫자로 했다.
- 실제 곡에서 처음 안 것(설계에 없던 것): 스템의 몇 구간이 47ms 늦다. Grok은 "움직이는 지연은 다른 연주"라며 구간 맞춤을 말렸지만, 재 보니 그 구간도 옮기면 상관 0.9였다. 그래서 구간마다 맞춘다.

구현 뒤 코드 리뷰(DeepSeek, Qwen. GLM은 실패).
- 고친 것
  - 맞는 블록이 몇 개뿐인데 스템 전체를 그만큼 옮기던 것. 블록의 10%(최소 3개)가 넘어야 옮긴다(DeepSeek).
  - 없는 악기가 `fix: true`로 적히던 것(DeepSeek).
  - "그 대역에서 원곡이 크다"의 기준이 샘플 중앙값이라 너무 너그럽던 것. 주변 프레임 에너지의 중앙값으로(Qwen).
  - 크로스페이드는 무게 합이 1이지만, 변화가 가까이 붙을 때를 위해 무게 합으로 나눈다(DeepSeek, Qwen이 짚은 곳. 지금 조건에서는 일어나지 않는다).
- 사실이 아니었던 것: 크로스페이드가 이음매를 키운다(무게 합 1), 지연 부호가 반대다(시험이 300샘플로 확인), 깎기 상한이 12dB를 넘는다(W ≤ 1이라 원곡 이득은 0.25 위), 짧은 표시는 겹침을 못 잰다(앞뒤 0.05초를 붙여 늘 0.1초 넘음), 피크 그리기의 샘플레이트(같은 PCM에서 만든 값), 미끄러지기 단계(5ms가 맞음), 렌더에서 원곡 조각을 안 쓴다(가장자리 페이드에 씀).

2026-11-15 사용성 손질(사용자: "만 듣기가 그 악기만 켜는 것 같다", "짚은 곳이 뭐가 뭔지 구분이 안 된다", "느리게 재생", "스템 끄기를 파형 왼쪽에서", "구간을 잡으면 몇 초부터 몇 초인지 위에", "반복·짚기 버튼이 안 보인다", "한글 어투가 별로"). 계획을 DeepSeek, Qwen, Grok에게 검토받았다.
- 둘 다: 솔로는 DAW처럼 겹쳐 켜기, 거터가 S/M의 자리. 22pt 줄은 누르기 어렵다 → 26pt. 마커를 유형 색으로(반영)
- DeepSeek: "뺀 소리 → 제거된 소리"는 지운 소리처럼 읽힌다 → "차이 듣기". "무시"는 차갑다 → "제외". 세기·강도 두 말 → "강도"로 통일. "구간"만으론 모호 → 위 표시에 "구간"/"마커 N"으로 구분. 핀을 누르면 목록이 따라가게, 비교 듣기를 수정 위로, 0.25×와 키보드 속도 조절(`[` `]`), ⌥-클릭 단독 솔로(모두 반영). 단축키 글자가 주 버튼에서 꺼진 것처럼 보인다는 지적은 흰 테두리로 두었다
- Qwen: "스펙트럼"은 개념이고 화면은 "스펙트로그램"(반영). 거터 96pt 제안은 일본어·영어 악기 이름이 들어가지 않아 132pt로 두었다. 오른쪽에 스템 목록을 남기자는 의견은 같은 버튼이 두 곳에 있으면 오히려 헷갈려서 안내만 남겼다
- Grok: 솔로와 뮤트가 서로를 지우면 버튼이 "이 악기를 켠다"처럼 동작한다 → DAW처럼 따로(반영). 마커 유형 "기타"가 기타 스템과 같은 글자 → "그 외"(반영). 960pt 창에서 위 막대가 넘친다 → 좁으면 접히게, 스템 상태 글은 위 막대 대신 거터의 "솔로·뮤트 해제"로(반영). "선택"이 구간 선택과 겹친다며 "채택"을, 슬라이더는 "세기"를 권했지만, 사용자가 고른 용어(선택, 강도)를 지켰다. "차이 듣기" 대신 "뺀 소리"를 남기자는 의견은 DeepSeek과 갈려서 DAW의 델타 듣기에 가까운 "차이 듣기"로 두었다
- 2026-11-15 두 번째(미완의 궤도 작업 뒤 사용자 의견: S·M 뜻, 마커 안 요소, "AI에 수정 요청", 숫자 키, 손글씨 메모). Grok: 쉬운 말("이것만·끄기", "담아 두기")을 권했지만 사용자가 고른 작업툴 용어를 지켰다. 커밋 리뷰(DeepSeek, Qwen, agy; GLM은 응답 오류로 실패): 구간 반복 중 위 막대와 눈금자 꼬리표가 다른 범위를 보일 수 있다 → 위 막대도 실제 반복 범위(DeepSeek, 반영). 스템 소리를 아직 못 읽었을 때 솔로·뮤트가 말없이 무시된다 → 알림(DeepSeek, 반영). 스템을 다 읽어도 흐린 버튼이 그대로 → `loadedStems`가 바뀌면 다시 그림(agy, 반영). 같은 설정을 "이펙트로 열기"로 다시 열면 직접 수정으로 안 넘어간다(agy, 반영). 스템이 많으면 "수정 대상" 전환이 패널을 넘친다 → 메뉴로(agy, 반영). 9개를 넘은 수정본 줄에 "0 키로 재생"(agy, 반영). 안내 문장을 버튼 위로(Qwen, 반영). 받지 않은 것: 느린 재생의 지연 보정은 DeepSeek(출력 지연에 속도를 곱하지 말 것)과 Qwen(속도로 나눌 것)이 서로 반대로 말했다. 출력 지연 동안 흘러간 원본 프레임은 지연×속도라서 그대로 둔다. 스템 열 이름이 겹친다·버튼 판정이 옆 줄을 먹는다(Qwen)는 화면과 계산으로 확인해 보니 아니었다. 오른쪽 패널을 누르거나 메모를 쓴 뒤에는 타임라인을 다시 눌러야 단축키가 먹을 수 있다(agy)는 그때 확인하지 못했고, 2026-11-16에 사실로 보고 고쳤다(아래)
- 코드 검토(DeepSeek): 느린 재생 때 시간 늘이기 장치 자체의 지연을 빼지 않아 멈춘 위치가 들은 곳보다 앞선다(반영: `timePitch.latency`를 더함). 스템 소리를 못 읽으면 ♪도 안 눌린다(반영). 재생 중 속도를 바꾸면 위치가 잠깐 튀는 것, 핀이 맨 왼쪽에서 반쯤 잘리는 것은 그대로 두었다

2026-11-15 「미완의 궤도」 첫 음원 발매 준비. Claude가 MCP로 작업했고, 최종본은 앱 밖 `exports/미완의-궤도-2026-11-15/`(git 제외)에서 만들었다(README에 과정). 쓰면서 나온 것(아직 반영 안 함):
- 솔로·뮤트 중에는 기본 소리가 0이라 어떤 수정본을 골라도 똑같이 들린다. 사용자가 "그대로 들린다"를 세 번 말한 원인이었다. → 2026-11-16 반영: 수정본으로 가면 솔로·뮤트를 푼다(위 "스템 줄")
- 수정본 키 9개가 계속 모자라 거절된 묶음을 지워야 했다. → 2026-11-16 반영: 보관과 번호 넘기기, 키 없는 수정본도 줄을 눌러 듣기. → 2026-11-23: 번호가 마커마다 1부터라 넘기기는 없어졌다(위 Candidate `number`)
- 마커 없는 수정본(곡 전체 처리)은 "선택"이 없다. 곡 전체 부드럽게, 음량 같은 마지막 처리를 고른 채로 둘 곳이 없다. → 2026-11-16 반영: 완성본의 곡 전체 처리와 음량(위 "완성본"). 템포 지도는 아직
- 스템을 원곡에서 빼도 결함이 남는다(합과 원곡의 차이 −0.8dB). 칙은 원곡에 시간 창 대역 이득으로 고쳤다. 스템은 결함 위치 찾기에만 쓴다
- 끝 처리: 12갈래 보컬 스템에 같은 음의 기타가 섞여 있어서, 목소리만 남기는 끝은 다 실패했다.
  - 띠딩: 기타 어택이 만든 30ms 음 튐
  - 뚜두둥: 이어 붙인 뒤 원래 꼬리로 돌아가는 순간 기타 지속음이 다시 들어옴
  - 합성 꼬리: "이질적"
  - 결국 2026-11-10 stem_end 방식(보컬 + HPSS 화음 반주 2.4초 페이드)의 끝을 썼다
- 멜로디 확인이 "원곡에 있던 잡음(띠딩, 들어오던 베이스)을 지운 곳"도 음이 바뀌었다고 표시했다. → 2026-11-16 반영: `removed`로 따로(위 Candidate `melody`)
- 이음새 문제는 15ms 피치 추적, 5ms 대역 크기, 스펙트럼 변화량(원곡 대비)으로 들려주기 전에 잡을 수 있었다. → 2026-11-16 반영: `add_candidate` 결과의 `seams`(위 Candidate)

## 다음 단계 (v0 이후, 순서대로)

1. 처리 체인: 카드로 들어갔다(위). 2026-11-21 스펙트럼 수리(기준만큼 줄이기, 다른 반복, 배음 제한, 움직이는 고정음 노치와 고정음 찾기)가 들어갔다. 남은 것: 반복에서 소리를 옮겨 오기(지금은 기준으로만 쓴다), 스템 기반 끝 처리(stem_end 방식부터, 목소리만 남기지 않기), 템포 흔들림 줄이기
2. 테이크 비교: 같은 가사 줄을 테이크끼리 나란히, 구간을 골라 잇기
3. 내보내기: 2026-11-16에 완성본(고른 수정본 → 곡 전체 처리 → −14 LUFS, WAV와 TXT·LRC·TTML 가사, 만든 과정)이, 2026-11-22에 코덱 미리듣기가 들어갔다. 남은 것:
   - 코덱 미리듣기의 AAC 128 선택지(Spotify 웹 무료, 멜론의 한 단계, Codex), 넘침이 실제로 나오면 −2 dBTP 천장 하나(Codex)
   - 엔진이 쓰는 24비트 WAV의 형식 태그가 0xFFFE(WAVE_FORMAT_EXTENSIBLE)다. Spotify의 직접 납품 안내는 0x0001이라, 배급사가 받는지 확인할 것(Codex)
   - 템포 지도(가사 시각도 함께 옮겨야 한다)
   - 3000px 커버
   - 신청서 값
   - 끝 처리 도구(stem_end 방식)
4. Suno 연동(a): 생성, 스템, 다운로드. 크레딧이 드는 호출은 매번 확인
   - 2026-11-25 비트부터의 1단계가 들어갔다(위 "비트부터"). 남은 것은 거기의 "다음 단계"

5. 아이클라우드와 아이폰 앱(밖에서 듣고 짚고 고르기, 고치는 처리는 맥에서): 설계만 정했다(아래 검토 기록 2026-11-14 다국어·아이클라우드)
6. 온보딩: 화면과 흐름이 거의 정해진 뒤

## 지키는 것

- suno.com 웹을 자동화하지 않는다. 공식 MCP와 API만 쓴다.
- 원래 곡 폴더는 읽기만 한다. 작업은 프로젝트 폴더의 사본으로 한다.

2026-11-13 사용자 의견 세 가지("초보자가 보기에 뭐가 뭔지 모르겠음", 가사가 정확한 자리에 있었으면, "프로그램이 전체적으로 너무 칙칙함")로 화면을 다시 짰다. Antigravity, Grok, GLM, Qwen에게 물었다(Codex는 사용량 한도로 11월 16일까지 못 씀). 넷이 같은 점: 주파수 그림은 기본으로 숨김, 오른쪽 상세를 한 번에 다 보여 주지 말 것, "듣는 소리" 버튼을 `원본 | 고친 소리` 분할 버튼으로, 무지개 색 주파수 그림 금지, 버튼과 바탕엔 색을 넣지 말 것, 가사 줄은 첫 단어가 불리는 시각에서 시작. 셋 이상: 파형에 색(Antigravity, Grok, GLM. Qwen은 원본 회색), 구간 표시(Antigravity, Grok, GLM은 이름표와 선, Qwen은 글자만), 줄 글자를 부르는 구간 안에 자르기(Grok, GLM, Qwen. Antigravity는 다음 줄 전 빈 곳까지 늘리기). 반영: 위 화면 설명 전부, 고치기 두 길을 한 번에 하나만(Antigravity의 탭 안), 이름("AI에게 부탁", "카드로 고치기"는 GLM, "같은 소리 찾기"는 Qwen과 GLM, "얼마나"는 Grok), 제안은 열린 표시 것만 회색 마름모로(Grok, GLM), 고친 소리가 처음 생길 때 말풍선(Grok, GLM). 갈린 것: 핀 색을 종류별로(Qwen, Antigravity) 아니면 빨강 하나에 종류는 점으로(Grok, GLM) → 점. 주파수 그림 색은 회색(Qwen), 은색·모래(Grok), 황토(Antigravity), 파랑(GLM) → 파형과 같은 파랑. 짚기 이름 바꾸기(Qwen "문제 표시", Antigravity "이상한 곳 짚기") 대 그대로(Grok, GLM) → 그대로 두고 말풍선으로 알려 준다. 반영하지 않은 것: 바탕을 따뜻한 미색으로(Antigravity. 크림 바탕은 디자인 기준의 금지 목록), 구간마다 다른 색 띠(Antigravity, Grok. 빨강 핀, 파랑 파형과 부딪힘), 들어 보기를 고친 소리가 생길 때만(GLM. 원본 줄이 반복 듣기 진입점이라 둠).
가사 시각: 이 곡은 Whisper 단어 시각을 쓰고 있었는데 실제보다 0.2~1.3초 일렀다(첫 소절 「잘」 0.76초 → 실제 1.31초). Suno 정렬(무료)로 바꿨다. 곡 ID는 길이(246.36초)와 좋아요로 맞췄다.
구현 뒤 DeepSeek가 코드를 리뷰했다(GLM은 실행 오류로 답 없음). 고친 것: 다른 프로젝트를 열 때 이전 프로젝트의 짚은 곳이 메모리에 남은 채 새 가사로 기준 단어를 다시 계산해 새 프로젝트의 marks.json에 저장될 수 있던 문제(Claude가 먼저 찾음, DeepSeek도 같은 줄을 지적. 회귀 테스트), 구간 첫 줄이 화면 왼쪽 밖이면 구간 이름이 안 보이던 것(이제 왼쪽 끝에 붙어 있음), 같은 소리 찾기를 한 번 찾으면 다시 접을 수 없던 것, 말풍선이 타임라인 아래에 가릴 수 있던 것(창 전체 위에 그림), 마우스 추적 영역을 모두 지우던 것, 줄 사이 단어가 겹치면 밑줄이 빠지던 것. 사실이 아니거나 의도한 것: 가사 오프셋을 움직일 때마다 marks.json을 쓴다(0.25초 묶음 저장), 단어 사이 빈 곳을 누르면 앞 단어로 간다(그 글자가 다음 단어 앞까지 그려짐), 카드 탭으로 강제 전환(사용자가 카드를 바꿀 때만), 스펙트럼 색표 경계값.

2026-11-13 곡 전체 점검. 사용자가 "AI 곡 특유의 (보편적)문제들을 해결해줄 수 있는 툴들도 제공해?"라고 물었다. 설계를 DeepSeek, Qwen, GLM, Antigravity, Grok에게 물었다(Codex는 사용량 한도).
- 다섯이 같은 점
  - 찾은 것은 제안만. 받아야 표시가 되고 처리는 후보로만.
  - 곡 전체 EQ, 고역 깎기, 리미터, 음량 맞추기는 하지 않는다.
  - 견본 없는 클릭 찾기는 뺀다(스네어가 다 걸림).
  - 곡을 그 곡 자신과 견준다. 구간 크기는 같은 종류 구간끼리만.
  - 낮은 소리 좌우는 소리 크기 문턱과 함께 본다. 고음 막힘은 알리기만.
- 갈린 것
  - 2~4kHz 공진: GLM, Antigravity 찬성, DeepSeek 반대, Qwen 애매 → GLM의 엄격한 기준(곡 전체에서 10초 구간 90% 넘게 서 있는 것)만 넣었다. 시험 곡 0곳, 섞어 넣은 울림은 찾았다.
  - 소리 잘림: DeepSeek, Qwen 찬성, GLM, Antigravity는 Suno 리미터 때문에 반대 → ±0.999가 4샘플 넘게 이어지는 것만, 20곳 넘으면 메모 하나.
  - 곡 끝: DeepSeek, Antigravity 찬성, Qwen은 미루기 → 넣었다.
  - 쉬머: 넷은 넣자고 했지만 방식(곡 메모, 구간, 곡 전체 처리)이 갈렸다 → Grok이 이 곡에서 잰 결과(조건이 프레임의 99.8%에서 맞음)를 보고 넣지 않았다.
  - 치찰음: Grok의 절대 크기 조건을 더했다. 그 결과 이 곡은 0곳.
  - 고음 막힘 처리: Qwen은 +3dB 선반 → 알리기만.
- 반영하지 않은 것: 같은 후렴 두 번을 맞대어 다른 곳 찾기(GLM. 다음에), 구간 안 소리 크기 계단(Grok, GLM), 낮은 소리 좌우를 고치는 카드와 끝 페이드(다음 끝 처리 도구에서).

구현 뒤 코드 리뷰(DeepSeek, Qwen).
- 고친 것
  - 가사 오프셋이 음수면 구간 크기가 곡 끝을 재던 것(DeepSeek).
  - 같은 구간에서 찾은 두 울림이 같은 id를 받아, 하나만 빼도 둘 다 사라지던 것(DeepSeek).
  - 치찰음의 모음 창이 다음 음절까지 들어가던 것(Qwen).
- 사실이 아니었던 것
  - 치찰음 카드의 시간 창이 21ms 이르다(DeepSeek). STFT 앞 덧댐을 빼고 읽었다. 클릭 카드와 같은 식이다.
  - 표준 출력과 오류를 한 파이프로 읽으면 멈춘다(Qwen). 끝까지 읽은 뒤 기다리는 순서라 멈추지 않는다.
  - 쓰는 중인 checkup.json을 읽는다(Qwen). 엔진은 임시 파일에 쓴 뒤 이름을 바꾼다.
  - 다시 점검하면 뺀 것이 돌아온다(DeepSeek). 같은 소리면 같은 시각과 id가 나온다.
- 곡 전체 도구에 대한 지적(DeepSeek, Qwen: 누를 때마다 표시가 늘어남, 뺄 수 없음)은 그 도구를 빼서 없어졌다.

2026-11-14 음표(멜로디 보기). 사용자가 "멜로디 보기 해줘. 그리고 드럼, 피아노, 기타 뭐 이런거 다 따로 볼 수 있게는 못해?"라고 했다. 12갈래 스템(50크레딧)은 사용자가 고르고 나눴다. Suno MIDI(`audio-midi`)는 Pro 요금제에서 `plan_required`로 거절됐고, 사용자가 Premier로 올린 뒤 스템을 무료로 옮길 수 있었다. 그래서 두 출처를 다 쓴다(위 "음표"). 보기만 하는 단계라 설계는 따로 묻지 않고 구현 뒤 DeepSeek, Qwen에게 코드 리뷰를 받았다.
- 고친 것
  - YIN 프레임의 분석 창이 프레임 시각보다 (가장 긴 주기)/2만큼 일렀다(보컬 7ms, 베이스 17ms). 창 가운데가 프레임 시각에 오게 덧댔다(DeepSeek. DeepSeek은 늦다고 했지만 실제로는 이르다).
  - 트랙이 끝날 때까지 꺼지지 않은 음이 빠졌다. 트랙 끝까지 이어 붙인다(DeepSeek).
  - 보이던 악기의 음표가 사라지면 음표 줄이 숨은 채 남았다. 보컬(없으면 첫 악기)로 돌아간다. 사용자가 숨긴 줄은 그대로 숨긴다(DeepSeek).
  - 창이 낮으면 음표 줄이 소리 줄을 덮을 수 있었다. 음표 줄이 줄어들어 소리 줄은 60pt를 지킨다(DeepSeek).
  - MIDI가 있어도 베이스 스템을 읽고, 보컬은 음 나누기까지 다시 하던 것(DeepSeek). 보컬 곡선만 잰다.
- 사실이 아니었던 것: 조각(`pieces`)의 시작과 끝이 Suno 스템의 시간이라 시간 옮기기가 잘못됐다(Qwen). `apply_map`은 그 구간을 원곡 시간으로 채우고, 실제 곡에서 옮긴 쪽이 다른 구간과 맞았다(위 "음표"의 시간). YIN 차이 함수와 정규화가 틀렸다는 의심(둘 다 다시 따라가 보고 맞다고 함).
- 실제 12갈래를 가져오며 찾은 것(리뷰 밖): 작은 악기의 크기 맞춤이 지나쳤고(±6dB로 제한), 베이스가 되풀이에 걸렸고(옮기기 여유 0.15), 조각 경계가 조용한 블록 하나에 끌려갔다(누적으로 정함). 위 "악기별 소리"에 적었다.
- 하지 않은 것: 같은 음이 겹칠 때 꺼짐을 먼저 켠 음에 붙인다(FIFO). Qwen은 나중 음(LIFO)을 권했지만 정해진 규칙이 없고, 보컬과 베이스에서는 겹치지 않는다. 조각 경계에 걸친 음의 끝이 어긋날 수 있다(DeepSeek). 47ms 안이다.

2026-11-14 음 짚기. 사용자가 다음 할 일 중 "음표를 눌러 바로 짚기"를 골랐다. 처음 말한 안은 음의 높이 대역(`fmin`/`fmax`)까지 넣는 것이었는데, 대역을 넣으면 그 대역 밖은 고치지 않는다. 음의 거칠음, 지글거림은 대개 배음에 있어서 기음 대역만 고치면 놓친다. 그래서 대역은 넣지 않고 음(`pitch`, `pitch_part`)과 악기(`stem`)만 남긴다. 구현 뒤 DeepSeek, Qwen에게 코드 리뷰를 받았다.
- 고친 것
  - Suno MIDI의 음이 곡 끝을 넘으면 시작이 끝보다 큰 구간을 만들어 앱이 멈출 수 있었다. 곡 안으로 자른다(DeepSeek).
  - 고른 음이 `melody.json`이 바뀐 뒤에도 남아, 이제 없는 음으로 짚을 수 있었다. 다시 읽을 때 그 음이 없으면 푼다(DeepSeek, Qwen).
  - AI에게 주는 설명에 구간의 정확한 여유(앞 10ms, 뒤 40ms)와 `stem`이 고칠 수 있는 악기에서만 붙는다는 것을 적었다(DeepSeek, Qwen).
  - 리뷰 전에 직접 찾은 것: 세 번 누르면 두 번 짚혔고, 이미 짚은 음을 다시 짚을 수 있었다. 두 번 누를 때만 짚고, 짚은 음을 누르면 그 짚은 곳이 열린다.
- 사실이 아니었던 것: 음표를 누른 뒤 `dragStart`가 남아 손을 뗄 때 고른 구간이 풀린다(DeepSeek). `mouseUp`이 늘 비운다. 두 번 누르기가 느린 한 번 누르기 두 번으로 잡히면 짚힌다(Qwen). 그때 `clickCount`는 1이다.
- 하지 않은 것: 음표 주변 누르는 여유(DeepSeek은 넓히자, Qwen은 이웃 음을 잘못 잡는다고 함. 지금처럼 가로 2pt, 줄이 6pt보다 낮을 때만 세로로 둔다). MIDI 번호 0~127 검사(Qwen. `melody.json`은 엔진이 MIDI에서 쓴다). `schema_version` 올리기(Qwen. 새 칸은 모두 없어도 된다).

2026-11-14 음정 점검. 다음 할 일로 "음이 어긋난 곳 찾기"를 하기 전에 시험 곡 보컬을 먼저 쟀다. 음이 대체로 정확해서(절반이 6센트 안) 고치는 처리보다 들어 볼 곳을 찾는 점검부터 넣었다. 음정을 바꾸는 처리는 사용자가 듣고 어긋나게 들린다고 하면 만든다.
- 구현 뒤 DeepSeek, Qwen 리뷰. 고친 것: 잴 음이 하나도 없어도 "찾지 못했어요"로 보이던 것(이제 "재지 않음". 둘 다), 곡 끝을 넘는 음의 구간(DeepSeek), 곡 전체 조율을 뺀 것을 설명에 적기(Qwen), `hop`이 0 이하인 파일(DeepSeek).
- 사실이 아니었던 것: 음과 곡선의 시간이 가사 오프셋만큼 어긋난다(DeepSeek. 둘 다 곡 시간이다). 시험의 떨림이 문턱 근처라 불안하다(Qwen. ±80센트 떨림의 사분위 폭은 113센트).
- 하지 않은 것: 어긋난 음이 절반을 넘으면 중앙값이 그쪽으로 간다(DeepSeek). 그때는 그게 그 곡의 조율이라고 본다. ±30센트 안팎의 떨림은 사분위 폭이 45센트 안이라 머문 음으로 친다(DeepSeek). 가운데가 어긋났으면 어긋나게 들린다고 본다. 크게 어긋난 것부터 5곳(DeepSeek은 작은 것도 중요하다고 함).

2026-11-14 다국어·아이클라우드 설계. 사용자가 온보딩, 다국어(한국어, 영어, 중국어, 일본어), 아이클라우드로 밖에서도 작업하는 모바일 앱을 원했다(Apple 개발자 계정 있음). 다국어부터 하기로 하고 DeepSeek, Qwen, Grok에게 물었다(Antigravity는 시간 초과).
- 셋이 같은 것: 다국어 먼저, 아이클라우드는 나중이 맞다. Python 엔진이 아이클라우드 폴더를 직접 읽고 쓰면 안 된다(내려받지 않은 자리표 파일, 내보내기, 조율 없는 rename). 엔진은 지금처럼 로컬 폴더에서 일하고, 맥 앱 안의 작은 동기화 층이 작은 JSON만 아이클라우드로 옮긴다. WAV(원곡, 스템, 고친 소리)와 `.cache/`, `session.json`은 동기화하지 않는다. 아이폰에는 엔진이 만든 작은 AAC 사본만, 스템과 고친 소리는 필요할 때 받는다.
- 짚은 곳: 맥과 아이폰이 둘 다 쓰게 되므로 `marks/<id>.json`처럼 하나씩 파일로(DeepSeek, Qwen). 지운 것은 `deleted`와 시각으로 남긴다. "아니에요"로 뺀 결과(`app.json`)도 같은 방식(DeepSeek). 지금 짚은 곳은 이미 임의 id와 `updated`가 있다.
- 갈린 것: 파일 구조를 지금 바꾸자(DeepSeek) 대 다국어를 먼저 끝내고 바꾸자(Qwen) → 다국어 먼저. 아이클라우드 작업을 시작할 때 바꾼다.
- 다국어에서 받아들인 것: 한국어 조사는 변수 뒤에 두지 않기(DeepSeek, Qwen), 엔진 결과는 키와 인자로(셋 다), 인용 부호는 번역 안에(DeepSeek: 「」, “”), 번역 확인 테스트는 카탈로그 파일을 직접 읽기(DeepSeek), 원본 `.xcstrings`는 앱에 넣지 않고 컴파일한 것만, `xcstringstool`이 없으면 분명히 실패. 받지 않은 것: `xcstringstool` 대신 직접 변환기(Qwen. 지금 Xcode 27에서 동작을 확인했고 복수형까지 처리한다), 한국어 문장은 엔진만 만들기(DeepSeek. 조사를 피한 문장이면 앱이 모든 언어를 같은 길로 만드는 편이 단순하다), 영어 메모에 시스템 글꼴(DeepSeek. 손글씨는 메모 한 곳이라 영어도 Gaegu).
- 구현 뒤 리뷰: 번역은 Grok(일본어, 영어)과 Qwen(중국어), 코드는 DeepSeek. 반영한 것: 영어에서 뜻이 틀린 문장(악기가 "line up"이 아니라 "match", 고음이 "멈춘다"가 아니라 "막혔다" 등), 같은 것을 다른 말로 부르던 곳(일본어 候補 → 修正版, 들을 자리 → 키), 일본어의 동사 없는 문장과 ㅅ·ㅈ·ㅊ에서 빠진 ジャ行, 일본어 음정 ピッチ, 중국어 숫자와 단위 사이 띄어쓰기, 原曲 → 原版, 削波는 触顶(Grok, Qwen). 상태줄 하나가 번역되지 않던 것(엔진 출력을 찾는 글을 건너뛰다 그 줄까지 건너뜀), 엔진의 스템 오류 두 개, 조사를 짐작하던 `%@(으)로 골랐어요`(DeepSeek).
- 사실이 아니었던 것: `touch`가 한국어 파일을 비운다(DeepSeek. touch는 내용을 지우지 않는다. 다만 빈 파일이 파싱 경고를 내서 주석 한 줄을 넣는다), 번호 붙은 구간이 번역되지 않는다(`%lld절` 키가 있다), 앱과 엔진의 기본 언어가 다르다(앱은 늘 자기가 가진 언어 하나를 넘긴다).
- 하지 않은 것: 主歌 → 节(Qwen. 원래 태그가 [Verse]라 主歌가 맞다), 暂停 → 停止(Qwen. 버튼은 멈춘 자리를 기억하는 일시정지다), 번역 검사 실패 시 빌드 중단(DeepSeek. 경고로 두고 `LocalizationTests`가 실패한다).
- packet-review 수집기가 번역 파일에서 문장 두 개(`%@의 카드를 열었어요…`, `Suno가 나눈 %@ 소리만…`)를 거절해 그 둘은 리뷰에서 빠졌다.

2026-11-16 보강 1단계. 무엇을 보강할지 일곱 곳(Codex, Grok, Antigravity, Devin, GLM, DeepSeek, Qwen)에 물었고, 모두 11-15 작업에서 겪은 것부터 고치자고 했다. 사용자가 고른 것: 솔로·뮤트 중 수정본으로 가면 자동으로 모두 듣기, 9칸 문제는 보관과 키 없는 수정본 듣기. 넣은 것: Candidate `slot`(2026-11-23에 마커별 `number`로 바뀜)·`melody.removed`·`seams`, 재생 엔진의 예비 슬롯, 스템 줄과 비교 듣기의 설명. 메모를 쓴 뒤 단축키가 메모 칸으로 들어가던 것(11-15 agy가 말했고 확인하지 못했던 것)도 고쳤다: 글자 칸이 아닌 곳을 누르면(왼쪽·오른쪽 클릭) 타임라인이 키를 다시 받는다(`FocusTests`가 실제 창에서 확인).
- 구현 뒤 코드 리뷰(DeepSeek, Qwen, Codex). 고친 것
  - 예비 슬롯 소리를 읽지 못하면 그 줄이 계속 "읽는 중"으로 남았다(직접 찾음, DeepSeek과 Codex도 지적).
  - 키 없는 A를 눌러 읽는 동안 다른 수정본으로 바꾸거나 멈춰도, A가 다 읽히면 A로 바뀌고 다시 재생됐다(Codex). 이제 다른 선택, 재생, 멈춤이 기다리던 것을 취소한다.
  - 차이 듣기 중에 솔로·뮤트를 켜면 원본 전체가 계속 들렸다(Codex). 렌더러가 페이드가 끝난 뒤에도 직전 탭이 차이 탭이면 스템을 섞지 않았다. 원래 있던 문제인데 이번 자동 전환으로 닿게 됐다(회귀 테스트).
  - 키 없는 수정본 사이를 오가거나 번호를 받을 때 차이 듣기가 풀렸다(Codex).
  - 마커 없는 수정본이 번호를 받으면 원본으로 돌아갔다(Codex). 이제 듣던 수정본을 따라간다.
  - 멜로디 확인의 두 가지(위 `removed`, Codex).
  - `removed` 구간이 `similarity`를 낮춰 AI가 헷갈릴 수 있었다(DeepSeek).
  - 리뷰 밖에서 직접 본 것: 위 막대의 수정본 쪽이 보관한 수정본을 가리키던 것, 강도 전환(`약하게 | 보통 | 세게`)이 좁은 패널에서 "약…"으로 잘리던 것(원래 있던 문제. 숫자 키 표시가 들어가지 않으면 글자만).
- 사실이 아니었던 것
  - 엔진이 `app.json`과 `marks.json`을 프로젝트를 열 때 한 번만 읽는다(DeepSeek, Qwen). 둘 다 읽을 때마다 파일을 읽는 속성이다. 슬롯 배정은 잠금 안에서 다시 읽은 목록으로 한다. Codex가 동시에 여덟 개 등록과 `app.json` 133번 교체로 확인했다.
  - `seam_check`의 덧대기가 2차원 배열을 잘못 민다(Qwen). 그 배열은 1차원이다.
  - 같은 수정본이 다시 만들어질 때 예비 슬롯이 엉뚱한 소리를 튼다(DeepSeek). 늦게 끝난 읽기는 경로가 다르면 버린다.
  - 음이 옮겨지면서 조용해진 것이 `removed`로 빠진다(DeepSeek, −6dB). 처음 안에서도 `differs`였다. 더 낮춘 경우(Codex, 0.2배)는 맞아서 고쳤다.
- 하지 않은 것
  - 보관한 것만 남았을 때 위 막대가 보관한 수정본의 키를 쓰는 것(DeepSeek, Qwen). 아무것도 없는 것보다 낫다고 봤다.
  - 이음새 문턱을 다시 바꾼 뒤의 재검사(DeepSeek). `check_candidates(force=true)`로 한다.

2026-11-16 보강 2단계(완성본). 사용자가 "ㄱㄱ"로 진행을 정했다. 초안(고른 수정본 합치기, 곡 전체 처리 두 스위치, 리미터 없는 음량, 내보내기, 슬롯 11, 오른쪽 맨 위 접힌 칸)을 Codex, Grok, DeepSeek, Qwen에게 물었다.
- 넷이 같은 것: 리미터는 이번에 넣지 않는다(이 사용자에게도, 공개 기본값으로도. 넣는다면 나중에 끈 채로, 얼마나 눌렀는지 보이게). 곡 전체 처리는 11-15 값 그대로 두 스위치, 세기 슬라이더 없음. 템포·커버·신청서는 뺀다. 설정은 만들 때 한 번 읽어 결과에 남긴다.
- 셋 이상: 마커 없는 수정본을 곡 전체 처리로 고르게 하지 말 것(Codex, Grok, DeepSeek. 그 파일에는 앞선 수정이 들어 있고 확인도 없다. Qwen만 찬성). 슬롯 11은 차이 탭 11~21과 겹친다(Grok, DeepSeek, Codex) → 12칸으로 늘렸다. 내보내기는 반쯤 쓴 폴더가 남지 않게(Grok, DeepSeek, Codex) → 임시 이름 뒤 바꾸기.
- 갈린 것과 정한 것
  - 합치기: 처음 안은 고른 수정본과 그 기준 전부(closure)를 더하는 것. Grok과 Qwen은 다른 마커가 고르지 않은 기준까지 들어와 같은 곳이 두 번 고쳐진다고 했고, Codex는 그 경우 내보내기를 막자고 했다. Grok의 규칙(자기 변화만 더하기)을 따랐다. 그러면 막을 필요 없이 각 마커가 고른 대로 되고, 알림 `base`로 알린다. Qwen의 "변화를 더하지 말고 구간을 바꿔 끼우기"는 겹치지 않는 곳에서는 같은 결과이고 겹치는 곳에서는 한쪽 수정을 잃어서 받지 않았다.
  - 기준이 지워진 수정본: 셋(Grok, DeepSeek, Codex)은 만들지 말자고 했다. 구간 수정본은 구간 안만 쓰면 기준의 다른 곳 변화가 들어오지 않아 알림(`remade`)으로 두고, 자기 변화를 떼어 낼 수 없는 전체 길이 수정본만 만들지 않는다. 지운 묶음 위에 만든 수정본 하나 때문에 내보내기 전체가 막히지 않게 한 것이다.
  - 겹치는 수정: Grok은 내보내기를 막자, Qwen은 만들지 말자, DeepSeek과 Codex는 알리자 → 시각과 함께 알린다(완성본을 그 자리에서 들어 볼 수 있다).
  - 자리: 오른쪽 맨 위(Codex) 대 곡 점검 아래(Grok, DeepSeek) → 스템 아래, 접힌 채로.
  - 천장: DeepSeek은 11-15 결과에 맞춰 −2 dBTP를 권했지만, 11-15 스크립트의 천장은 −1이었고 −2.0은 목표에 먼저 닿은 결과라 −1로 두었다.
  - 진행 표시와 초록 범위를 빼자(DeepSeek): 만들기는 4분 곡에 약 3초라 버튼 옆 "만드는 중…"만 두었다. 초록 범위는 남겼다(Grok, Codex: 곡 전체 처리는 그리지 않는다).
- 초안에 없던 것으로 받은 것: 수정본에 `base_file`(Grok, Codex: 카드 수정본은 id가 그대로라 바탕이 바뀐 것을 모른다), 합친 뒤 멜로디·이음새 확인(Codex), 쓴 WAV를 다시 재기(Codex), afftdn 꼬리를 처리된 채 남기기(Grok, Codex: 11-15 스크립트는 마지막 25ms를 무음으로 채웠다), 연 번호 `stanza`(Codex: 구간 이름만으로는 한 구간 안의 두 연을 모른다), LRC의 쉬는 곳 빈 줄(DeepSeek), 엔진·ffmpeg 버전과 가사 오프셋 기록(Qwen, DeepSeek), 완성본을 들을 때 "실제 크기로"(Codex. Grok은 안내 글만 권함).
- 받지 않은 것: MCP에 `confirm: true` 인자(DeepSeek. 안내문으로 충분하고, 완성본은 원본과 수정본을 바꾸지 않는다), 출력 파일 해시(Codex. 버전과 입력 파일 이름으로 둔다), 완성본 슬롯을 예비 슬롯과 같이 쓰기(Codex의 대안, Qwen. 키 없는 수정본을 밀어낸다).
- 시험: 「미완의 궤도」 사본에 11-15 설정(노이즈 줄이기, 고역 부드럽게, −14 LUFS)으로 만들면 afftdn 지연 1200샘플, −16.2 LUFS에서 +2.2dB로 −14.0 LUFS, 최대 −1.9 dBTP(11-15 최종본은 템포 보정 뒤 −2.0). 4분 곡에 2.5초. 합친 뒤 멜로디 확인 통과, 이음새 없음.
- 구현 뒤 코드 리뷰(DeepSeek, Qwen, Codex). 고친 것
  - 만드는 동안 marks.json을 여러 번 읽어, 그사이 바꾼 선택이 소리에는 들어가고 기록(`inputs`)에는 빠질 수 있었다(Qwen, Codex가 재현). 처음에 한 번 읽은 상태로 끝까지 만든다.
  - 사슬 중간에 다른 마커의 수정본이 끼면(A 마커 1 → B 마커 2 → C 마커 1) A의 변화가 빠졌다(Codex 재현, 0.25배가 아니라 0.75배). 같은 마커의 시도는 사슬 끝까지 찾는다.
  - 좌우 반대 위상 소리에서 afftdn 지연을 0으로 읽었다(Codex). 큰 채널에서 잰다.
  - 고르지 않은 기준을 다시 만들어도 완성본이 최신으로 보였다(Codex). `inputs.bases`.
  - 내보내기가 WAV를 잠금 밖에서 복사해, 그사이 다른 쪽이 새로 만들면 옛 WAV가 지워져 실패했다(DeepSeek, Codex 재현). 둘이 같은 이름의 폴더를 동시에 고를 수도 있었다(DeepSeek). 잠금 안에서 하고, 이름이 차 있으면 다음 번호로.
  - true peak 반올림으로 천장을 0.05dB 넘을 수 있었다(Codex). 0.05dB 여유.
  - 고친 것이 없어도 원본 끝의 무음을 잘랐다(Codex). 수정본이 소리를 일찍 끝냈을 때만.
  - 1ms로 반올림된 `region`으로 창을 잡아, 크로스페이드 없는 수정의 첫 샘플 몇 개가 빠질 수 있었다(Codex). 앞뒤 5ms.
  - LRC 제목에 `]`나 줄바꿈이 있으면 태그가 깨졌다(DeepSeek). ffmpeg가 true peak를 dBTP로 표기하는 판도 읽는다(Qwen).
  - 직접 본 것: 수정본이 하나도 없으면 위 막대의 전환이 아무것도 하지 않았다(완성본으로 가게), 완성본마다 PCM 캐시가 80MB씩 쌓였다, 만드는 동안 버튼이 눌리지 않는데 흐려지지 않았다(앱 전체의 주 버튼과 테두리 버튼이 이제 흐려진다).
- 사실이 아니었던 것
  - 보관한 수정본을 고르면 앱과 엔진의 최신 판단이 영영 어긋난다(DeepSeek). 보관해도 수정본 목록에서 빠지지 않고, 고른 수정본은 보관되지 않는다.
  - 더 긴 끝 처리가 0.5초만 남고 잘린다(DeepSeek). −100dBFS 아래만 무음으로 친다.
  - 다른 볼륨에 내보내면 이름 바꾸기가 원자적이지 않다(Qwen). 임시 폴더를 내보낼 폴더 안에 만든다.
  - ffmpeg가 표기를 바꾸면 true peak를 못 읽고 +12dB를 준다(Qwen). 못 읽으면 오류로 멈춘다(표기는 둘 다 받게 했다).
- 하지 않은 것: TTML div의 시각 빼기(Codex. 위 "내보내기"), 음량을 끈 때 true peak 기준으로 줄이기(DeepSeek. 끈 것은 샘플이 잘리지 않게만).

2026-11-21 보강 3단계(스펙트럼 수리). 사용자가 Logic Pro, RX, SpectraLayers처럼 고도화할 수 있는지 물었고(RESEARCH.md 같은 날), 추천한 3단계("주변 크기로 낮추기, 깨끗한 반복에서 가져오기, 음의 배음 고르기, 휘파람 노치와 그 점검")를 "ㄱㄱ"로 정하며 단계마다 외부 검토를 받으라고 했다.
- 먼저 사용자 곡 사본 셋(「언제부터였을까」, 「미완의 궤도」, 「네가 불행했음 좋겠어」)으로 쟀다. 위 "처리 카드"와 "다른 반복"에 적은 숫자들이다: 대역 없는 앞뒤 기준은 음절의 고음을 깎는다, 반복끼리 파형은 닮지 않는다, 움직이는 노치는 휘파람만 깎는다, 좁은 고정음은 곡마다 수십 개라 곡 점검으로 고르면 엉뚱하다, 곡 자체의 음높이 추정은 한 음에서는 맞지만 곡 전체로는 배음 판정에 못 쓴다, 4096 STFT의 배음 마스크는 3~4kHz 위에서 틈이 없다.
- 설계를 Codex, Grok, Antigravity, DeepSeek, Qwen에게 물었다(GLM은 세 번 모두 실행 오류 `invalid_native_completion`로 답이 없었다. 줄인 묶음으로도 같았다).
  - 같은 점: 곡 전체 휘파람 점검 대신 표시에서 시작하는 고정음 찾기(다섯 모두), 배음만은 곡 자체 음높이로 대신하지 않는다(다섯 모두), 대역 없는 앞뒤 기준은 위험하다(Codex, Grok, DeepSeek, Qwen. Antigravity는 마진을 넓히자), 반복은 옮겨 붙이지 않는다, MCP 안내문을 줄이고 규칙을 맨 앞에, 짚기에 고치는 법을 옮기되 고른 반복은 다시 고른다.
  - 고친 것: 기준만 뭉개 견주면 같은 기준에서도 좁은 음이 8~10dB 깎인다(Codex 실험) → 기준을 주변 최댓값으로 넓혀 견준다. 노치 폭이 옆 배음을 4~7dB 깎는다(Codex) → 선 폭에 맞춘 노치와 노래 음높이를 알 때 배음 자락 보호. 배음 마스크가 저음에서 칸보다 좁다(Codex) → 8192 STFT와 2칸 하한. "원본의 1/10이면 뺀 것"이 조용히 옮긴 화음을 숨긴다(Codex 실험) → 바닥 아래로 사라진 것만. 배음 마스크가 고정음 노치를 되돌린다(Grok) → 클릭 제거와 고정음 제거는 마스크 밖. 반복의 조, 편곡, 박자가 다를 때(DeepSeek, Grok, Codex, Antigravity, Qwen) → `key`, `level`, `timing`. 쉼표를 기준으로 쓰는 것(Grok) → 25dB 아래의 쪽은 기준이 아니다. 대역 없는 고정음 노치의 배음 판정(Grok, Codex, DeepSeek, Antigravity) → 노래 음높이가 있을 때만, 곡 자체 추정은 막는 데만. 비슷한 줄까지 반복으로 쓰는 것(Codex, Grok) → 같은 줄만. 늘 서 있는 높이도 배음 판정을 거치자(Codex)는, 테스트의 3150Hz 소리가 440Hz의 7.16배로 걸려 받지 않고 옛 규칙대로 뒀다(Grok도 그대로 두자고 했다).
  - 갈린 것: 반복 기준을 이번에 넣을지(Qwen, DeepSeek는 빼거나 대역만, Codex는 손으로 고르게, Antigravity는 넣자) → 넣되 앱은 엔진이 고른 반복을 "지금 기준"으로 보이고 들어 보고 바꾸게 했다. 음표 없는 배음 사이(Codex는 미루자, Antigravity와 Qwen은 바닥 기준으로) → 바닥 기준으로 넣고 "음표가 없으면 약한 바닥 소리만"이라고 적었다(11-21에 「은」의 바람 소리를 그렇게 고쳤다). 반복을 타임라인에 그릴지(Codex, Grok 찬성, Antigravity 빼자) → 뺐다. 카드 이름(Codex "튀는 만큼 줄이기", 나머지 "주변 크기로") → 반복 기준도 있어 "기준만큼 줄이기".
- 하지 않은 것: 반복에서 소리를 옮겨 오기(파형이 닮지 않는다), 곡 점검의 휘파람 항목, 곡 자체 음높이로 배음만, AI의 `add_candidate`에 배음 제한 강제(요청문으로만).
- 코드를 Codex, Grok, Antigravity, DeepSeek, Qwen에게 검토받았다(GLM은 네 번 모두 `invalid_native_completion`). 따로 내부 검토도 돌렸다(다섯 갈래가 찾고 지적마다 반박을 시도, 확인 25개, 반박 1개). 확인한 것만 고쳤고, 새 회귀 테스트는 그 고침을 되돌리면 실패하는지 하나씩 봤다(엔진 14개, 앱 1개).
  - DeepSeek, Qwen, Antigravity: 마커 음표의 음높이(melody.json이 없어도), 곡 처음의 고정음, 가까운 반복의 0.5초 기준을 찾기와 렌더에 같이, + 마커가 고치는 법을 옮기는 조건, 마스크는 원곡에서 읽고 대역으로 다시 거르기, 대역 지우기 뒤 다시 만들기. 코드와 맞지 않은 지적(Qwen의 "컴파일 오류"와 "MIDI를 Hz와 견준다", DeepSeek의 "앞뒤 기준의 시각이 틀렸다")은 고치지 않았다.
  - Codex(일곱 개 모두 재현): 대역 없는 노치가 음이 옮겨 온 배음을 깎음, 강도 0 클릭 제거가 스템의 마스크를 끔, 낮은 웅 소리의 대역이 20Hz 아래로, 곡 처음 근처 반복을 렌더가 거절, 이펙트로 열기가 배음 제한을 남김, 좌우 반대 위상 반복을 다른 조로 봄, 맞추기 테스트가 맞추기 없이도 통과.
  - Grok: 외딴 음절의 쉼표 판정, 짧은 표시의 배음만, 노치 폭을 한쪽씩, `same`, 0.1초 아래 구간 넓히기, 고른 음 구간의 음높이, 스템 초안의 다른 카드, 0.5초 반복의 거절 사유, 카드 검사 문구의 언어, 고정음을 클릭 제거 뒤에 재기, 반복 대역의 샘플레이트, 문서의 "3칸 평균".
  - 내부 검토: 대역 안 휘파람(Grok과 같음), 늘 서 있는 높이의 규칙, 앞뒤 기준의 떨림 배음, `tones.left`의 배음, `removed`의 잦아듦, 반복 맞추기의 범위 끝과 애드리브, 고정음 찾기 구간을 곡 안으로, + 마커의 수정 대상과 배음 제한, 모두 마커 추가 뒤 "수정본 만들기", 저절로 고르는 안내, "대역을 그리면" 문구(있는 마커에는 대역을 더할 수 없다), MCP 안내의 고정음과 배음 제한 설명, 테스트 아홉 곳(대역과 음높이를 함께, 표시 안의 소리, 기준을 무시해도 통과하던 앞뒤 기준, 반복의 쪽, 떨림 있는 긴 음, 모두 마커 추가가 만들지 않는지, 음높이 비율, 다른 검색과 id, 비슷하게 부른 반복).
  - 고친 것을 Codex, Grok, Antigravity에게 다시 검토받았다(Antigravity는 5분 제한에 걸려 열네 항목 중 열 개까지 보고, 모두 맞다고 했다). Codex 다섯 개: 0.5초 반복이 ±40ms로 0.48초가 되어 카드 검사에서 다시 거절됨(카드에는 고른 값을 남긴다), 점 표시가 외딴 소리 둘레의 무음을 기준 삼음, "기다려(oh"처럼 붙은 애드리브, 옛 후보의 저절로 고른 기록으로 안내를 정함, 영어 문구의 한국어 카드 이름. Grok 일곱 개: 쉼표 판정을 칸 크기 합이 아니라 에너지로(긴 표시 안 짧은 소리도), 흔들림 없는 긴 음의 배음이 늘 서 있는 높이로 세 자리를 채움, 고정음 찾기 대역 ±50Hz가 옆 배음을 깎음(±20Hz로), 40번째 배음 너머 휘파람이 안내에서 빠짐, 80Hz 위 베이스 음의 자락 칸, 곡선이 꼭 1반음 옆이면 이 음으로 봄, 아직 남은 "대역을 지정하면" 문구. 고치다가 배음이 자리를 비우자 베이스 줄이 웅 소리로 잡히는 것을 찾아 봉우리 조건을 더했다. 새 테스트 열 개도 고침을 되돌리면 실패하는 것을 봤다.
  - 재검토에서 하지 않은 것: 사용자가 그린 대역에 휘파람과 노래 배음이 같이 있으면 배음 쪽을 빼자(Grok) → 23Hz 떨어진 둘 중 어느 쪽이 배음인지는 떨림이 있으면 거리로 가를 수 없어, 자동 대역만 좁혔다(그린 대역 안은 지금처럼 무엇이든 깎는다). 스템이 없는 곡에서 흔들림 없이 긴 음의 배음이 늘 서 있는 높이로 깎이는 것은 옛 카드부터 그랬다(노래 음높이가 없으면 웅 소리와 가를 수 없다. MCP 안내에 적었다).
  - 고치지 않은 것: 스템에서 클릭 제거가 켜졌을 때 후보의 `harmonics`를 빼자(Grok) → 표시의 설정을 적는다(이펙트로 열기가 설정을 없음으로 바꾸지 않게. 내부 검토도 같은 의견). `melody.removed`가 한 창 일찍 시작한다(Grok) → 분석 창들을 덮는 구간이라 끝도 그만큼 늦다(`differs`와 같은 방식). 스템 마커에서 사용자의 다른 카드도 거절하자(Grok) → AI 초안만 거절하고 앱은 흐리게 보인다. 앞뒤 기준을 ±60센트 이웃 평균으로 견주자(내부 검토의 안) → 90번째 백분위로 떨림을 지키고, 배음 사이 휘파람의 감도는 덜 잃는다.

2026-11-22 코덱 미리듣기. 사용자가 "다음 기능 ㄱㄱ"로 RESEARCH.md 순서의 다음(완성본을 AAC·Opus로 구웠다 되돌려 같은 자리에서 비교)을 정했다.
- 먼저 「언제부터였을까」 완성본 사본으로 쟀다. 모든 압축이 ffmpeg로 풀면 어긋남 0이었고, true peak는 Vorbis 96에서 가장 많이 올라 −0.5dBTP(+0.55dB)였으며 넘친 샘플은 없었다. 들어 볼 곳을 짚는 단순한 점수(3분의 1옥타브 대역 차이)는 곡 끝과 거의 모노인 곳의 사이드만 짚었다.
- 설계를 Codex, Grok, Antigravity, DeepSeek, Qwen에게 물었다(GLM은 두 번 모두 `invalid_native_completion`, Devin은 두 번 모두 `empty_review`로 답이 없었다. 줄인 묶음으로도 같았다).
  - 같은 점: 세 가지 AAC 256, Opus 128, Vorbis 96(다섯 모두. Spotify는 높음이 아니라 보통이 흔한 경우다), 들어 볼 곳 힌트 없음(다섯 모두), 새 완성본이 미리듣기를 지운다(모두), 압축본의 짝은 완성본(모두), 샘플 넘침과 true peak를 둘 다(Codex, Grok, Antigravity, DeepSeek. Qwen은 샘플만), 슬롯 셋(Codex, Antigravity, DeepSeek, Qwen. Grok은 하나에 불러 쓰자).
  - 갈린 것:
    - AAC 인코더: Codex, Grok, Antigravity는 afconvert, DeepSeek와 Qwen은 aac_at을 권했다. 사용자 곡 사본에서 둘의 결과가 같았다(같은 Apple 인코더, SNR 37.8dB, 피크 같음). 그래서 Apple 문서대로 24비트를 그대로 읽는 afconvert로 했다.
    - 샘플레이트: DeepSeek만 44.1kHz로 바꾸자고 했다. 완성본 그대로 두고, Vorbis만 44.1kHz로 했다(Spotify SDK가 44.1kHz Vorbis라고 적는다, Codex).
    - 차이 듣기: DeepSeek, Qwen, Grok은 넣자, Codex와 Antigravity는 미루자고 했다. 고친 소리의 R이 가르치는 "목소리가 들리면 너무 세게 고친 것"과 반대로 읽힌다는 이유였다. 넣되 문구를 "완성본과 압축본의 차이"로 하고, 곡 전체가 희미하게 들리는 게 정상이라고 적었다.
    - 천장 고르기: Antigravity만 넣자고 했다(알리기만 하면 막다른 길이라는 이유). 넣지 않았다. −1 dBTP는 −14 LUFS 곡에 대한 Spotify와 Apple의 권장이다. 넘침이 실제로 나오면 −2 dBTP 하나를 더하자는 Codex 안을 다음 단계에 적었다.
    - 짝의 이득: Antigravity와 Codex는 하나로, Grok은 둘 다 1로 하자고 했다. 완성본의 이득을 함께 쓰게 했다. 완성본이 짝일 때와 아닐 때 크기가 달라지지 않게 하려는 것이다.
    - 내보내기 기록: DeepSeek은 README만, Codex는 aftertake.json만, Grok과 Antigravity는 둘 다에 적자고 했다. 둘 다에 적되, 그 완성본 파일의 미리듣기일 때만 적는다.
  - 초안에 없던 것으로 받은 것:
    - 상호상관을 그대로 믿지 않기(Codex 실험 +2880샘플, Grok의 한두 샘플 어긋남).
    - 96kHz 곡(Codex), 모노 곡(Antigravity, Grok).
    - 넘친 곳이 모두 몇 곳인지(Codex), recipe 버전(Codex), 하나도 못 만들면 있던 것을 두기(Codex).
    - 남은 codec 파일 쓸어 내기(Antigravity, Grok), 캐시 없이 맵(Codex, Antigravity).
    - 타임라인을 통째로 칠하지 않기(Antigravity), 짝은 완성본이 그 파일일 때만(Codex).
    - 완성본 끝이 원본보다 길 때 넘친 곳으로 가기(Codex: seek가 원본 길이에서 멈췄다).
    - 줄 이름과 설명 문구(Grok, Codex).
  - 하지 않은 것:
    - AAC 128과 MP3(다음에 고를 수 있게 남긴다, Codex).
    - HE-AAC(멜론 데이터 절약, Spotify 낮음): SBR이 시간을 바꾼다(Grok).
    - Spotify "크게"의 리미터(Grok).
    - 사이트별 음량 정규화 재생: 완성본이 이미 −14 LUFS다.
    - 넘친 곳에서 16비트 재생기처럼 잘라 들려주기(Antigravity): 장치가 자른다.
- 코드를 Codex, Grok, DeepSeek, Qwen에게 검토받았다. Antigravity는 두 번 모두 5분 제한에 걸려 답이 없었고(범위를 좁혀도 같았다), GLM은 이번에도 `invalid_native_completion`, Devin은 "살펴보겠다" 한 줄로 끝났다. DeepSeek과 Qwen은 처음에 `.omc` 아래의 diff를 묶음 도구가 읽지 못해 시작하지 못했고, diff만 저장소 맨 위에 잠깐 두고 다시 보냈다. 따로 내부 검토도 돌렸다(다섯 갈래가 찾고 갈래마다 반박을 시도, 확인 21개, 모두 P3).
  - Codex(재현한 것):
    - 다시 만든 미리듣기에서 한 가지가 빠지면 재생 중인 슬롯의 이름이 바뀜.
    - 새 완성본과 새 미리듣기가 한 번에 들어오면 차이 듣기가 세대를 섞음.
    - 1샘플 짧은 디코드, 반대 위상 스테레오, 앞이 55ms 빠진 디코드.
    - 32kHz에서 afconvert가 실패하면 다음 인코더로 넘어가지 않음.
    - MCP 답과 그 답이 말하는 완성본이 어긋남, 겹친 호출이 둘 다 인코딩함.
    - `master.json` 쓰기가 실패하면 미리듣기만 사라짐.
    - 반쯤 쓴 파일, 완성본 줄과 넘친 곳 링크가 짝이나 차이 듣기를 남김.
    - 거절된 전환의 "차이 듣기" 표시, 이동 범위.
    - 한 샘플짜리 넘침이 빈 구간이 됨, 14바이트 이하 PCM의 포인터, 내보내기 기록의 조건.
    - 그대로 통과하던 테스트들.
  - 내부 검토: Codex와 겹치는 여섯 개에 더해:
    - 완성본 제목 옆의 두 번째 "만드는 중…", 차이 듣기 중의 "재생 중".
    - 넘친 곳 링크 색, 일부 줄에서 빠진 "완성본보다 +x dB".
    - "만들지 못했어요"가 두 번 붙는 실패 문구, VoiceOver 라벨.
    - 몇 샘플 어긋나도 통과하던 시간 테스트, 넘친 곳 끝 시각, 44.1kHz 곡, 완성본을 읽는 중 짝 거절과 세션의 차이 표시를 보지 않던 테스트.
    - 모노 AAC 경로와 문서, 코드 주석 두 곳.
  - Grok:
    - 한 음이 긴 곳에서 늦은 디코드를 한 주기 옆으로 옮김(P1, 재현).
    - 앱이 지난 recipe의 미리듣기를 틈.
    - 빠진 압축을 모두 "만들지 못한 것"이라 함.
    - 재기가 실패하면 새 소리가 남음.
    - 그대로 통과하던 테스트들(늦은 한 음, 두 채널이 같이 넘친 프레임).
  - DeepSeek과 Qwen의 지적은 코드와 맞지 않았다(Qwen의 "afconvert가 `aac@48000`을 모른다"는 96kHz 곡이 48kHz AAC로 나와 아니었고, "4.3초보다 짧은 곡에서 오류"는 창이 곡 길이로 줄어 아니었다. DeepSeek의 차이 듣기 멈춤 둘은 `setActive`가 이미 막는다). 옛 기록에 인코더 이름이 없을 때를 대비한 `.get`만 받았다.
  - 확인한 것만 고쳤다. 새 회귀 테스트는 고침을 되돌리면 실패하는지 하나씩 봤다(엔진은 사본 모듈로, 앱은 앱 폴더 사본에서).
  - 고친 것을 Codex에게 다시 검토받았다(P1 없음).
    - P2 셋: 차이 듣기를 멈춘 채 다시 만든 미리듣기의 페이드, 기록의 이름 바꾸기 바로 뒤에 멈출 때 지워지는 소리, 0에 가까운 쪽만 고르는 규칙이 긴 음의 진짜 지연을 한 주기 접음.
    - P3 일곱: 지난 recipe가 최신으로 쓰임, 0.35초 조각에서 빠진 앞을 못 봄, 시작되지 않는 인코더, 청소 실패를 실패로 알림, 디버그 경로의 짝, 20ms보다 짧은 반복, Apple 줄의 잘못된 까닭.
    - 모두 고쳤다. 시간 맞춤은 PHAT(스펙트럼을 평평하게 하는 상관)도 써 봤다. 타격음 섞인 긴 음은 맞혔지만 좁은 대역의 소리(한 음, 반대 위상 처프)에서 빈 대역의 잡음을 키워 엉뚱한 봉우리를 골라서, 동률일 때만 2차 차분으로 가리는 방식으로 했다.
  - 마지막으로 Codex에게 한 번 더 맡겼다(P1 없음).
    - P2 셋: 12kHz 배음이 있는 긴 음에서 2차 차분도 동률이 되어 다시 접힘, 새 완성본을 낸 뒤 옛 WAV나 `codec.json`을 지울 수 없으면 실패로 알림, 차이 듣기 중 수정본을 지울 때 페이드가 끊김.
    - P3 여섯: 무음에서 정렬이 30배 느려짐, 0.2초 조각, `codec.json` 자리의 폴더, 짧은 곳이 이전 반복을 물려받음, Apple 줄의 까닭, 섞인 까닭을 한 문장으로 뭉갬.
    - 모두 고쳤다. 시간 맞춤은 위 "되돌리기"처럼 가릴 수 없으면 옮기지 않는 쪽으로 정리했다.
  - Grok에게도 마지막으로 맡겼다(P1 없음). P2 하나: 길게 끄는 음이 꼭 몇 주기 늦으면 0도 동률이라 맞는 것으로 저장됐다(타격음이 있으면 2차 차분이 가린다, 위 "되돌리기"). P3 하나: "시간을 맞출 수 없음"으로 빠진 것이 앱에서 "압축하다 실패한 것"으로 보였고, Apple 줄 설명도 같은 구멍이 있었다. 둘 다 고쳤다. 나머지 고침은 모두 맞다고 했다.
  - 새 회귀 테스트는 모두 고침을 되돌리면 실패하는 것을 봤다(엔진 37개, 앱 21개).

2026-11-22 오른쪽 패널을 고쳤다. 사용자 말: "마커 많아지고 수정본 많아지면 뭐가 버튼이고 뭐가 뭔지 하나도 모르겠음.. 눈에 안들어와". 내부 검토 다섯 갈래(구조, 위계, 누를 것의 모양, 흐름, 플랫폼)가 진단하고 하나로 모은 안을 외부 모델에 물었다. Codex, Grok, Antigravity, DeepSeek, Qwen, GLM이 답했고, Devin은 이번에도 한 줄로 끝났다.
- 모두 같은 것:
  - 마커 화면으로 열기(11-12의 "펼쳐지는 상세"를 되돌림).
  - 곡 수준 줄 접기. 탭은 점검 결과와 완성본 상태를 숨긴다.
  - 메모를 이름으로.
  - 번호는 지금처럼 목록 순서. 안정 번호는 엔진 계약을 바꾸는 일이라 따로 한다.
  - 상태는 상자 없이.
- 갈린 것:
  - 수정본 고르기. 다섯(내부 안, DeepSeek, Qwen, Antigravity, GLM)은 줄마다 동그라미를 골랐다. Codex와 Grok은 줄마다 누를 것을 두면 "선택" 다섯 개가 작아질 뿐이라며 버튼 하나를 골랐다(Codex는 목록 위, Grok은 듣는 줄). 듣는 줄의 "이걸로 선택"으로 했다. 누를 것이 한 번에 하나이고 글자로 뜻을 말해서, 사용자의 말에 가장 바로 답한다. 고른 줄을 다시 눌러 취소하던 것은 실수로 지워진다는 지적(DeepSeek, GLM)으로 없앴다.
  - 지우기 안전. 넷(Codex, DeepSeek, Qwen, GLM)은 되돌리기를, 둘(Antigravity, Grok)은 내용이 있는 마커에만 확인 창을 골랐다. 패널에 누를 수 있는 "되돌리기"와 ⌘Z로 했다. 예전 알림은 타임라인 아래에 3초 떴고 누를 수 없었다(Antigravity, Grok, Codex 지적).
- 받아들인 것:
  - 목록 제목의 개수와 "고를 것" 링크(DeepSeek, Antigravity, GLM).
  - 돌아올 때 줄 밝히기(Antigravity, DeepSeek, Qwen).
  - 강도 전환과 보조 링크는 듣는 줄에만(DeepSeek, GLM, Grok).
  - 목록의 이름은 한 줄, 둘째 줄에 시각과 대역(DeepSeek, GLM, Antigravity, Grok). 끝난 줄에도 시각(Codex).
  - 목록에서 끝난 상태는 회색(Grok).
  - 듣는 줄의 키 캡을 채우지 않음(Grok, Codex: 가짜 주 버튼이 됨).
  - 밝은 테마 설명 글자 #6E6E73, 메모 칸의 테두리(Codex).
  - 고른 수정본이 지워진 마커는 고를 것으로 셈(Codex).
  - 키 없는 수정본이 늦게 읽혀 앞 마커를 다시 열던 문제(Codex).
  - 같은 자리의 M, "다음 고를 곳", 화면마다 붙던 안내 문장 빼기(Grok).
  - 세 번째 버튼이 natural-plain의 회색 작은 글자에서 밑줄 친 진한 글자로 바뀐 것을 "앱 화면" 맨 위에 적음(GLM: 가이드만 보면 회색 링크가 돌아온다). 가이드는 다른 앱과 같이 쓰므로 그대로 둔다.
- 받아들이지 않은 것:
  - 필터(Codex, Antigravity). 개수와 "고를 것"으로 먼저 본다.
  - 끝난 마커 접기(Qwen, GLM). 번호 순서가 깨진다.
  - 크기를 바꾸는 패널, 탭, ⋯ 메뉴.
- 코드를 Codex, Grok, DeepSeek, Qwen에게 검토받았다. GLM은 이번에도 `invalid_native_completion`으로 답이 없었다. 확인하고 고친 것:
  - 강도 묶음에서 보통을 고른 뒤 세게를 고를 수 없었다(DeepSeek, Codex).
  - Esc로 닫은 뒤 늦게 읽힌 수정본이 그 마커를 다시 열었다(DeepSeek, Codex).
  - 메모에서 Esc가 키를 돌려주지 않았다. 글 칸은 Esc를 SwiftUI에 넘기지 않아서, 앱의 키 감시가 처리한다. 한글을 조합하는 중이면 그대로 둔다(DeepSeek).
  - VoiceOver 문제(Codex, Grok):
    - 목록의 마커를 열 수 없었다.
    - 접힌 줄의 요약을 읽지 않았다.
    - 원본 유지 줄을 "선택됨"으로 읽었다.
  - 반복이 남는 문제(Codex): "마커 목록" 단추는 반복을 남겼고, 반복하던 마커를 지워도 반복이 이어졌다.
  - 엉뚱한 소리가 나오는 문제(Codex, Grok):
    - 다른 마커를 열 때 차이 소리가 이어졌다.
    - 완성본 비교 짝이 바뀌었다.
    - 수정본이 없는 마커에서 `` ` ``와 R이 다른 마커의 수정본을 틀었다.
    - M으로 만든 마커가 다른 마커의 소리와 반복을 남겼다(Grok).
  - 같은 자리에서 M을 거듭 누르면 0.2초 앞에 새 마커가 생겼다(Codex).
  - 비슷한 곳을 듣는 동안 원본 줄에 "원본 유지"가 떴고, 그 뒤 Delete와 ←→가 마커에 듣지 않았다(Codex).
  - 되돌리기 문제:
    - 되돌린 마커의 번호가 바뀌었다(Codex).
    - 패널의 "되돌리기" 뒤 ⌘Z가 마커를 다시 지울 수 있었다(내부에서 찾음).
  - 키보드와 영어(Codex): 키가 없는 수정본을 키보드로 들을 수 없었고, 영어에서 듣는 줄의 버튼이 넘쳤다.
  - 곡 점검이 사용자가 접은 것을 다시 펼쳤고, 곡을 바꿔도 접힘과 스크롤이 남았다(Codex, DeepSeek, Qwen).
  - 고른 수정본이 지워진 마커가 끝난 줄로 보였고, 마커 화면의 첫 순간에 블록 순서가 달랐다(Grok).
  - 스크린샷용 삭제 훅이 기억된 곡에 저장했다. 작은 빨간 글자의 대비가 낮았다(Codex).
- 받아들이지 않은 것:
  - 되돌리기 알림을 두 테마 모두 어둡게(DeepSeek). 기존 알림과 같은 반전 모양으로 둔다.
  - 같은 자리 M을 메모가 다르면 허용(Qwen). 같은 자리는 열고, 유형과 메모는 그 마커에서 바꾼다.
- 코드와 맞지 않았던 것(Qwen):
  - "두 마커가 함께 되돌아온다". 알림은 늘 마지막 삭제를 보인다.
  - "↑↓가 메모를 망친다". 화살표는 타임라인이 키를 가질 때만 받는다.
- Grok이 물은 "창의 실행 취소가 연결되는지"는 실제 실행에서 확인했다. 화면이 뜰 때 연결되고, 지우면 "마커 삭제"가 남는다.
- 내부 검토도 돌렸다. 네 관점(모델 상태, 화면, 입력과 접근성, 문서와 테스트)이 찾고 관점마다 한 번 더 반박을 시도했다. 확인된 16개를 고쳤다:
  - 읽는 중인 수정본에 `` ` ``나 R을 누르면 원본이 반복 재생됐고, R의 차이 표시가 남았다.
  - 목록으로 돌아올 때 완성본 줄로 스크롤했다. 두 줄이 같은 id를 썼다.
  - 비교할 것이 없어진 화면에서 새 수정본이 접힌 채 남았다.
  - 가려진 목록이 Tab 순서에 남았다.
  - 메모를 쓰다 ⌘Z로 마커가 되돌아오면 키가 어디에도 가지 않았다.
  - VoiceOver가 닫은 뒤 줄로 돌아가지 않았고, 멈춘 동안 듣는 줄을 알리지 않았다.
  - 분할 버튼의 홈이 회색 바탕에서 사라졌다.
  - 고른 수정본이 지워진 마커의 핀이 회색이었다.
  - 테스트가 짚지 않던 곳 여섯 곳(화살표의 경계, 같은 자리 M의 ±10ms, 되돌리기의 ⌘Z 경로, 지워진 마커의 수정본, 다음 고를 곳에서 자기 자신 빼기, 줄의 선택 규칙).
- 새로 쓴 테스트는 고친 곳을 하나씩 되돌려 실패하는지 봤다(17곳 모두 실패).

2026-11-22 앱 아이콘 2차. 사용자가 첫 아이콘을 보고 "디자인 별론디..?"라고 했다. Dock에 시스템 아이콘과 나란히 놓아 보니, 흑연색 판에 얇은 막대라 음성 메모의 흐린 복사본처럼 보였다. 앱의 단계마다 하나씩 네 방향을 그려 Codex, Antigravity, Grok에게 물었다(그림을 직접 열어 보고, Dock 크기와 32·16px로 줄여 봤다):
- 네 방향:
  - A 비교: 거친 원본 | 고친 소리, 가운데 비교 손잡이
  - B 고치기: 파랑 판의 파형에 반창고
  - C 마커: 흰 판의 파형에 책갈피 리본
  - D 자세히 듣기: 돋보기 안만 고쳐진 파형
- 순위:
  - Antigravity C > A > D > B
  - Grok C > B > A > D
  - Codex A > C > B > D. "무엇이 바뀌었는지 들어 보라"는 앱의 약속이라서 A를 골랐다. C는 실루엣이 가장 강하다고 했다.
- 헷갈리는 앱:
  - D는 셋 다 검색 도구로 읽힌다고 했다.
  - B는 건강 앱으로 읽힌다. Antigravity는 응급·건강 앱, Grok은 건강 앱, Codex는 청각 건강 앱을 말했다.
  - A의 `<>` 손잡이는 코드 비교 도구로 읽힌다(Antigravity, Grok). 검정과 초록은 Spotify의 색이다(Grok). Antigravity는 Spotify와 헷갈리지 않는다고 했다.
  - C는 Codex가 막대가 음성 메모와 가장 가깝다고 했다. Antigravity는 흰 판과 굵은 막대, 넓은 리본이라 헷갈리지 않는다고 했고, Grok은 음성 메모와 거리가 멀다고만 했다(흰 판에 빨간 점은 건강 앱 계열이라는 말을 덧붙였다).
- 16px에서 C가 가장 잘 버틴다(Codex, Antigravity). Grok은 B가 가장 또렷하다고 했다.
- C에 반영한 것:
  - 막대를 9개에서 7개로, 작은 크기는 5개로 줄였다. 9개는 32·16px에서 뭉친다(Antigravity, Grok).
  - 리본을 낮췄다(Grok, Antigravity).
  - 64px부터는 리본을 한가운데가 아니라 가장 큰 막대 위에 걸어 한 순간을 짚게 했다(Antigravity).
  - 리본 너비는 Grok이 약 200으로 넓히자, Antigravity가 138–146으로 좁히자고 했다. 큰 크기는 164에서 172로 거의 그대로 두고 16·32px만 230으로 넓혔다.
  - 리본 색을 앱의 마커 색 #E5655B로 맞췄다. 처음 색은 너무 분홍빛이었다(Grok).
  - 막대의 푸른 흑연색을 조금 더 진하게 했다. Antigravity가 권한 푸른 기는 시안에 이미 있었다.
  - 시안의 흰 안쪽 테두리를 위는 밝고 아래는 차가운 회색으로 바꿨다(Antigravity). 1차 검토가 밝은 판을 피한 이유는 흰 바탕에서 가장자리가 사라진다(Antigravity, Grok), 음성 메모를 닮는다(Antigravity), 어두운 판에서 색이 더 또렷하다(셋 다), 단단한 오디오 도구로 보인다(Codex, Antigravity)였다. 뒤의 둘은 옛 파랑·초록 그림에 대한 말이었다. 흰 판의 가장자리는 macOS 27에서는 시스템 그림자가 지킨다(위 "앱 아이콘").
- 초록: Antigravity는 마커 아래 막대만, Grok은 마커 뒤 막대 전부를 초록으로 하자고 했다. 초록 없음까지 셋을 그려 보였고, 사용자가 마커 자리만을 골랐다. 전부 칠한 것은 재생 진행 막대처럼 읽혔다.
- 받아들이지 않은 것:
  - 리본을 반투명 유리로(Antigravity).
  - Icon Composer 층과 어두운 모양(Grok). `.icns`는 한 장짜리라 층마다 다른 유리(반투명)나 어두운·틴트 모양을 따로 줄 수 없다. macOS 27은 그래도 자기 squircle로 자르고, 자기 그림자와 위 가장자리의 밝은 테를 입힌다. Icon Composer로 옮길 때 다시 본다.
- 옮기면서 고친 것: 그림자 크기는 장치 픽셀로 정해지는데, 첫 스크립트는 1024용 번짐을 모든 크기에 그대로 썼다. 크기에 맞춰 줄였다.
- 앱에 넣기 전에 내부 검증을 돌렸다. 세 관점(그림, 그리는 코드, 문서)이 문제를 찾고, 찾은 것마다 다른 에이전트가 반박을 시도했다. 17개 중 13개가 확인됐다:
  - macOS 27이 아이콘을 512px보다 크게 그릴 때 회색 squircle 틀에 넣었다. 판(초타원)이 애플 모양과 1~3px 달라서였고, 첫 아이콘도 같았다. 판을 애플의 둥근 사각형(연속 곡률, 반지름 185.4)으로 바꿨다. 새 번들로 다시 그려 보니 틀이 없고, 음악·메모 앱과 같은 크기와 모양이다.
  - 16px에서 초록 막대가 막대 사이 틈만큼 흐렸다. 고른 시안처럼 막대마다 밑에 어두운 바탕을 깐다.
  - 판의 테두리가 리본 위에 그려져, 리본이 판 가장자리 밑으로 들어간 것처럼 보였다. 테두리를 막대와 리본보다 먼저 그린다.
  - 이 기록의 출처 다섯 곳(A와 Spotify, 리본 너비, 1차가 밝은 판을 피한 이유, 막대 색, B와 건강 앱)을 고쳤다. "흰 판의 가장자리를 테두리가 지킨다"는 설명과, 16·32px에서도 리본이 가운데가 아니라는 설명도 고쳤다.
  - 고치지 않은 것: 1x 화면의 16·32pt 틀(위 "앱 아이콘"). 16px의 V자 홈은 1.25px라 V로 그려지지 않는다.
- 고친 기록을 한 번 더 확인했다. macOS 27에서는 흰 판의 가장자리를 시스템 그림자가 지키고, .icns도 시스템이 자기 모양으로 자르고 밝은 테를 입힌다는 것을 바로잡았다. 출처 세 곳(B와 C가 헷갈리는 앱, 1차가 밝은 판을 피한 이유)도 고쳤다.

2026-11-23 AI가 만드는 마커와 마커별 수정본 번호. 사용자가 두 가지를 말했다: "mcp로 ai가 마커를 직접 못만드는 문제", "각 마커별로 숫자가 통합된 문제. (마커별로 1, 2, 3이 따로 들어갈 수 있을텐데 이전마커 숫자 다음껄로 이어받음)". 파일도 그랬다. 한 곡에서 마커 1의 수정본이 2·3·4번, 마커 2가 5·6·7번, 마커 3이 1·8·9번과 번호 없는 하나였다. 다른 곡의 마커 9는 고른 것까지 모두 번호가 없었다.
- 안은 이랬다. AI 마커는 엔진 파일 `ai_marks.json`에 두고 앱이 받아 같은 id의 마커로 만든다(영수증은 app.json에). 번호는 마커마다 가장 큰 번호 + 1이고, 숫자 키는 열린 마커의 수정본이다. Codex, Grok, Antigravity, DeepSeek, Qwen, GLM에게 물었다. Devin은 빈 응답(`empty_review`)이었다.
- 모두 같은 것:
  - AI 마커는 제안이 아니라 바로 마커로. 받는 단계가 하나 더 있으면 부탁한 일이 무색하다(Codex, DeepSeek, Qwen). 제안으로 두면 받기 전까지 수정본을 붙일 id가 없다(GLM, Antigravity, Grok). 묻지 않은 결과는 지금처럼 제안으로 둔다(Codex, Antigravity, DeepSeek, Grok).
  - 번호는 비어 있는 가장 작은 번호가 아니라 가장 큰 번호 + 1. 가장 작은 번호를 다시 쓰면, 사용자가 말한 "3번"이 나중에 다른 수정본이 된다. 지운 가장 큰 번호를 다시 줄지는 갈렸다(아래).
  - 마커가 열려 있지 않으면 숫자 키는 안내만 한다.
  - 지운 마커의 수정본은 그 마커의 번호를 지킨다. ⌘Z로 마커가 돌아오면 그대로 붙는다.
- 갈린 것과 정한 것:
  - 숫자 키 슬롯: 다섯은 열린 마커의 수정본으로 다시 채우자고 했다. Antigravity는 수정본 id → 슬롯 캐시(LRU)를 가장 깔끔한 안으로 들었고, 다시 채운다면 적어도 파형·스펙트로그램을 파일 기준으로 기억하고, 마지막으로 들은 것을 id로 두고, 숫자 키도 읽는 중인 수정본을 기다리게 하자고 했다. 다시 채우고, 그 조건은 받았다(아래 "안에 없던 것으로 받은 것"의 앱).
  - 강도 묶음의 번호: Qwen만 묶음에 번호 하나를 권했다. 다섯은 강도마다 번호를 두자고 했다(숫자 키와 고른 수정본이 소리 하나를 가리켜야 한다). 강도마다 두었다.
  - 대기 id: 다섯은 아직 받지 않은 id도 도구가 받자고 했다. Codex는 첫 판에서는 받은 id만 쓰자고 했다(중복으로 합쳐지면 수정본이 떠돈다). 받기로 했다. Codex가 말한 경우는 코드 검토에서 재현돼 고쳤다(아래).
  - 기다림: 안은 약 2초였다. Codex는 바로 pending, Qwen은 0.2초나 바로, DeepSeek은 1초 안, Antigravity는 1.0~1.2초에 앱이 꺼져 있으면 바로, GLM은 2초가 맞다고 했다. 앱이 이 곡을 연 새 빌드일 때만 1.5초 기다리고, 아니면 바로 pending과 까닭을 돌려준다.
  - 영수증: DeepSeek, GLM, Antigravity, Grok은 marks.json을 먼저 쓰고 app.json에 남기자고 했다. Codex는 marks.json의 같은 쓰기에 넣자고 했다. Codex 안으로 했다. 한 파일이라 마커와 영수증이 갈라질 수 없다.
  - `mark_id`가 없는 수정본: DeepSeek만 번호를 보이지 말자고 했고, 나머지는 그들끼리 세자고 했다(Antigravity와 Grok은 숫자 키는 보이지 말자고 했다). 묶음을 `mark_id`(없으면 `""`)로 하고, 마커 없는 수정본 목록에는 숫자 키를 보이지 않는다.
  - 지운 가장 큰 번호: 다섯은 한 번 준 번호를 다시 주지 말자고 했다. Antigravity는 남은 것 중 가장 큰 번호 + 1이면 지운 가장 큰 번호가 다시 나가지만 그래도 된다고 했고(따로 수를 두지 말자), Codex는 묶음이 비어도 남는 수를 두자고 했다. `numbering`을 두었다.
  - 뒤채움 순서: 안은 옛 slot, 만든 시각, id였다. Antigravity는 시각을 글자로, DeepSeek과 Grok은 날짜로 견주자고 했다. 시각을 쓰지 않고 옛 slot, 목록 순서로 했다. 엔진과 앱이 같은 답을 내는지는 함께 읽는 사례 파일로 본다(GLM).
- 안에 없던 것으로 받은 것:
  - 앱도 엔진처럼 거절하고 기본값으로 고쳐 넣지 않는다(Grok, Codex, DeepSeek: 그 id로 이미 수정본을 만들었을 수 있다).
  - marks.json을 읽지 못하면 저장을 멈춘다(Codex. Grok과 GLM도 빈 목록이 마커를 지우는 위험을 짚었다).
  - id를 피할 곳에 suggestions.json과 donors.json(GLM, Antigravity), 한 번에 20개(Antigravity. GLM은 한 번에 보내는 수를 막자고만 했고, Qwen은 프로젝트에 대기 항목을 약 20개까지 두고 앱이 받을 때까지 새것을 거절하자고 했다).
  - session.json의 `open`(Antigravity, Codex: 곡을 바꿔도 옛 곡에 살아 있는 pid가 남는다), `caps`(GLM: 옛 빌드면 왜 영영 pending인지 알 수 없다), `open_mark_number`(DeepSeek).
  - `get_marks`의 대기 AI 마커(Antigravity), 겹치는 마커 `overlaps`(DeepSeek: 구간 안의 점은 같은 자리로 걸리지 않는다).
  - 앱: 파형·스펙트로그램을 파일 기준으로 기억하기, 마지막으로 들은 것을 슬롯이 아니라 id로, 숫자 키와 마커 열기도 읽는 중인 수정본을 기다리기(Antigravity, Codex, Grok). 이펙트 수정본 완성 알림의 번호, 열린 마커일 때만 저절로 듣기(Antigravity).
- 받지 않은 것: AI 마커 id를 전체 UUID로, 다시 보내기 열쇠(Codex. id는 "m" + 16진 8자리), schema_version 올리기(Qwen. Grok은 1로 두자고 했다).
- 안에서 뺀 것: 새 줄 깜빡임(Codex. 상태줄과 VoiceOver로 알린다), 항목의 `by`(Qwen, Antigravity. GLM은 두자고 했다).
- Grok의 답은 결정을 적은 뒤에 왔다. 결정과 다른 것은 영수증 자리(app.json), 줄 깜빡임, 뒤채움에 만든 시각 쓰기, 그리고 "id를 돌려준 뒤에는 같은 자리여도 마커로 만들라"였다. 마지막 것은 그 id로 만든 수정본이 있을 때만 받았다(코드 검토에서 그 경우가 재현됐다. 아래). 수정본이 없으면 지금도 같은 자리의 마커에 합친다.
- 구현은 결정한 안대로 엔진과 앱을 나눠 했다. 내부 검토(엔진, 앱 재생, 앱의 AI 마커, 둘 사이 계약의 네 갈래가 찾고 지적마다 반박을 시도)가 11개를 찾았고 모두 맞았다(둘은 같은 경합). 고친 것:
  - `add_marks`가 아주 큰 수 하나에 호출 전체가 실패했다(그 항목만 거절한다).
  - `get_marks`와 `get_project`가 그사이 앱이 받은 AI 마커를 빠뜨렸다(ai_marks.json을 먼저, marks.json을 한 번만 읽는다).
  - 마커를 빨리 오가면 그 마커의 숫자 키가 영영 읽는 중이었다(위 "재생 엔진"의 읽기).
  - 마커가 없을 때 R과 위 막대가 마지막으로 들은 수정본을 쓰지 않았다. 예비 슬롯에서 듣던 수정본이 제 마커가 열리면 원본으로 끊겼다.
  - 읽지 못하는 marks.json을 치우면 지켜 둔 마커가 사라졌다. 저장이 멈춘 동안 엔진 실행이 시작됐다. 경고가 한 번만 떠서 그 뒤 바꾼 것이 저장된 것처럼 보였다(사라지지 않는 안내로).
  - AI 묶음의 ⌘Z 단계가 삭제 알림의 ⌘Z를 가로챘고, 알림의 "되돌리기"가 그 단계를 지웠다.
  - 3.0으로 적힌 slot과 1보다 작은 번호에서 엔진과 앱의 번호가 달랐다. 이런 사례를 골든 파일에 더했다.
  - 새 테스트는 고침을 되돌리면 실패하는지 하나씩 봤다.
  - 바깥 코드 검토 전에 더 고친 것: 저장된 번호도 너그럽게 읽는다("3"이나 2.5에 파일 전체를 버리지 않게. 내부 검토가 남긴 일). 분석 캐시를 24개에서 12개로 줄였다(3~4분 곡이면 파일마다 약 10MB). 디버그 `AFTERTAKE_ACTIVE`의 1~9는 `AFTERTAKE_SELECT_MARK` 뒤에 그 번호 키를 누른다(내부 검토가 남긴 일).
- 코드를 Codex, Grok, DeepSeek(앱 쪽), Qwen(엔진 쪽)에게 검토받았다. GLM은 두 번 모두 `invalid_native_completion`, Antigravity는 두 번 모두 5분 제한에 걸렸고, Devin은 살펴보겠다는 한 줄로 끝났다. Codex, DeepSeek, Qwen의 지적 중 29개(Codex 14, DeepSeek 12, Qwen 3)를 하나씩 코드와 재현으로 확인했다: 맞음 14, 일부 맞음 1, 아님 14. Qwen의 첫 지적(아래 "아니었던 것"의 첫째)은 이 29개에 들지 않았고, 코드에서 따로 아니라고 봤다. Grok의 답은 그 뒤에 왔다(셋 중 둘은 Codex의 것과 같았다).
  - 고친 것(새 테스트는 모두 고침을 되돌리면 실패하는 것을 봤다):
    - marks.json이 깨진 바로 뒤(다음 0.5초 확인 전)의 저장이 그 위에 썼다(Codex. 높음이라 했지만 바깥에서 파일을 깨야 하는 일이라 확인에서는 낮음~중간으로 봤다). 쓰기 전마다 다시 읽는다.
    - 대기 AI 마커에 만든 수정본이, 앱이 그 항목을 다른 마커에 합치면 마커 없는 수정본으로 떠돌았다(Codex 일부 맞음: 옛 빌드가 곡을 연 채 같은 자리에 M을 누르는 것처럼 좁은 경우에만 생긴다. Grok도 같은 것). `add_candidate`가 저장하는 잠금 안에서 다시 보고 그 마커로 보내며, 앱은 수정본이 붙은 항목을 합치지 않는다(⌘Z 다시 실행도). 설계 검토에서 Grok이 말한 "돌려준 id는 마커로"를 수정본이 있는 항목에만 받은 것이다. 대기 id로 한 비슷한 곳 찾기와 다른 반복 찾기는 옮기지 않고 합치기도 막지 않는다. 그 결과는 마커가 되지 않는 id 밑에 남아 합친 마커에서는 보이지 않는다(Grok 코드 검토. 고칠 때 수정본만 보기로 했다).
    - 다시 저장될 때 멈춘 동안 고친 메모·선택·삭제가 사라졌다(Codex). 세 갈래로 합친다(위 "저장 멈춤").
    - 키 없는 줄을 누른 뒤의 `` ` ``·R 요청을 먼저 읽힌 쪽이 지웠다(Codex). 마커를 열기만 해도 마지막으로 들은 수정본이 바뀌었다(Codex). 저장이 다시 되는 확인에서 AI 마커를 새 스템보다 먼저 받아, 스템 마커를 영영 거절했다(Codex).
    - `add_marks` 항목 중 null 하나에 MCP 인자 검사가 호출 전체를 거절했다(Codex). 앱이 읽지 못하는 대기 항목이 `get_marks`를 계속 깨뜨렸다(Codex). `get_project`가 열린 마커에 번호 둘을 줄 수 있었다(Codex).
    - `check_candidates`가 그사이 다시 만든 카드 수정본에 옛 파일의 점검 결과를 썼다(Codex. 이 변경 전부터 있던 문제). id와 파일이 같을 때만 쓴다.
    - Int 최댓값 근처의 번호에서 앱이 멈췄다(Codex. 손으로 고친 파일에서만). 두 쪽 다 거기서 번호를 멈춘다.
    - 10번부터의 카드 수정본 완성 알림에 번호가 없었다(Codex, Grok).
    - 저장 멈춤 알림과 삭제 알림이 목록의 마지막 줄을 가렸다(DeepSeek. 960×540 창에서 확인). 저장이 멈춘 동안 줄 세운 카드 렌더가 사라졌다(DeepSeek). AI 묶음의 다시 실행이 한 자리에 마커 둘을 만들 수 있었다(DeepSeek).
    - 그 뒤 직접 고친 것: 열 수 없는 곡을 고르면 보이던 곡이 닫힌 것으로 적혀 AI 마커를 받지 않았다(Grok. 새 project.json을 먼저 읽는다). 차이를 기다리는 전환이 원본도 기다린다.
  - 아니었던 것:
    - Qwen: 새 항목이 없으면 `add_marks`가 `data` 없이 멈춘다. `data`는 잠금 안에서 먼저 읽는다.
    - Qwen: `save_candidates`가 받은 목록을 바꿔 다른 호출에 번진다. 문서에 적은 대로 제자리에서 번호를 매기고, 프로젝트가 캐시를 두지 않아 번지지 않는다.
    - Qwen: 다른 마커의 후보를 바꿔 넣으면 번호 하나를 버린다. 정한 규칙대로이고(보여 준 번호는 다시 주지 않는다), 지금 부르는 곳에서는 일어나지 않는다.
    - Qwen: `find_mark`의 두 읽기 사이에 대기 마커가 사라진다. 읽는 순서가 막는다(강제한 타이밍 18가지와 14,164번 호출로 확인).
    - DeepSeek: 영수증을 쓰기 전에 저장이 멈춰 지운 AI 마커가 돌아온다. 받기와 쓰기 사이에는 멈출 틈이 없다(메인 액터에서 바로 쓴다).
    - DeepSeek: 같은 자리 규칙이 둘이다. 일부러다(위 "AI가 만든 마커").
    - DeepSeek: 곡 정보를 읽기 전에 대역 있는 AI 마커를 거절한다, 망가진 첫 항목이 뒤의 항목을 가린다, 기다리는 전환이 둘 생긴다, 예비 슬롯이 키가 읽히기 전에 비워진다, 옮긴 슬롯의 스펙트로그램이 빠진다. 모두 코드와 테스트로 보니 일어나지 않았다.
    - DeepSeek: `flush`가 곡이 열린 동안에도 불려 그 곡을 닫힌 것으로 적는다. `flush`는 앱을 끌 때와 다른 곡을 열 때만 불린다(열 수 없는 곡을 고른 경우는 위에서 따로 고쳤다).
    - DeepSeek: 코덱의 차이를 듣다 숫자 키를 누르면 수정본의 차이가 난다. 직접 고른 전환에서 차이 듣기가 이어지는 것은 정해진 동작이다(2026-11-16).
    - Codex: AI 마커의 쓰기가 실패해도 성공한 것처럼 보이고 다시 받지 않는다. 메모리가 기준이라 다음 저장이 마커와 영수증을 쓰고, 그때까지 항목은 ai_marks.json에 남아 다음에 열 때 다시 받는다. 실패를 조용히 넘기는 쓰기는 앱 전체에 원래 있던 것이다.
    - Codex: 0.1ms 반올림이 검사 결과를 바꾼다. 일부러이고, 엔진과 앱이 반올림한 값에 같은 답을 낸다.

2026-11-23 틱 소리와 처음으로. 사용자가 "특정 지점으로 곡을 옮겨서 시작할때랑 곡 끝날때 틱틱 튀는 경우가 있어", "재생 버튼 말고도 맨 왼쪽으로 보내버리는 버튼도 넣어줘."라고 했다.
- 까닭은 재생기였다. 재생과 이동이 소리 한가운데서 그대로 시작하고 멈췄고, 이동은 크로스페이드 없이 뛰었고, 소스는 끝에서 소리 한가운데로 끊겼고, 반복 이음새는 5ms 선형이었다. 11-22 「언제부터였을까」 끝 마커(3:29.18부터 끝까지, 마지막 화음 안. 그 자리 샘플이 −24.5 dBFS)에서 원본과 모든 수정본에 들리던 틱도 이것이었다. 반복을 꺼도 들렸고, 내보낸 완성본을 다른 재생기로 들은 사용자는 "안들리네 완성본에서는"이라고 했다.
- 고친 것: 위 "재생 엔진"의 끊기지 않는 재생과 듣는 위치. 처음으로는 재생 버튼 왼쪽의 버튼과 `Home`(위 "앱 화면"의 키). 고친 것들은 RenderTests에 재생 상태를 직접 돌리는 테스트로 남겼다(처음으로는 TransportTests).
- 첫 판을 DeepSeek과 Qwen이 봤다(DeepSeek은 두 번째 시도. 처음에는 묶음에 파일이 모자라다며 답하지 않았다).
  - 둘 다: 빠른 이동이 꼬리 하나를 덮어써 끊는다, 꼬리가 반복 구간을 넘어 읽는다, 꼬리가 지금의 탭과 스템으로 소리를 낸다, 장치 재시작이 무음에서 오르지 않는다. DeepSeek: 곡 끝에 닿는 반복이 끝 줄임과 이음새로 두 번 준다. 모두 뒤의 판에서 고쳤다.
  - 받지 않은 것:
    - 꼬리를 듣는 자리에서 시작하자(DeepSeek). 렌더 위치 앞까지는 이미 장치로 보낸 소리라, 꼬리는 그다음 프레임부터 이어야 이음매가 없다.
    - 아주 짧게 멈췄다 다시 재생하면 꺼졌다 다시 오른다(Qwen). 재생은 늘 무음에서 오른다.
    - 0:00을 품은 반복도 처음으로가 끄자(Qwen). 다른 이동과 같은 규칙으로 두었다.
    - 멈추면 재생 위치가 잦아드는 소리보다 먼저 뒤로 간다(Qwen). 멈춘 자리는 듣던 자리이고 다시 재생할 곳이라 그대로 두었다.
    - 렌더 콜백이 버퍼 내내 잠금을 쥔다(DeepSeek, Qwen). 원래 있던 구조로 두었다. Codex 3차가 잰 렌더 시간은 128프레임 스테레오, 스템 13개에서 p99 10µs(소리 하나)~46µs(다섯)였고, 버퍼는 2.67ms다.
  - 코드와 맞지 않았던 것: 꼬리가 곡 끝을 넘어 읽으면 튄다(Qwen, DeepSeek). 소스마다 마지막 10ms에 잦아들어서, 끝에 닿을 때는 이미 무음이다.
- Codex는 열네 번 봤다.
  - 1차: 빠른 이동이 들리는 꼬리를 덮어써 소리가 0으로 떨어짐, 꼬리가 진행 중이던 소스 전환과 반복 이음새를 빼고 소리 냄(원본으로 바꾸며 이동하는 마커 듣기에서도 생긴다), 30ms 반복의 이음새가 사라짐, 넓힌 이음새가 듣는 위치 오차를 두 배로 만들고 0초부터의 반복 시작으로 이동하면 감은 것으로 읽음, 끝 줄임이 곡 끝까지 가는 반복을 꺼뜨리고 같은 소리의 차이에 0.25를 냄, 재시작이 옛 페이드를 다시 냄. 처음으로 테스트가 타임라인 뷰 하나만 만들어 스크롤을 보지 않았다. → 꼬리 셋(아직 들리지 않으면 만들지 않음), 꼬리마다 자기 전환과 반복, 반복 길이의 1/4까지 줄이는 이음새와 스템의 이음새, 기준점으로 센 듣는 위치, 반복 끝까지 가는 소스는 끝 줄임 없음, 두 쪽이 다 있는 곳의 차이는 그대로, 재시작 때 꼬리 비우기, 타임라인 전체를 띄운 처음으로 테스트.
  - 2차: 재생 위치 뒤에 반복을 걸면 꼬리가 새 소리로 바뀜(0.8 → 0.2 한 샘플), 차이 탭이 끝에서 튐(0.5 → 0), 네 번째 이동이 들리는 꼬리를 밀어냄, 첫 감기의 듣는 위치, 멈춘 동안의 재시작이 옛 꼬리를 남김, 같은 자리로의 이동이 소스 전환 페이드를 끊음. → 꼬리가 자기 탭·전환·반복·이음새를 가짐, 새 반복으로 이동한 뒤 반복을 바꿈, 빼고 나서 줄이는 차이, 꼬리 넷, 기준점부터 간 길로 센 듣는 위치, 멈춘 동안에도 꼬리 비우기, 같은 자리 이동은 아무것도 안 함.
  - 3차: 그 자리에서 반복을 바꾸면 튐(곡 끝에 닿는 반복을 끄면 0.8 → 0.125), 꼬리가 슬롯 번호로 소리를 찾아서 슬롯이 비면 0이 되고 음량 맞춤도 닿음, 반복 끝에 놓인 기준점이 시계를 깸(멈춘 자리 9,130, 들린 곳 1,610), 같은 반복을 다시 걸면 지연 기록을 버림, 다섯 번째 이동이 들리는 꼬리를 끊음. → 그 자리의 반복 바꾸기도 꼬리로, 꼬리가 소리와 이득을 쥐고 끝난 꼬리는 잠금 밖에서 놓기, 반복 끝이나 그 뒤의 기준점은 반복 머리 다음으로, 같은 반복은 무시, 꼬리 여섯.
  - 4차: 둘은 회귀였다. 뒤쪽 반복으로 바꾸면 옛 반복에서 시작함(1~2초 반복을 4~5초로 바꾸면 1.01초부터. 2차에서 정한 "새 반복으로 이동한 뒤 반복을 바꿈"의 이동이 아직 옛 반복 안이라, 3차의 "반복 끝 뒤의 자리는 머리 다음으로"가 4초를 옛 반복의 머리로 읽음), 선택 반복 너머를 클릭하면 클릭한 자리를 잃음(앱이 선택을 지우고 이동한 뒤에야 반복을 꺼서, 이동이 옛 반복의 머리로 읽힌 채 남음). 그 밖에: Debug 빌드의 렌더 콜백이 버퍼마다 클로저를 할당, 그 자리에서 반복을 바꾸면 듣는 위치가 출력 지연(50ms)만큼 앞서 가고 그때 멈추면 아직 나지 않은 자리에 섬, 꼬리가 살아 있는 스템 소리와 섞기를 읽음(솔로 중 멈추고 스템을 다시 읽어 슬롯이 비면 무음), 마지막 소스를 비우면 꼬리가 끊긴 채 멈췄다가 새 소스에 다시 남, 꼬리 여섯이 다 차면 일곱 번째 이동이 들리는 꼬리를 끊음(64프레임 간격에 0.0069), 밀려난 꼬리가 잠금 안에서 PCM을 마지막으로 놓을 수 있음. → 이동할 자리는 이동 때 읽지 않고 그대로(반복 끝 뒤의 자리는 듣는 위치를 셀 때만 머리로 읽음), 반복 바꾸기는 잠금 한 번에: 옛 반복으로 꼬리, 새 반복, 재생 위치가 밖이면 새 반복의 시작으로(`changeLoop`. 2차의 "이동한 뒤 반복을 바꿈"을 대신함), 렌더에서 클로저 빼기, 그 자리의 반복 바꾸기는 지금 듣는 자리부터 세기, 꼬리가 스템 PCM·계수·바탕도 쥠, 살아 있는 소스가 없어도 꼬리는 끝까지, 여섯이 다 들리면 더 작은 쪽(가장 작은 꼬리나 새것)이 비킴, 밀려난 꼬리는 따로 두었다가 잠금 밖에서 놓기.
  - 5차: 클릭이 아직 옛 반복에 떨어짐(앱이 이동과 반복 끄기를 따로 해서 그사이 렌더가 돌면, 10,000~20,000 반복에서 30,000을 클릭해도 10,736이 나고 듣는 위치는 30,256), 감긴 소리가 출력에 닿기 전에 반복을 끄면 듣는 위치와 멈춘 자리가 틀림(10,600이 날 때 20,120), 꼬리의 스템 계수가 살아 있는 섞기와 저장소를 같이 써서 렌더 스레드가 할당, 꼬리 자리가 다 차면 아직 단차(0.0138). → 반복 밖으로의 이동은 같은 잠금 안에서 반복도 끔(반복 끝은 안으로. 앱의 닫힌 범위처럼 머리로 감김), 그 자리의 반복 바꾸기는 출력에 남은 소리를 옛 반복·옛 기준점·그 뒤 프레임 수로 세고 지연이 지나면 바꾼 때의 렌더 위치부터(`along` 한 함수가 둘 다 셈), 꼬리의 스템 계수와 PCM 목록은 메인 스레드에서 복사, 꼬리 여덟(64프레임 간격, 초당 750번의 이동에도 들리는 꼬리를 밀어내지 않음), 끝난 꼬리는 잠금 밖에서 놓도록 돌려받기, 소스도 꼬리도 없는 재생은 멈춤.
  - 6차: 반복을 끄면 듣는 위치가 소리보다 약 198ms 앞섬(반복 끝으로 이동하고 256프레임 뒤에 끄면 10,736이 날 때 20,256. 옛 이동의 기준점을 끈 반복으로 셈. 멈추면 그 자리에 섬), 클릭이 아직 옛 반복으로 감기거나 재생이 멈춤(앱이 선택을 먼저 지우고, 반복 밖 이동은 재생기에 넘기기 전에 반복을 끔. 곡 끝까지 가는 반복이면 그사이 렌더가 곡 끝에서 멈춤), 앱이 이동한 뒤에 음량 맞춤 이득을 재서 써서 오르는 소리의 크기가 한 걸음에 바뀜. → 재생 중의 반복 바꾸기는 모두(이동 바로 뒤에도) 출력에 남은 소리를 옛 길로 셈, 앱의 이동은 자리와 반복을 잠금 하나로 넘김(`Player.seek(_:loop:)` = 반복 바꾸기 뒤 이동. 그동안 앱의 반복 적용은 재생기를 건드리지 않음), 듣는 슬롯은 새 이득으로 전환 길이만큼 미끄러짐(나머지 슬롯은 바로, 꼬리는 쥔 이득 그대로. Codex는 이득을 이동 전에 재서 같은 잠금에 넣자고 했다).
  - 7차(계획한 마지막 판이라, 남은 것을 들릴 법한 순서로 물었다): 전환·R·이동이 나가는 쪽 크기를 바꿈(A/B에서 0.5 → 0.25, 미끄러지는 중에 멈추면 0.2625 → 1.0. 미끄러짐은 정한 걸음이라 1에서 4로 갈 때 전환 길이에 2까지만), 솔로·뮤트한 스템에서 R을 누르면 나가는 쪽이 원곡으로 튐(0.1 → 0.5), 듣던 수정본의 새 렌더가 다음 샘플부터 바뀜(0.2 → 0.8), 겹친 마커를 열면 옛 반복으로 감김(마커 열기는 아직 이동과 반복을 따로), 지연 안에 반복을 두 번 바꾸면 멈춘 자리가 틀림(19,700 → 10,680), 소리를 읽기 전에 누른 재생이 사라짐. 둘째와 셋째는 이 변경 전부터 있었고, 첫 셋은 변경을 막을 만하다고 했다. → 전환 때 나가는 쪽 크기를 얼리고 들어오는 쪽은 자기 크기로, 듣는 슬롯의 이득은 지금 크기에서 새 값으로 전환 길이 동안 선형으로(꼬리는 지금 크기와 얼린 크기를 쥠), 스템을 전환의 양쪽에 따로 섞음(꼬리도), 듣는 소리의 새 오디오는 옛 소리를 같은 자리의 꼬리로, 마커 열기·단어 반복·코덱 넘친 곳·줄 듣기도 자리와 반복을 함께, 듣는 위치는 렌더 프레임 시계로 센 토막들을 거슬러(재생과 이동은 새로 시작, 재생 중 반복 바꾸기마다 하나 더함), 소리 전에 누른 재생은 눌린 채 기다림.
  - 8차(확인): 재생 중인 수정본의 마커를 열면 예비 슬롯에서 숫자 키 슬롯으로 옮기며 이득을 다시 재서 이동의 꼬리가 새 크기로 시작함, 마커를 열 때 옛 수정본 → 원본 → 고른 수정본으로 한 번에 두 번 바뀌면 두 번째가 첫 섞임을 버려 원본으로 끊김, 스템이 아직 튐(R이 솔로를 바로 풀어 나가는 쪽 계수가 원곡으로 돌아가는 중이라 5ms 동안 0.10 → 0.20 → 0.10), 새 반복이 이미 재생을 요청한 자리에 두면 이동이 일찍 끝나 기준점을 잡지 않음(지연 동안 듣는 위치가 옛 반복으로 돌아가고, 바로 멈추면 옛 자리에 섬), 지연 안에 여덟 번 바꾸면 아직 들리는 토막을 버림, 렌더한 소리로 5ms 사이에 반복을 두 번 바꾸면 같은 소리여도 약 3dB 꺼짐, 원본보다 다른 파일이 먼저 읽히면 눌린 재생이 그 길이로 무음 속을 나아감(원본이 늦게 시작하거나 오기 전에 멈춤). 새 오디오 바꿔 넣기는 맞다고 했다. → 옮길 때 듣던 크기를 가져가 새 슬롯 크기로 미끄러짐, 렌더되기 전의 전환 위 전환은 바꿔치기하고 페이드 중의 전환은 지금 섞임을 꼬리로, 나가는 쪽은 전환 때의 스템 섞기를 지킴(꼬리도), `Player.seek(_:loop:)`는 새 반복이 그 자리에 둬도 기준점을 잡음, 한 렌더 프레임의 토막은 하나로 치고 다 들린 토막만 버림, 그 자리의 반복 바꾸기는 지금 들리는 것이 바뀔 때만 건넘(재생 위치가 어느 쪽 반복의 이음새나 소스 끝 근처일 때), 재생은 듣는 탭에 소리가 있을 때까지 시계를 멈추고 기다림.
  - 9차(마지막 확인으로 보냈다): 여섯을 재현했다. R을 듣다 다른 곳 듣기로 옮길 때 전환과 이동이 다음 렌더 전에 함께 오면 이동의 꼬리가 떠난 자리의 원본을 냄(R과 새 자리가 모두 무음이어도 0.416), 렌더가 마지막 이음새 프레임에서 끝난 바로 뒤에 반복을 끄거나 늘리면 감기 직전인 것을 놓쳐 튐(0.20 → 0.80), 짧은 완성본이 먼저 읽힌 채 재생을 누르면 완성본 끝 뒤의 자리가 0:00으로 돌아가 원본이 처음부터 시작함, 반복 없이 멈춘 동안 R을 고르고 재생하면 원본이 잠깐 남(같은 수정본이어도 약 −23 dBFS), 기다리던 R의 수정본이 하나뿐인 스템을 뮤트하는 중에 들어오면 나가는 쪽이 얼린 섞기를 버리고 원본을 잠깐 냄, 반복의 끝을 끌 때 건너는 중에 또 바꾸면 오르는 소리가 다시 시작하고 꼬리는 따로 잦아들어 지속음이 2.9dB 꺼짐(256프레임 사이의 두 번). → 하나씩 막지 않고 모형을 바꿨다(위 "재생 엔진"): 이동·반복 바꾸기·새 오디오·전환 도중의 전환이 남긴 꼬리와 살아 있는 길의 몫이 더해서 1(새 꼬리는 살아 있는 길의 몫을 가져가고, 살아 있는 길은 꼬리가 잦아드는 만큼 오름), 재생을 누른 뒤의 오름은 재생 전체에 곱함, 멈춤의 꼬리는 재생 밖, 꼬리는 전환의 섞임을 얼림(렌더되지 않은 전환이면 나가는 쪽만), 멈춘 동안의 전환은 바로, 나가는 쪽은 스템을 섞을지도 전환 때 정함, 반복 바꾸기는 다음에 읽을 프레임을 두 반복으로 비교, 곡 끝 뒤의 처음부터는 듣는 탭의 소리가 있을 때만, 재생 중에 듣던 슬롯이 비어도 꼬리로. 여섯을 재현한 테스트는 예전 코드에서 실패하고(0.416, 0.6, 0.357 …) 지금은 통과한다.
  - 10차(확인): 셋. R을 듣다 다른 곳 듣기를 누르면 앱의 탭 바꾸기와 이동이 잠금을 따로 잡아, 그사이 256프레임 렌더 하나가 옛 자리의 원본을 끝까지 올림(9차 테스트는 둘을 잠금 하나로 묶었다), 곡을 읽는 중에 곡 끝에서 누른 재생은 처음으로 돌아가지 않고 소리가 들어오자마자 끝에서 멈춤, 솔로하고 멈춘 채 R을 고르고 재생하면 R을 듣는 동안 스템 섞기가 그대로라 R을 끌 때 옛 스템이 솔로의 4분의 1까지 돌아옴. → 다른 곳 듣기와 마커 열기는 이동한 뒤에 탭을 바꿈, 눌린 재생은 듣는 탭의 소리가 들어올 때 처음으로 돌리기와 기준점을 정함, 스템 섞기는 재생 중이면 무엇을 듣든 옮겨 가고 멈춘 동안이면 바로.
  - 11차(확인): 셋. 다른 데를 듣다 열린 마커의 줄을 누르면 반복을 다시 걸기 전에 탭부터 바뀌어 그 다른 곳이 잠깐 남, 이동한 뒤 바꾸면 음량 맞춤으로 키운 수정본이 새 자리에서 옛 크기로 남(+12dB면 0dBFS를 넘음), 곡 끝 재생이 아직 무음(초로 오간 곡 끝이 한 프레임 모자라고, 더 긴 수정본이 있으면 그 끝까지 무음), 기다리는 재생에 건 솔로가 처음 몇 ms 전체 소리와 섞임. → 바꾸기·반복·이동을 잠금 하나로(`Player.seek(_:loop:tap:)`, 앱의 `moving`. 마커 열기, 다른 곳 듣기, 코덱의 넘친 곳, 열린 마커로 돌아오는 줄), 초는 가장 가까운 프레임으로, 처음부터 돌리기는 듣는 탭의 끝으로, 기다리는 재생이 정해질 때 스템 섞기를 바로 맞춤(기다리는 동안의 변경도 바로).
  - 12차(확인): 11차의 셋은 맞다고 했고, 셋을 더 들었다. 음량 맞춤이 켜진 채 다른 크기의 구간에 있는 코덱의 넘친 곳을 누르면 바꾸기와 이동이 새 크기를 재기 전에 들어가 새 소리가 옛 크기로 시작함, 반복이 꺼진 채 마커 끝 근처에서 비교 줄을 누르면 렌더는 마커를 지났는데 화면 위치는 아직 안이라 탭이 바깥에서 바뀐 뒤 반복이 따로 되돌림(키 없는 수정본을 바꿔 읽는 동안에도 떠나는 자리에서 원본이 남), 새 반복의 이음새 바로 앞에서 그 구간을 누르면 새 반복을 먼저 넣고 이동의 꼬리를 떼어 꼬리가 새 반복의 머리를 한 번 더 냄. → 새 자리의 크기를 먼저 재서 바꾸기·이동과 함께 넣음(꼬리가 옛 크기를 가져간 뒤), 열린 마커로 돌아오는 줄은 반복만 바꾸기와 함께 넘기고 옮길지는 재생기가 렌더 위치로 판단, 키 없는 수정본을 읽는 동안은 그 마커에서 원본, 이동의 꼬리는 반복을 바꾸기 전에 뗌.
  - 13차(마지막 확인으로 보냈다): 셋. 둘은 12차의 고침이 만든 회귀였다. 열린 마커로 돌아오는 줄이 반복에만 기대어, 반복이 걸리지 않는 20ms 이하 마커에서는 클릭한 자리에서 탭이 바뀜, 바꾸기가 없을 때의 이동은 새 자리의 크기를 나중에 넣어(음량을 맞춘 완성본이나 코덱을 들으며 마커를 열 때) 새 구간이 옛 크기로 나서 넘칠 수 있음. 그리고 키 없는 수정본을 누르면 읽기도 전에 지금 소리로 마커로 옮기고, 읽기가 실패해도 마커 반복이 남음. → `Player.returnTo`(짧은 구간은 그 시작으로 옮김), 바꾸기가 없을 때도 이동과 크기를 잠금 하나로(클릭도), 키 없는 수정본은 듣던 예비 슬롯을 바꿀 때가 아니면 먼저 읽기만 함.
  - 14차(이 고침이 만든 회귀만 확인): 둘. 크기를 동작 앞에서 미리 재서, 반복 없이 마커를 열 때 예비 슬롯에서 듣던 더 작은 수정본이 숫자 키로 옮겨 간 뒤 그 키의 옛 값으로 덮임(음량 맞춤이 풀린 크기로 남), 키 없는 수정본을 읽는 동안 곡이 끝나고 다음 전송 틱 전에 읽기가 끝나면 화면의 재생 상태가 아직 재생이라 다시 재생하지 않음(이전 판에도 있던 것). → 크기는 이동을 넘기는 순간 그때의 슬롯으로 잼, 듣기 동작은 재생기의 실제 상태로 재생 여부를 정함(`playIfStopped`). 둘 다 테스트로 확인했고(앞의 것은 예전 코드에서 1.0, 지금 2.0), 15차 확인은 보내지 않았다.
- Grok은 10차 판을 따로 봤다. 겹치는 페이드의 몫 모형이 맞고, 9차의 여섯이 하나씩 막은 것이 아니라 모형으로 닫혔으며, 평소 쓰임에서 들릴 것은 없다고 했다. Codex가 10차와 11차에 찾은 것(앱이 탭 바꾸기와 이동을 따로 부르는 순서, 곡 끝 프레임, 기다리는 재생의 스템)은 짚지 않았다. 재생기 바깥이거나 가장자리라서다.

2026-11-25 비트부터. 설계를 Codex, Grok, Antigravity, DeepSeek, Qwen에게 물었다(`.omc/research/beat-first/design-brief.md`).
- 모두 같은 의견:
  - 소리는 앱(Swift) 한 곳에서 만든다. 엔진은 읽기만 한다.
  - 코드는 구간의 마디마다 정한다.
  - 비트는 별도 프로젝트이고, 뽑은 곡은 각각 보통 곡 프로젝트가 된다.
  - 되돌리기와 바로 들리는 시작용 비트를 둔다.
  - 곡을 뽑을 때의 비트를 얼려 둔다.
  - Sounds는 잘라 쓰기와 루프 그대로 둘 다 하고, 이름 추측은 들어 보고 고르게 한다.
- 갈린 것:
  - 재생: DeepSeek, Qwen, Codex, Grok은 미리 렌더한 곡 전체를 곡 재생기로 듣자고 했고, Antigravity는 비트 전용 실시간 재생기를 두자고 했다. → 소리는 미리 만들고 섞기만 실시간으로 한다(위). 넷이 걱정한 것은 렌더 콜백 안의 합성과, 듣는 길과 저장하는 길이 달라지는 것이었다. 합성은 빌드 큐에서 하고 저장도 같은 재생기를 돌려서 둘 다 피했다.
  - 반복 이음새: Antigravity와 Codex는 곡 재생기의 10ms 이음새가 첫 박을 당긴다고 했고, Grok은 첫 판에는 괜찮다고 했다. → 정확한 프레임에서 감는다.
  - 구간 복제: Antigravity, Codex, DeepSeek, Qwen은 따로 고치게, Grok은 연결해 두게 하자고 했다. → 따로.
  - 비트를 얼마나 따를지: 슬라이더(DeepSeek), 0.85로 고정(Qwen), 3단계(Antigravity), 강도 손잡이(Codex), 방식만 고르게(Grok, "슬라이더는 거짓말"). → 2단계 곡 뽑기 패널에서 3단계로.
  - 앱 없이 렌더하는 CLI: 지금(Qwen, Antigravity), 필요할 때(Codex, DeepSeek), 필요 없음(Grok). → 미룬다.
- 받은 것:
  - 칸마다 정한 사람 손맛(Antigravity, Codex, Grok).
  - 숨은 필인 없이 모두 칸에 보이게(Grok).
  - 구간 이름은 곡 화면의 말로, 스윙은 3단계로(Grok).
  - 코드를 고르면 소리가 나게(Grok, Antigravity).
  - 베이스 근음을 낮은 창에서 가장 가까운 음으로(Grok).
  - 템포를 바꿀 때 재생 위치를 같은 박 자리로(Codex, Grok).
  - 건반과 베이스도 구간에서 뺄 수 있게(Grok, Antigravity).
  - 비트 파일 이름에 소리 판을 넣기(Antigravity, DeepSeek).
- 받지 않은 것: 시험 비트의 코드가 키 하나에 들지 않아 고르는 창에서 막힌다(DeepSeek). Dm9, G13, Cmaj9, Am9는 모두 C장조 안이다. 그래도 다른 코드를 넣는 길은 두었다.
- 구현 뒤 코드 리뷰(DeepSeek, Codex, Grok). 고친 것은 모두 테스트를 붙였다(고치기 전 코드에서 실패하는 것을 확인).
  - 반복 첫 박(DeepSeek, Codex): 사람 손맛이 구간 첫 박을 구간 시작보다 앞으로 당기면, 그 구간을 반복할 때마다 첫 박이 빠졌다. → 구간 시작 앞으로는 당기지 않는다.
  - 아직 없는 구간(DeepSeek, Codex): 막 추가한 구간에서 처음으로나 두 번 누르기를 하면, 재생 중인 스냅숏에 아직 없는 구간 번호로 읽어 앱이 멈출 수 있었다. → 재생 중인 비트에서 id로 찾는다.
  - 읽은 값(Codex): beat.json의 템포 0은 계산을 멈췄고, 0마디 구간은 오디오 잠금 안에서 빈 반복을 돌았다. → 읽을 때 값을 범위 안으로 맞춘다. 빈 반복은 받지 않고, 렌더는 앞으로 못 가면 멈춘다.
  - 재생 표시(Codex): 첫 빌드 전에 누른 재생은 소리가 없는데 재생 중으로 보였다. → 빌드가 들어오면 재생한다. 장치가 바뀌면 그 자리에서 이어 간다.
  - get_beat(Codex):
    - 비트 파일을 저장한 뒤 템포를 바꾸면 옛 WAV에 새 박자를 붙였다. → 파일마다 지금 비트인지(`current`) 알리고, 아니면 그때의 박자와 구간을 준다. 사본이 없는 WAV는 내놓지 않는다.
    - 실제로 안 나는 드럼, 건반, 베이스를 적었다. → 구간이 닿는 패턴 마디와 쉬지 않는 코드로만 본다.
    - 읽지 못하는 beat.json 하나가 list_projects 전체를 깨뜨렸다. → 그 비트만 `unreadable`로 표시한다.
  - 구간 맞바꾸기(Codex): 길이가 같은 두 구간을 맞바꾸면 재생 위치가 다른 구간으로 넘어갔다. → 구간 순서가 바뀌어도 재생 위치를 옮긴다.
  - 다른 구간을 두 번 누르기(Codex): 그 구간의 첫 박이 두 번 날 수 있었다. → 반복과 위치를 한 번에 바꾼다.
  - 킥 끝의 딸깍(Codex): 킥이 0.5초 끝에서 약 1/4 크기로 끊겼다. → 드럼은 마지막 15ms에 걸쳐 0이 된다.
  - 끝의 무음(Codex): 로파이 비트 끝에 3초 무음이 붙었다. → 마지막 소리가 끝나는 곳까지만 쓴다.
  - 빠른 드래그(Codex): 칸을 건너뛰었고, 짧은 세기 끌기는 세기를 바꾸지 않았다. → 지나간 칸을 모두 칠하고, 문턱을 넘는 순간부터 세기를 바꾼다.
  - 곡 가져오기(Codex): `--force`가 같은 이름의 비트를 덮었다. → 비트가 쓰는 이름이면 거절한다.
  - 이름 앞 `-`(Codex): 새 비트가 만들어지지 않았다. → `--`를 붙여 넘긴다. 비트 화면에도 앱 알림을 보인다.
  - 미리 듣기 크기(Grok): 전체 음량을 두 번 곱해 비트보다 4.7 dB 작았다. → 비트와 같은 크기로 낸다.
  - 스윙 바꾸기(Grok): 재생 중에 스윙이나 사람 손맛을 바꾸면 방금 친 소리가 다시 나거나 빠졌다. → 소리마다 줄과 16분 자리로 알아보고 한 번만 낸다.
  - 킥과 베이스(Grok): "킥 따라" 베이스가 킥과 최대 12ms 어긋났다. → 같은 칸이면 같은 만큼 흔든다.
  - 줄인 반복(Grok): 반복을 줄여 재생 위치가 밖에 남으면, 울리던 소리가 첫 박 위에 그대로 겹쳤다. → 이동과 같은 10ms 페이드를 쓴다.
  - 저장 실패(Codex, Grok): 실패를 알리지 않았다. → beat.json 저장이 실패하면 알리고 다음 편집 때 다시 저장한다. 비트 파일은 WAV와 사본이 다 써져야 성공이다.
  - 그 밖:
    - 미리 듣기 소리가 다 끝나야 메모리가 한꺼번에 풀렸다(DeepSeek, Codex). → 하나씩 푼다.
    - 소리 자리가 꽉 차면 새 소리를 버렸다(DeepSeek). → 줄어드는 소리의 자리를 쓴다.
    - 읽지 못한 비트로도 비트 파일을 저장할 수 있었다(DeepSeek).
    - 닫은 뒤 늦게 온 빌드를 넣었다(DeepSeek).
    - 멈춘 자리 표시가 출력 지연만큼 앞 마디를 보였다(Codex).
- 받지 않은 것:
  - 멈추는 중에 다시 재생하면 소리가 사라진다(DeepSeek). → 줄던 소리는 계속 줄고 그 자리의 소리가 들어와 이어진다.
  - 드래그 중의 되돌리기가 한 동작을 둘로 나눈다(DeepSeek). → 드래그하면서 ⌘Z를 누를 때만 생겨서 그대로 둔다.
  - DeepSeek이 스스로 거둔 열한 가지.
- 남은 것:
  - 앱을 끌 때 beat.json 저장이 실패하면 그 편집은 남지 않는다. 앱 전체의 저장과 같다.
  - 리뷰 뒤 고친 것은 다시 리뷰받지 않았다.

## 워크벤치 디자인 사양 (v3 하이브리드, 2027-01-01)

평면 단색(`#FFFFFF`/`#1C1C1E` 4중 동일 표면)과 상단 바·우측 패널 과밀을 해소하기 위해 확정된 곡 편집 워크벤치 사양이다. 시안 C(프레임·상단 바·좌측 레일)와 시안 A(우측 인스펙터 카드), 시간축 고정 6축 리사이즈를 결합한다.

### 1. 3단 톤 표면 팔레트 (Light / Dark)

- **Shell & Chrome (Option C):** `canvas` `#ECEEF2 / #17181C`, `surface` `#E6E9EF / #1D1F24`, `railBg` `#E8EBF0 / #1B1D22`, `lcd` `#DFE3EB / #131418`, `lcdEdge` `#CBD0DB / #2C2F38`.
- **Recessed Audio Bay:** `lane` `#FFFFFF / #101114`, `gutterBg` `#F8F9FB / #17181D`, `hairline` `#DDE0E7 / #292C35`, `line2` `#EBEEF3 / #1F2128`.
- **Elevated Inspector (Option A):** `panel` `#F5F6F9 / #1C1E23`, `cardBg` `#FFFFFF / #24262D`, `cardEdge` `#E2E5EC / #323640`, `well` `#E5E8EE / #262930`, `segOn` `#FFFFFF / #393D47`, `shadow` `rgba(16,24,40,0.06) / rgba(0,0,0,0.28)`.
- **Semantic Accents (3색 절제):** 소리/선택/활성 `waveNow` `#3B63C8 / #80A0F4`, 대기 마커/경고 `markTone` `#D45249 / #FF7C72`, 주 실행 버튼 `ink` `#171A21 / #F1F3F7`, 보조 텍스트 `sub` `#5C6473 / #8D94A3` (보조 상태: `positive` `#1A7A4E / #58C993`, `caution` `#96570C / #F0AB58`). 투명 배경은 `clear` 토큰을 사용한다.
- `app/Sources/AfterTake/UI/Theme.swift`가 단일 진실이며, `ios/Sources/AfterTakeiOS/UI/StudioTheme.swift`와 `windows/WinUI/Themes/ThemeResources.xaml`(`scripts/export-winui-theme.py`)이 항상 1:1 일치한다.

### 2. 3컬럼 워크벤치 구조

- **상단 바 (54pt–56pt, Option C):** 왼쪽 `곡 목록` + 2줄 곡 제목/포맷(`48 kHz · 24-bit · 길이`), 중앙 리세스드 LCD 캡슐(처음·재생·반복·시계/구간·L/R 미터·속도), 오른쪽 활성 단축 칩·`원본 | 수정본`·되돌리기·`⋯`(레이아웃 크기 초기화 포함)·`고친 곡 저장…`.
- **좌측 모드/레이어 레일 (64pt, Option C):** 우측 탭과 중복되지 않게 역할 분리. 상단은 **타임라인 레이어 토글**(`정밀`, `스펙트럼`, `스템`, `가사`), 하단은 **앱 유틸리티**(`AI`, `문의`, `설정`).
- **중앙 오디오 베이:** 모든 레인이 동일한 좌측 거터(`gutter`)와 단일 수직 플레이헤드를 공유해 시간축 정렬 오차 `0px`를 유지한다. 가사 칩은 다음 구절 시작점 기준 `maxWidth` 클램프로 겹침을 방지한다.
- **우측 인스펙터 (Option A, 기본 364pt):** 상단 단일 세그먼트 탭(`마커 N` · `곡 점검` · `완성본`), 여유로운 2줄 엘레베이티드 마커 카드(`cardBg` + `cardEdge` + 미세 그림자), 호버 시 삭제 아이콘, 하단 고정 결정 바.

### 3. 6축 실시간 리사이즈 및 영속성 계약

Swift(`TimelineView.swift`), Rust(`windows/core/src/layout.rs`), C#(`windows/WinUI/Core/TimelineLayout.cs`)의 기본 레이아웃 상수 16개는 그대로 유지하고, 선택적 override 속성으로만 동적 크기를 적용한다.

| 축 | 범위 (pt/px) | 기본값 | 조작 및 초기화 |
|---|---|---|---|
| 좌측 거터 폭 (`gutter`) | `148–280` | `196` | 헤더측 경계선(`x < gutter`) 드래그 · 더블클릭 초기화 |
| 우측 패널 폭 (`inspector`) | `328–460` | `364` | 인스펙터 좌측 경계선 드래그 · 더블클릭 초기화 |
| 곡 전체 높이 (`overview`) | `48–220` | `120` (상한: 창 높이−`detailMinRoom`) | 하단 경계선 드래그 · 더블클릭 초기화 |
| 파형 높이 (`wave`) | `64–300` | `136` / `260` | 거터 내 하단 경계선 드래그 · 더블클릭 초기화 |
| 스펙트로그램 높이 (`spectro`) | `90–max(380, 가용 높이)` (비교 2단 하한 `180`) | `140` / 가용 높이 | 거터 내 하단 경계선 드래그 · 더블클릭 초기화 |
| 스템 행 높이 (`stemRow`) | `26–84` | `48` / `36` / `26` | 거터 내 스템 행 하단 경계선 드래그 · 더블클릭 초기화 |

- Mac은 `UserDefaults`(테스트/디버그 실행 제외), Windows는 `preferences.json`(`AppPreferences.cs`)에 저장한다. `⋯ → 레이아웃 크기 초기화`로 6개 축을 일괄 복원한다.
