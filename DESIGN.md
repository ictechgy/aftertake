# SongStudio 설계 (v0)

Suno로 만든 곡을 다듬는 macOS 앱이다. 나중에는 작곡과 편집으로 넓힌다. songpipe(대화로 기획, Suno 생성, 가사 영상, 업로드)의 "다듬기" 단계를 맡는다.

## 풀려는 문제 (2026-11-10 「미완의 궤도」에서 겪은 것)

1. **위치 짚기.** 사용자가 "「어느새」의 「어」 앞 「칙」"이라고 말하면 Claude가 파형만 보고 짐작했고, 두 번 틀렸다. Suno Studio의 시계는 다운로드 파일보다 약 2.3초 앞섰다.
2. **비교.** 후보마다 HTML 비교 페이지를 만들었다(8번). 고를 때마다 말로 전해야 했다.
3. **강도 조절.** "약하게, 세게" 같은 선택 하나에 대화가 한 번씩 오갔다.
4. Suno의 구간 다시 만들기와 이어 만들기는 멜로디를 바꿨다. 멜로디를 지키는 로컬 처리가 통했다.

## 구조

```
┌──────────── SongStudio.app (SwiftUI + AppKit) ────────────┐
│ 타임라인: 파형·스펙트로그램(vDSP)·단어 가사·짚은 구간     │
│ 재생: AVAudioSourceNode 하나가 소스들을 직접 섞는다       │
│       같은 프레임을 읽고, 전환은 5ms 크로스페이드 → 즉시 A/B │
│ 프로젝트 폴더를 0.5초마다 확인해 바뀐 파일을 다시 읽음      │
└───────────────┬───────────────────────────────────────────┘
                │ 파일 (프로젝트 폴더가 유일한 진실)
┌───────────────┴───────────────────────────────────────────┐
│ engine/ (Python, uv): songstudio-engine                    │
│  - import: songpipe 곡 폴더 → 프로젝트(사본)              │
│  - mcp: stdio MCP 서버. Claude Code가 띄운다              │
│  - (다음 단계) 처리 체인 렌더: songpipe와 실험 코드 재사용 │
└────────────────────────────────────────────────────────────┘
```

- 앱과 MCP 서버는 서로 직접 통신하지 않는다. 같은 프로젝트 폴더의 파일을 읽고 쓴다. 앱이 꺼져 있어도 Claude는 짚은 표시를 읽을 수 있다.
- 파일마다 쓰는 쪽을 하나로 정해 충돌을 피한다. `marks.json`과 `session.json`은 앱이 쓰고, `candidates.json`과 `candidates/`는 엔진이 쓴다. 쓰기는 임시 파일에 쓴 뒤 rename한다(원자적 교체).

## 프로젝트 폴더 (`songstudio/projects/<slug>/`, git 제외)

| 파일 | 쓰는 쪽 | 내용 |
|---|---|---|
| `project.json` | 엔진(import) | `{schema_version, title, slug, audio, sample_rate, channels, duration, source: {song_dir(절대 경로), audio, imported_at}}` |
| `audio.wav` | 엔진(import) | 원본 사본. 앱의 시간축은 이 파일 기준이다 |
| `lyrics.json` | 엔진(import) | `{schema_version, source: "suno"|"whisper"(+"+lrc"), lines: [{text, start, end, words: [{w, s, e, est}]}]}` |
| `marks.json` | 앱 | `{schema_version, marks: [Mark]}` |
| `app.json` | 앱 | `{schema_version, lyrics_offset}`: 가사 전체를 당기거나 미는 초 |
| `session.json` | 앱 | `{schema_version, pid, playhead, selection: {start,end}?, active_source, loop, updated}` |
| `candidates.json` | 엔진(MCP) | `{schema_version, candidates: [Candidate]}` |
| `candidates/<id>.wav` | 엔진(MCP) | 원본과 같은 시간축(같은 0초, 같은 템포)의 전체 길이 파일. 끝 처리는 더 길어도 된다 |
| `work/` | 엔진(MCP) | `extract_region`이 자른 구간 파일 |
| `.cache/` | 앱 | 소스별 float32 원시 PCM(mmap용), 스펙트로그램 |

**Mark**: `{id, start, end, kind, note, amount, keep, anchor, status, chosen_candidate_id, created, updated, requested?}`
- `start == end`이면 점 표시다(「칙」 같은 짧은 소리).
- `kind`: `noise`(잡음), `beat`(박자), `melody`(멜로디), `ending`(끝), `other`.
- `amount`: `soft` | `normal` | `hard`. 얼마나 세게 고치길 원하는지.
- `keep`: 바꾸면 안 되는 것. 기본 `["melody", "timing"]`.
- `anchor`: 가장 가까운 단어. `{line, word, text, word_start, offset, est}`(line은 1부터, word는 줄 안 0부터). 예: 「어느새」 시작 0.08초 앞이면 `offset: -0.08`.
- `status`: `open` | `resolved`. `chosen_candidate_id`: 사용자가 고른 후보 id, 원본을 그대로 두기로 했으면 `"original"`.
- `requested`: 사용자가 앱에서 "고쳐 달라고 하기"를 누른 시각(없으면 `null`). Claude Code는 `get_requests`로 읽는다.

**Candidate**: `{id, slot, label, file, mark_id, note, base, region, changed, aligned_by_samples, duration, created}`
- `slot`: 1~9. 한 번 정하면 바뀌지 않는다(키 번호이자 사용자가 말하는 번호). 빈 번호를 재사용한다.
- `base`: 이 후보가 얹힌 기준 후보(없으면 원본). 고친 것을 쌓아 갈 때 쓴다.
- `region`: 구간 파일로 받았으면 끼운 범위. `changed`: 원본과 들리게 다른 범위 목록(타임라인 표시용).
- `aligned_by_samples`: 등록할 때 상호상관으로 맞춘 지연(afftdn이면 약 1200).

규칙
- 파일마다 쓰는 쪽은 하나다. 쓰기는 임시 파일 → rename. 후보는 WAV를 먼저 쓰고 JSON을 마지막에 쓴다. 앱은 JSON이 가리키는 WAV가 있을 때만 읽는다.
- `session.json`은 정지, 이동, 선택, 소스 전환 때만 쓴다(재생 중 매 프레임 쓰지 않음). `pid`로 앱이 살아 있는지 엔진이 확인한다. 앱이 꺼져 있으면 선택은 오래된 정보다.
- Claude가 고칠 대상은 표시(mark)다. 선택 구간은 사용자가 듣고 있는 곳일 뿐이다.
- 템포 보정처럼 시간축 자체를 바꾸는 처리는 v0 범위 밖이다. 나중에 후보에 `time_map`(원본 시각 → 후보 시각 기준점 목록)을 붙여, A/B 전환 때 같은 음악적 위치로 옮긴다.

## MCP 도구 (엔진, stdio)

| 도구 | 하는 일 |
|---|---|
| `list_projects()` | 프로젝트 목록 |
| `get_project(project)` | 제목, 오디오 절대 경로, 줄 시각, 표시(앞뒤 단어 포함), 후보, 앱 상태 |
| `get_marks(project, status?)` | 표시. 각 표시에 안쪽과 앞뒤 단어를 붙여 준다. `status`: `open` / `resolved` / `requested` |
| `get_requests(project?)` | 부탁받은 표시(열려 있고 `requested`가 있는 것). 모든 프로젝트를 훑고, 표시마다 후보 수와 부탁 이후 후보 수를 붙인다. 사용자가 "부탁한 곳 고쳐 줘"라고 하면 쓴다 |
| `get_lyrics(project, start?, end?)` | 구간 안 단어와 시각(앱의 가사 오프셋 반영) |
| `get_selection(project)` | 앱의 선택 구간, 재생 위치, 듣는 소스, `app_running` |
| `extract_region(project, mark_id \| start,end, pad, candidate_id?)` | 구간을 잘라 WAV로. 돌려준 `offset`을 그대로 `add_candidate`에 넘긴다 |
| `add_candidate(project, file, label, mark_id?, note?, offset?, align, xfade_ms, base_candidate_id?)` | 후보 등록. 지연 자동 보정, 구간이면 기준에 끼워 넣음, 슬롯 배정 |
| `remove_candidate(project, id)` | 후보 삭제 |
| `import_song(song_dir, suno_words?)` | songpipe 곡 폴더를 사본으로 프로젝트화 |

Claude Code 등록: `claude mcp add -s user songstudio -- uv run --project <songstudio>/engine songstudio-engine mcp`.

## 가사 단어 시각 (import)

1. Suno 정렬 결과(`audio-lyrics-alignment` JSON)가 있으면 그대로 쓴다(songpipe `suno_words`).
2. 없으면 songpipe가 남긴 Whisper 단어(`build/transcript.json`)와 `song.md` 가사를 자모 단위로 맞춘다(songpipe `_align`, `match_units` 재사용). 줄 시각은 사용자가 손봤을 수 있는 `lyrics.lrc`를 우선한다.
3. 맞지 않은 단어는 줄 안에서 글자 수 비율로 나누고 `est: true`로 표시한다(화면에서 흐리게).

## 재생 엔진

- `AVAudioSourceNode` 하나가 렌더 콜백에서 소스들을 직접 읽는다. 소스마다 float32 원시 PCM 캐시를 mmap하므로 후보가 여러 개여도 메모리를 거의 쓰지 않는다.
- 모든 소스가 같은 프레임 번호를 읽으므로 동기화 문제가 없다. 짧은 소스는 끝 뒤를 무음으로 친다.
- 소스 전환은 렌더 스레드에서 5ms 선형 크로스페이드로 한다(gA + gB = 1).
- 반복은 프레임 카운터가 구간 끝에서 처음으로 돌아가며, 경계에서 5ms 크로스페이드를 한다.
- 재생 위치는 렌더 스레드의 프레임 카운터에서 출력 지연을 빼서 표시한다.
- 음량 맞춤(토글): 반복 구간의 RMS를 원본에 맞춰 후보의 이득을 정한다. 작아진 후보가 손해 보지 않게 한다.

## 앱 화면

디자인 기준은 `~/Desktop/design-references/natural-plain`(흰 바탕, 버튼 세 종류, 손글씨는 메모 한 곳, 강조색은 짚은 곳의 빨강 하나).

- 위: 곡 제목, 재생(검은 원), 시간, "듣는 소리 <이름>"(누르면 원본과 마지막 고친 소리를 오간다), 오른쪽에 전체 / − / +, 반복, 짚기(검은 주 버튼)
- 가운데: 타임라인. 왼쪽 여백에 줄 이름(가사, 소리, 주파수)
  - 눈금: 위 줄은 시각, 아래 줄은 짚은 곳 번호 핀(열린 곳 빨강, 고른 곳 회색)
  - 가사: 멀리 보면 겹치지 않는 줄만 골라 보이고, 가까이 보면 단어. 지금 부르는 단어에 밑줄
  - 소리: 원본은 회색. 고친 소리를 듣는 중이면 바뀐 구간만 검게 그린다. 높이는 260pt로 고정
  - 주파수: 기본은 꺼짐(보기 메뉴 ⌘2)
  - 클릭: 이동(짚은 곳 선택은 유지). 드래그: 구간 선택. 단어 클릭: 이동. 단어 더블클릭: 그 단어 반복
  - 핀치나 ⌘+스크롤: 확대(커서 기준). 두 손가락 가로 스크롤: 이동
- 키
  - `Space` 재생/정지. `L` 반복. `0` 원본. `1`~`9` 후보 슬롯. `` ` `` 원본과 마지막 후보 사이를 오간다
  - `M` 짚기: 선택이 있으면 구간, 없으면 커서 위치에 점. 종류는 마지막 값을 유지하고, 메모는 비워도 된다
  - 표시를 고른 상태에서 `←`/`→`는 10ms, `Shift`를 함께 누르면 1ms 옮긴다. `Esc`는 선택을 닫는다. `F` 전체 보기
- 오른쪽 "짚은 곳": 줄마다 위치(가사 기준), 문제, 상태(부탁 전 / 부탁했어요 / 고친 소리 N개 / 골랐어요 / 원본 그대로). 줄을 누르면 그 아래에 펼쳐진다
  - 문제, 고칠 세기, 손글씨 메모
  - Claude에게: "고쳐 달라고 하기"(`requested` 기록, Claude Code에 "부탁한 곳 고쳐 줘"라고 하면 `get_requests`로 읽음), "보낼 말 복사"(위치, 문제, 세기, 메모, 프로젝트와 표시 id를 담은 문장)
  - 들어 보기: 원본과 고친 소리. 줄을 누르면 그 자리를 반복해서 들려주고(듣는 줄은 회색 바탕과 "듣는 중"), 오른쪽 "고르기"가 결정이다. "골랐어요"를 다시 누르면 취소된다. 원본의 "고르기"는 원본 그대로 두기
  - 짚은 곳에 묶이지 않은 후보는 "따로 만든 고친 소리"
- 처음 한 번 말풍선(짚기 안내). 짚은 곳이 생기거나 누르면 다시 나오지 않는다
- 가사 오프셋: 메뉴에서 0.01초 단위로 당기거나 민다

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

## 다음 단계 (v0 이후, 순서대로)

1. 처리 체인: `chain.json`(처리 목록과 매개변수). 엔진이 구간을 렌더해 후보처럼 들려준다. 처리별로 켜고 끄기, 슬라이더는 놓을 때 다시 계산
   - 주파수별 상한 수리(깨끗한 이웃 구간 기준), afftdn 잡음 정리(1200샘플 지연 보정), 스템 기반 끝 처리, 템포 흔들림 줄이기
2. 테이크 비교: 같은 가사 줄을 테이크끼리 나란히, 구간을 골라 잇기
3. 내보내기: 최종 WAV → `songpipe attach` / `lyrics` / `render`
4. Suno 연동(a): 생성, 스템, 다운로드. 크레딧이 드는 호출은 매번 확인

## 지키는 것

- suno.com 웹을 자동화하지 않는다. 공식 MCP와 API만 쓴다.
- songpipe 곡 폴더는 읽기만 한다. 작업은 프로젝트 폴더의 사본으로 한다.
