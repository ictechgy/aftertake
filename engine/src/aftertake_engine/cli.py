"""aftertake-engine: import songs, manage candidates, run the MCP server."""
from __future__ import annotations

import argparse
import json
import subprocess
import sys

from . import _os, beat
from .lyrics import LyricsError
from .project import Project, ProjectError, list_projects, projects_root


def _stdin_json():
    """JSON from stdin, read as bytes (UTF-8 by JSON's own rule): text mode would decode it in the system's
    code page on Windows."""
    return json.load(getattr(sys.stdin, "buffer", sys.stdin))


def _song(ref: str) -> Project:
    p = Project.open(ref)
    if beat.is_beat(p):
        raise ProjectError(f"비트 프로젝트에는 쓸 수 없는 명령이에요: {p.root.name}")
    return p


def _add_external_stem_args(parser: argparse.ArgumentParser) -> None:
    """Attach external stem provenance and sample-lock flags shared by `import` and `stems`."""
    parser.add_argument("--provider", help="스템 출처(예: external, suno, import)")
    parser.add_argument("--tool", help="외부 분리 도구/DAW 이름(예: Logic Pro, Moises, LALAL.AI)")
    parser.add_argument("--terms-url", help="외부 도구·음원 이용 약관 URL")
    parser.add_argument("--commercial-cleared", action="store_true", help="상업 사용 조건이 확인된 외부 스템으로 표시")
    parser.add_argument("--sample-locked", action="store_true", help="무손실 WAV 합산·지연 검증 후 샘플 동기화 허용")


def _parse_expected_mark(raw: str | None) -> dict | None:
    if raw is None:
        return None
    try:
        value = json.loads(raw)
    except json.JSONDecodeError as e:
        raise ProjectError(f"expect-mark must be valid JSON: {e}") from e
    from .chain import validate_expected_mark_shape

    if not validate_expected_mark_shape(value, require_disk_fields=False):
        raise ProjectError("expect-mark must be a valid mark snapshot JSON object")
    return value


def _parse_expected_settings(raw: str | None) -> dict | None:
    if raw is None:
        return None
    try:
        value = json.loads(raw)
    except json.JSONDecodeError as e:
        raise ProjectError(f"expected_settings must be valid JSON: {e}") from e
    if not isinstance(value, dict):
        raise ProjectError("expected_settings must be a JSON object")
    return value


def _parse_allowed_stale_marks(raw: str | None) -> list[dict] | None:
    if raw is None:
        return None
    try:
        value = json.loads(raw)
    except json.JSONDecodeError as e:
        raise ProjectError(f"allowed_stale_marks must be valid JSON: {e}") from e
    if not isinstance(value, list):
        raise ProjectError("allowed_stale_marks must be a JSON array")
    cleaned: list[dict] = []
    for item in value:
        if (not isinstance(item, dict)
                or not isinstance(item.get("mark_id"), str) or not item["mark_id"]
                or not isinstance(item.get("candidate_id"), str) or not item["candidate_id"]
                or not isinstance(item.get("candidate_file"), str) or not item["candidate_file"]):
            raise ProjectError(
                "allowed_stale_marks items must have non-empty string mark_id, candidate_id, and candidate_file"
            )
        cleaned.append({
            "mark_id": item["mark_id"],
            "candidate_id": item["candidate_id"],
            "candidate_file": item["candidate_file"],
        })
    return cleaned


def _parse_expected_choices(raw: str | None) -> list[dict] | None:
    if raw is None:
        return None
    try:
        value = json.loads(raw)
    except json.JSONDecodeError as e:
        raise ProjectError(f"expected_choices must be valid JSON: {e}") from e
    if not isinstance(value, list):
        raise ProjectError("expected_choices must be a JSON array")
    cleaned: list[dict] = []
    for item in value:
        if (not isinstance(item, dict)
                or not isinstance(item.get("mark_id"), str) or not item["mark_id"]
                or not isinstance(item.get("candidate_id"), str) or not item["candidate_id"]):
            raise ProjectError(
                "expected_choices items must have non-empty string mark_id and candidate_id"
            )
        cfile = item.get("candidate_file")
        if cfile is not None and not isinstance(cfile, str):
            raise ProjectError("expected_choices candidate_file must be a string or null")
        cleaned.append({
            "mark_id": item["mark_id"],
            "candidate_id": item["candidate_id"],
            "candidate_file": cfile,
        })
    return cleaned


def main(argv: list[str] | None = None) -> int:
    _os.utf8_stdio()           # before argparse prints its Korean help: a Windows pipe is cp949 otherwise
    ap = argparse.ArgumentParser(prog="aftertake-engine")
    sub = ap.add_subparsers(dest="cmd", required=True)

    a = sub.add_parser("import", help="오디오 파일(.mp3·.wav 등), Suno ZIP(.zip), 또는 곡 폴더를 프로젝트로 가져오기(사본)")
    a.add_argument("song_dir", nargs="+")
    a.add_argument("--attach-to", help="열린 곡에 스템과 MIDI 추가")
    a.add_argument("--stems-only", action="store_true")
    a.add_argument("--midi-only", action="store_true")
    a.add_argument("--lyrics-only", action="store_true")
    a.add_argument("--json", action="store_true")
    a.add_argument("--suno-words", help="Suno audio-lyrics-alignment 결과 JSON 파일")
    a.add_argument("--slug")
    a.add_argument("--force", action="store_true", help="이미 있으면 오디오와 가사만 다시 가져오기")
    _add_external_stem_args(a)

    sub.add_parser("list", help="프로젝트 목록")
    nb = sub.add_parser("new-beat", help="새 비트 프로젝트 만들기 (project.json만; 비트는 앱이 씀)")
    nb.add_argument("title")

    c = sub.add_parser("add-candidate", help="후보 등록")
    c.add_argument("project")
    c.add_argument("file")
    c.add_argument("--label", required=True)
    c.add_argument("--mark")
    c.add_argument("--note", default="")
    c.add_argument("--offset", type=float)
    c.add_argument("--align", action=argparse.BooleanOptionalAction, default=True)
    c.add_argument("--xfade-ms", type=float, default=10.0)
    c.add_argument("--retake-range", nargs=2, type=float, metavar=("START", "END"),
                   help="Require this exact marker range and keep the original outside it.")
    c.add_argument("--stem-generation", help="Expected stems generation tag for vocal retake verification.")
    c.add_argument("--json", action="store_true", help="Print the result on one line.")

    f = sub.add_parser("similar", help="짚은 곳과 비슷한 곳 찾기 (suggestions.json에 저장)")
    f.add_argument("project")
    f.add_argument("mark_id")
    f.add_argument("--limit", type=int, default=12)
    f.add_argument("--mode", choices=["auto", "standout", "tone", "semantic"], default="auto")

    cs = sub.add_parser("compare-similar", help="유사 구간 후보 비교 (직접 고른 곡만)")
    cs.add_argument("project")
    cs.add_argument("--target-project", action="append")
    cs.add_argument("--ref-audio", action="append")
    cs.add_argument("--top", type=int, default=5)
    cs.add_argument("--json", action="store_true")

    dn = sub.add_parser("donors", help="마커와 같은 가사의 다른 반복 찾기 (donors.json에 저장)")
    dn.add_argument("project")
    dn.add_argument("mark_id")
    dn.add_argument("--limit", type=int, default=3)

    r = sub.add_parser("render", help="짚은 곳의 처리 카드로 고친 소리 만들기")
    r.add_argument("project")
    r.add_argument("mark_id")
    r.add_argument("--expect-mark", default=None, help="승인한 마커 스냅샷 JSON (불일치 시 거부)")

    k = sub.add_parser("checkup", help="곡 전체 점검 (checkup.json에 저장, 제안만)")
    k.add_argument("project")

    t = sub.add_parser("lyrics", help="가사 시각을 Suno 가사 정렬(audio-lyrics-alignment 결과)로 바꾸기")
    t.add_argument("project")
    t.add_argument("--suno", required=True, help="정렬 결과 JSON 파일 (또는 '시작 끝 단어' 줄)")

    st = sub.add_parser("stems", help="외부 스템 파일(<악기>-<테이크>.wav 등)을 원곡에 맞춰 가져오기")
    st.add_argument("project")
    st.add_argument("folder")
    st.add_argument("--clip-id")
    st.add_argument("--mode", choices=["two", "twelve", "vocals", "4stems", "6stems"])
    _add_external_stem_args(st)

    mi = sub.add_parser("midi", help="스템의 Suno MIDI(<악기>.mid) 또는 다트랙 .mid를 가져와 음표 만들기")
    mi.add_argument("project")
    mi.add_argument("folder")
    me = sub.add_parser("melody", help="악기별 소리에서 음표 다시 만들기 (melody.json)")
    me.add_argument("project")
    me.add_argument("--backend", choices=["yin", "swift-f0", "auto"], default="yin")
    me.add_argument("--basic-pitch", action="store_true", help="화음 악기 스템을 Basic Pitch로 채보하기")
    me.add_argument("--allow-download", action="store_true")

    sl = sub.add_parser("stems-local", help="이 컴퓨터의 로컬 모델(MLX 또는 ONNX)로 스템 분리 (0 크레딧)")
    sl.add_argument("project")
    sl.add_argument("--mode", choices=["vocals", "4stems", "6stems"], default="vocals",
                    help="4stems: 기본값은 MLX에서 HTDemucs, ONNX에서 Kim+SCNet-large; --model로 subroformer(48k), scnet, hybrid 지정 가능. 6stems는 Apple Silicon Mac의 MLX에서만 (AFTERTAKE_STEM_BACKEND=mlx|onnx로 고정)")
    sl.add_argument("--model", choices=["auto", "subroformer", "scnet", "hybrid", "htdemucs"], default="auto",
                    help="4stems에서 사용할 모델 선택 (auto: 환경 기본값, subroformer: 48kHz 고품질, scnet: 12.9MB 빠른 모드, hybrid: Kim+SCNet-large, htdemucs: MLX 전용)")
    sl.add_argument("--quality", choices=["fast", "precise"], default="fast",
                    help="fast(빠르게) 또는 precise(정밀하게: 겹쳐 돌리는 횟수를 늘려 약 두 배 걸림)")
    sl.add_argument("--accept-research-weights", action="store_true",
                    help="로컬 스템 가중치·학습 데이터셋 안내 동의 (Kim/SCNet MUSDB18·MoisesDB, Demucs #327)")
    sl.add_argument("--replace-midi", action="store_true")
    sl.add_argument("--no-download", action="store_false", dest="allow_download", default=True)
    sr_ = sub.add_parser("stems-restore", help="로컬 분리 전에 보관해 둔 이전 스템(stems/.backup) 되돌리기")
    sr_.add_argument("project")
    sr_.add_argument("--json", action="store_true", help="되돌린 stems.json을 JSON으로 출력")

    sc = sub.add_parser("stems-custom", help="등록된 커스텀 외부 스템 분리 러너 실행")
    sc.add_argument("project")
    sc.add_argument("--runner", required=True, help="stem_runners.json에 등록된 러너 ID")
    sc.add_argument("--sample-locked", choices=["auto", "require", "off"])
    sc.add_argument("--json", action="store_true")

    sru = sub.add_parser("stem-runners", help="커스텀 외부 스템 분리 러너 관리")
    sru_sub = sru.add_subparsers(dest="runner_cmd", required=True)
    sru_list = sru_sub.add_parser("list", help="등록된 커스텀 러너 목록")
    sru_list.add_argument("--json", action="store_true")
    sru_add = sru_sub.add_parser("add", help="커스텀 러너 추가/수정")
    sru_add.add_argument("--id")
    sru_add.add_argument("--name", required=True)
    sru_add.add_argument("--executable", required=True)
    sru_add.add_argument("--arg", dest="runner_args", action="append", required=True, help="실행 인자 (반복 지정)")
    sru_add.add_argument("--sample-locked", choices=["auto", "require", "off"], default="auto")
    sru_add.add_argument("--terms-url", default="")
    sru_add.add_argument("--commercial-cleared", action="store_true")
    sru_add.add_argument("--timeout", type=int, default=1800)
    sru_add.add_argument("--json", action="store_true")
    sru_rm = sru_sub.add_parser("remove", help="커스텀 러너 삭제")
    sru_rm.add_argument("id")
    sru_rm.add_argument("--json", action="store_true")

    srl = sub.add_parser("stems-runner-list", help="간편 설치 가능한 외부 스템 러너 목록 및 상태")
    srl.add_argument("--json", action="store_true")

    sri = sub.add_parser("stems-runner-install", help="외부 스템 러너를 앱 밖 격리 폴더에 설치하고 등록")
    sri.add_argument("runner_id")
    sri.add_argument("--accept-terms", action="store_true")
    sri.add_argument("--accept-noncommercial", action="store_true")
    sri.add_argument("--json", action="store_true")

    srx = sub.add_parser("stems-runner-uninstall", help="간편 설치한 외부 스템 러너 제거")
    srx.add_argument("runner_id")
    srx.add_argument("--json", action="store_true")

    trc = sub.add_parser("transcribe", help="악기 스템을 Basic Pitch로 로컬 채보하기")
    trc.add_argument("project")
    trc.add_argument("--parts", nargs="+")
    trc.add_argument("--overwrite", action="store_true")
    trc.add_argument("--no-download", action="store_false", dest="allow_download", default=True)

    hb = sub.add_parser("hum-to-beat", help="허밍 오디오에서 비트 초안(템포·키·코드) 만들기")
    hb.add_argument("audio")
    hb.add_argument("--title")
    hb.add_argument("--tempo", type=float)
    hb.add_argument("--allow-download", action="store_true")
    hb.add_argument("--create", action="store_true", help="새 비트 프로젝트로 바로 저장하기")

    bm = sub.add_parser("beats", help="박자·마디·키 분석 (tempo.json)")
    bm.add_argument("project")
    bm.add_argument("--force", action="store_true")
    bm.add_argument("--allow-download", action="store_true")
    bm.add_argument("--verify-beat", help="비교할 비트 프로젝트 이름 또는 경로")

    sa = sub.add_parser("search-audio", help="LAION CLAP 시맨틱 오디오 검색")
    sa.add_argument("project")
    sa.add_argument("query")
    sa.add_argument("--limit", type=int, default=8)
    sa.add_argument("--allow-download", action="store_true")

    imp = sub.add_parser("beat-import-midi", help="SMF 또는 Suno MIDI 폴더를 비트로 가져오기")
    imp.add_argument("path", nargs="+")
    target = imp.add_mutually_exclusive_group()
    target.add_argument("--title")
    target.add_argument("--project")
    imp.add_argument("--song-clock", action="store_true", help="Read Song timing JSON from stdin for a new Beat preview")
    imp.add_argument("--preview", action="store_true", help="파일을 쓰지 않고 비트와 변환 결과를 JSON으로 반환")

    bmid = sub.add_parser("beat-midi", help="비트 프로젝트를 Type-1 MIDI(.mid)로 내보내기")
    bmid.add_argument("project")
    bmid.add_argument("--out")

    md = sub.add_parser("models", help="선택 AI 모델 목록 및 내려받기 상태 보기")
    md.add_argument("--download", help="내려받을 모델 ID")
    md.add_argument("--accept-non-commercial-notice", action="store_true")

    ms = sub.add_parser("master", help="선택한 수정본을 합쳐 완성본 만들기 (앱의 완성본 설정대로)")
    ms.add_argument("project")
    ms.add_argument("--allow-stale", action="store_true",
                    help="마커를 옮기거나 바꾼 뒤 다시 만들지 않은 이펙트 수정본도 예전 그대로 넣기")
    ms.add_argument("--allowed-stale-marks-json", help="승인한 예전 수정본 (mark_id/candidate_id/candidate_file) JSON 목록")
    ms.add_argument("--expected-settings-json", help="승인한 완성본 설정 JSON (불일치 시 거부)")
    ms.add_argument("--expected-choices-json", help="승인한 선택 수정본 JSON 목록 (불일치 시 거부)")
    cd = sub.add_parser("codec", help="완성본을 음원 사이트의 압축(AAC, Opus, Vorbis)으로 들어 보기 (코덱 미리듣기)")
    cd.add_argument("project")
    ex = sub.add_parser("export", aliases=["export-master"], help="완성본을 폴더로 내보내기 (WAV, 가사, 만든 과정)")
    ex.add_argument("--json", action="store_true")
    ex.add_argument("project")
    ex.add_argument("folder")
    ex.add_argument("--daw", choices=["reaper"], help="DAW 프로젝트 함께 내보내기 (reaper)")
    ex.add_argument("--format", choices=["wav", "alac", "aac"], default=None,
                    help="추가 Apple 전달 포맷 함께 저장 (alac: 24-bit 무손실, aac: ADM 256kbps)")
    ex.add_argument("--allow-stale", action="store_true",
                    help="마커를 옮기거나 바꾼 뒤 다시 만들지 않은 이펙트 수정본도 예전 그대로 넣기")
    ex.add_argument("--allowed-stale-marks-json", help="승인한 예전 수정본 (mark_id/candidate_id/candidate_file) JSON 목록")
    ex.add_argument("--expected-settings-json", help="승인한 완성본 설정 JSON (불일치 시 거부)")
    ex.add_argument("--expected-choices-json", help="승인한 선택 수정본 JSON 목록 (불일치 시 거부)")

    al = sub.add_parser("attach-lyrics", help="열린 곡에 별도 가사 파일(.json/.lrc/.srt/.txt/.md) 연결")
    al.add_argument("project")
    al.add_argument("file")
    al.add_argument("--json", action="store_true")

    ep = sub.add_parser("export-project", help="노래·비트 프로젝트를 단일 .aftertake ZIP 파일로 내보내기")
    ep.add_argument("project")
    ep.add_argument("out_path")
    ep.add_argument("--json", action="store_true")

    ip = sub.add_parser("import-project", help="단일 .aftertake ZIP 프로젝트 파일 가져오기")
    ip.add_argument("archive")
    ip.add_argument("--slug")
    ip.add_argument("--replace-existing", action="store_true",
                    help="같은 이름의 기존 프로젝트를 통째로 교체해요(기존 마커·수정본·녹음이 덮어써짐)")
    ip.add_argument("--json", action="store_true")

    mp = sub.add_parser("mcp", help="stdio MCP 서버 실행")
    mp.add_argument("--profile", choices=["full", "core", "beat", "studio"], default="full")
    sub.add_parser("root", help="프로젝트 폴더 위치 출력")

    args = ap.parse_args(argv)
    try:
        if args.cmd == "import":
            from .importer import import_song

            report = {}
            import_song(args.song_dir, args.suno_words, args.slug, args.force,
                        attach_to=_song(args.attach_to) if args.attach_to else None,
                        stems_only=args.stems_only, midi_only=args.midi_only, lyrics_only=args.lyrics_only,
                        provider=args.provider, tool=args.tool, terms_url=args.terms_url,
                        commercial_cleared=args.commercial_cleared, sample_locked=args.sample_locked,
                        log=(lambda _: None) if args.json else print, report=report)
            if args.json:
                print(json.dumps(report, ensure_ascii=False))
        elif args.cmd == "attach-lyrics":
            from .importer import attach_lyrics

            res = attach_lyrics(_song(args.project), args.file, log=(lambda _: None) if args.json else print)
            if args.json:
                print(json.dumps(res, ensure_ascii=False))
        elif args.cmd == "export-project":
            from .importer import export_project_archive

            res = export_project_archive(Project.open(args.project), args.out_path,
                                         log=(lambda _: None) if args.json else print)
            if args.json:
                print(json.dumps(res, ensure_ascii=False))
        elif args.cmd == "import-project":
            from .importer import import_project_archive

            report = {}
            import_project_archive(args.archive, slug=args.slug, replace_existing=args.replace_existing,
                                   log=(lambda _: None) if args.json else print, report=report)
            if args.json:
                print(json.dumps(report, ensure_ascii=False))
        elif args.cmd == "beat-import-midi":
            result = beat.import_midi_to_beat(args.path, title=args.title, preview=args.preview,
                                              song_clock=_stdin_json() if args.song_clock else None,
                                              project=Project.open(args.project) if args.project else None)
            print(json.dumps(result, ensure_ascii=False, allow_nan=False))
        elif args.cmd == "new-beat":
            from .beat import new_beat

            print(f"프로젝트: {new_beat(args.title)}")
        elif args.cmd == "list":
            for d in list_projects():
                try:
                    p = Project(d)
                    m = p.meta
                    if beat.is_beat(p):
                        try:
                            s = beat.summary(p)
                            print(f"{d.name}\t{m.get('title', d.name)}\t비트\t{s['tempo']:g} BPM\t{s['bars']}마디")
                        except (ProjectError, ValueError, KeyError, TypeError, OSError):
                            print(f"{d.name}\t{m.get('title', d.name)}\t비트\t읽기 오류")
                    else:
                        print(f"{d.name}\t{m['title']}\t짚음 {len(p.marks)}\t후보 {len(p.candidates)}")
                except (ProjectError, ValueError, KeyError, TypeError, OSError) as e:
                    print(f"{d.name}\t읽기 오류: {e}")
        elif args.cmd == "add-candidate":
            from .candidates import add_candidate

            item = add_candidate(_song(args.project), args.file, args.label, args.mark, args.note, args.offset,
                                 align=args.align, xfade_ms=args.xfade_ms,
                                 retake_range=tuple(args.retake_range) if args.retake_range else None,
                                 stem_generation=args.stem_generation)
            print(json.dumps(item, ensure_ascii=False, indent=None if args.json else 2))
        elif args.cmd == "compare-similar":
            from .similarity import compare_similarity

            result = compare_similarity(args.project, args.target_project, args.ref_audio, args.top)
            if args.json:
                print(json.dumps(result, ensure_ascii=False))
            else:
                print(result["note"])
                for c in result["candidates"]:
                    print(f"{c['self_start']:.2f}–{c['self_end']:.2f}s ↔ {c['target_label']} "
                          f"{c['ref_start']:.2f}–{c['ref_end']:.2f}s · {c['reason']} · "
                          f"멜로디 {c['melody_score']:.2f} 화성 {c['harmony_score']:.2f} 리듬 {c['rhythm_score']:.2f}")
        elif args.cmd == "similar":
            from .similar import find_similar

            entry = find_similar(_song(args.project), args.mark_id, args.limit, mode=args.mode)
            print(f"비슷한 곳 {len(entry['suggestions'])}개")
        elif args.cmd == "donors":
            from .donors import find_donors

            entry = find_donors(_song(args.project), args.mark_id, args.limit)
            print(f"다른 반복 {len(entry['donors'])}곳")
        elif args.cmd == "render":
            from .chain import render

            item = render(_song(args.project), args.mark_id, expected_mark=_parse_expected_mark(args.expect_mark))
            # the fix number counts per marker; a fix has none only past the app's Int (never "None번")
            n = f" {item['number']}번" if item.get("number") is not None else ""
            print("카드를 모두 꺼서 지웠어요" if item.get("removed") else f"고친 소리{n}: {item['note']}")
        elif args.cmd == "checkup":
            from .checkup import checkup

            r = checkup(_song(args.project))
            print(f"찾은 것 {len(r['findings'])}개")
        elif args.cmd == "lyrics":
            from .importer import retime_lyrics

            retime_lyrics(_song(args.project), args.suno)
        elif args.cmd == "stems":
            from .stems import import_stems

            src = {k: v for k, v in (
                ("clip_id", args.clip_id),
                ("mode", args.mode),
                ("provider", args.provider),
                ("tool", args.tool),
                ("terms_url", args.terms_url),
            ) if v is not None}
            if args.commercial_cleared:
                src["commercial_safe"] = True
            import_stems(
                _song(args.project),
                args.folder,
                src or None,
                sample_locked=True if args.sample_locked else None,
            )
        elif args.cmd == "midi":
            from .melody import import_midi

            import_midi(_song(args.project), args.folder)
        elif args.cmd == "melody":
            from .melody import build

            build(
                _song(args.project),
                backend=args.backend,
                use_basic_pitch=args.basic_pitch,
                allow_download=args.allow_download,
            )
        elif args.cmd == "stems-local":
            from .stems_local import StemsCancelled, separate_local_stems

            with _os.stop_on_terminate(StemsCancelled):
                separate_local_stems(
                    _song(args.project),
                    mode=args.mode,
                    quality=args.quality,
                    model=None if args.model == "auto" else args.model,
                    accept_research_weights=args.accept_research_weights,
                    replace_midi=args.replace_midi,
                    allow_download=args.allow_download,
                )
        elif args.cmd == "stems-restore":
            from .stems import restore_stems_backup

            quiet = args.json
            data = restore_stems_backup(_song(args.project), log=(lambda *a, **k: None) if quiet else print)
            if args.json:
                print(json.dumps(data, ensure_ascii=False))
        elif args.cmd == "stems-custom":
            from .stems_custom import run_custom_stem_runner
            from .stems_local import StemsCancelled

            quiet = args.json
            with _os.stop_on_terminate(StemsCancelled):
                data = run_custom_stem_runner(
                    _song(args.project),
                    args.runner,
                    sample_locked_override=args.sample_locked,
                    log=(lambda *a, **k: None) if quiet else print,
                )
            if args.json:
                print(json.dumps(data, ensure_ascii=False))
        elif args.cmd == "stem-runners":
            from .stems_custom import load_runners, remove_runner, upsert_runner

            if args.runner_cmd == "list":
                runners = load_runners()
                if args.json:
                    print(json.dumps({"runners": runners}, ensure_ascii=False, indent=2))
                elif not runners:
                    print("등록된 커스텀 스템 러너가 없어요")
                else:
                    for item in runners:
                        print(f"{item['id']}: {item['name']} -> {item['executable']} ({item['sample_locked']})")
            elif args.runner_cmd == "add":
                saved = upsert_runner({
                    "id": args.id or "",
                    "name": args.name,
                    "executable": args.executable,
                    "args": args.runner_args,
                    "sample_locked": args.sample_locked,
                    "terms_url": args.terms_url,
                    "commercial_cleared": args.commercial_cleared,
                    "timeout_seconds": args.timeout,
                })
                if args.json:
                    print(json.dumps(saved, ensure_ascii=False, indent=2))
                else:
                    print(f"저장됨: {saved['id']} ({saved['name']})")
            elif args.runner_cmd == "remove":
                removed = remove_runner(args.id)
                if args.json:
                    print(json.dumps({"removed": removed, "id": args.id}, ensure_ascii=False))
                else:
                    print("삭제함" if removed else "해당 러너를 찾지 못했어요")
        elif args.cmd == "stems-runner-list":
            from .stems_runner_install import list_managed_runners

            runners = list_managed_runners()
            if args.json:
                print(json.dumps({"runners": runners}, ensure_ascii=False, indent=2))
            else:
                for item in runners:
                    mark = "설치됨" if item["installed"] else ("시스템 발견" if item["system_executable"] else "미설치")
                    print(f"{item['id']}\t{mark}\t{item['code_license']}\t{item['name']}")
        elif args.cmd == "stems-runner-install":
            from .stems_local import StemsCancelled
            from .stems_runner_install import install_managed_runner

            try:
                # the app's 취소 (and quitting the app mid-install) send SIGTERM: it raises StemsCancelled here, so
                # uv and its children are stopped and reaped and no half-downloaded .tmp is left behind
                with _os.stop_on_terminate(StemsCancelled):
                    res = install_managed_runner(
                        args.runner_id,
                        accept_terms=args.accept_terms,
                        accept_noncommercial=args.accept_noncommercial,
                        log=(lambda msg: print(msg, file=sys.stderr, flush=True)) if args.json else (lambda msg: print(msg, flush=True)),
                    )
            except StemsCancelled:
                print(f"✗ {tr('외부 러너 설치를 취소했어요')}", file=sys.stderr)
                return 1
            if args.json:
                print(json.dumps(res, ensure_ascii=False, indent=2))
        elif args.cmd == "stems-runner-uninstall":
            from .stems_runner_install import uninstall_managed_runner

            res = uninstall_managed_runner(
                args.runner_id,
                log=(lambda _: None) if args.json else print,
            )
            if args.json:
                print(json.dumps(res, ensure_ascii=False, indent=2))
        elif args.cmd == "transcribe":
            from .transcribe import transcribe_stems

            r = transcribe_stems(
                _song(args.project),
                parts=args.parts,
                allow_download=args.allow_download,
                overwrite_midi=args.overwrite,
            )
            if r is None:
                print("채보할 악기 스템이 없어요")
        elif args.cmd == "hum-to-beat":
            from .transcribe import hum_to_beat

            r = hum_to_beat(args.audio, title=args.title, tempo=args.tempo, allow_download=args.allow_download)
            if args.create:
                r = {**r, "project": beat.create_beat(**r["beat_args"])}
            print(json.dumps(r, ensure_ascii=False, indent=2))
        elif args.cmd == "beats":
            from .beats_map import analyze_beats, verify_beat_alignment

            song = _song(args.project)
            res = analyze_beats(song, force=args.force, allow_download=args.allow_download)
            if args.verify_beat:
                bp = Project.open(args.verify_beat)
                if not beat.is_beat(bp):
                    raise ProjectError(f"비트 프로젝트가 아니에요: {bp.root.name}")
                res = {**res, "alignment": verify_beat_alignment(song, bp)}
            print(json.dumps(res, ensure_ascii=False, indent=2))
        elif args.cmd == "search-audio":
            from .semantic import search_audio

            res = search_audio(_song(args.project), args.query, args.limit, allow_download=args.allow_download)
            print(json.dumps(res, ensure_ascii=False, indent=2))
        elif args.cmd == "beat-midi":
            res = beat.export_beat_midi(Project.open(args.project), args.out)
            print(json.dumps(res, ensure_ascii=False, indent=2))
        elif args.cmd == "models":
            from . import models as M

            if args.download:
                path = M.resolve_model(
                    args.download,
                    allow_download=True,
                    accept_non_commercial_notice=args.accept_non_commercial_notice,
                )
                print(json.dumps({"downloaded": str(path), **M.model_status(args.download)},
                                 ensure_ascii=False, indent=2))
            else:
                print(json.dumps(M.list_models(), ensure_ascii=False, indent=2))
        elif args.cmd == "master":
            from .master import build

            m = build(_song(args.project), allow_stale=args.allow_stale,
                      expected_settings=_parse_expected_settings(args.expected_settings_json),
                      allowed_stale_marks=_parse_allowed_stale_marks(args.allowed_stale_marks_json),
                      expected_choices=_parse_expected_choices(args.expected_choices_json))
            L = m["loudness"]
            print(f"완성본: {m['duration']:.2f}초, {L['after']['i']} LUFS, 최대 {L['after']['tp']} dBTP "
                  f"(음량 {L['gain_db']:+.2f} dB), 주의 {len(m['warnings'])}개")
        elif args.cmd == "codec":
            from .codec import build

            c = build(_song(args.project))
            for v in c["versions"]:
                o = v["overs"]["samples"]
                print(f"{v['service']} · {v['codec']} {v['kbps']}: 최대 {v['tp']} dBTP"
                      + (f", 0 dBFS를 넘는 샘플 {o}개" if o else ""))
            for k in c["skipped"]:
                print(f"건너뜀: {k['preset']} ({k['why']})")
        elif args.cmd in ("export", "export-master"):
            from .master import export

            r = export(_song(args.project), args.folder, export_daw=args.daw, export_format=args.format,
                       allow_stale=args.allow_stale,
                       expected_settings=_parse_expected_settings(args.expected_settings_json),
                       allowed_stale_marks=_parse_allowed_stale_marks(args.allowed_stale_marks_json),
                       expected_choices=_parse_expected_choices(args.expected_choices_json))
            print(json.dumps({"folder": r["folder"]}, ensure_ascii=False) if args.json else f"내보냄: {r['folder']}")
        elif args.cmd == "mcp":
            from .mcp_server import run

            run(args.profile)
        elif args.cmd == "root":
            print(projects_root())
    except (ProjectError, LyricsError, ValueError, FileNotFoundError, OSError, subprocess.CalledProcessError) as e:
        if args.cmd == "compare-similar" and args.json:
            print(json.dumps({"error": str(e)}, ensure_ascii=False))
        else:
            print(f"✗ {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
