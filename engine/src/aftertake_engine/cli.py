"""aftertake-engine: import songs, manage candidates, run the MCP server."""
from __future__ import annotations

import argparse
import json
import sys

from .project import Project, ProjectError, list_projects, projects_root


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="aftertake-engine")
    sub = ap.add_subparsers(dest="cmd", required=True)

    a = sub.add_parser("import", help="곡 폴더(song.md + audio.wav)를 프로젝트로 가져오기(사본)")
    a.add_argument("song_dir")
    a.add_argument("--suno-words", help="Suno audio-lyrics-alignment 결과 JSON 파일")
    a.add_argument("--slug")
    a.add_argument("--force", action="store_true", help="이미 있으면 오디오와 가사만 다시 가져오기")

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

    f = sub.add_parser("similar", help="짚은 곳과 비슷한 곳 찾기 (suggestions.json에 저장)")
    f.add_argument("project")
    f.add_argument("mark_id")
    f.add_argument("--limit", type=int, default=12)

    dn = sub.add_parser("donors", help="마커와 같은 가사의 다른 반복 찾기 (donors.json에 저장)")
    dn.add_argument("project")
    dn.add_argument("mark_id")
    dn.add_argument("--limit", type=int, default=3)

    r = sub.add_parser("render", help="짚은 곳의 처리 카드로 고친 소리 만들기")
    r.add_argument("project")
    r.add_argument("mark_id")

    k = sub.add_parser("checkup", help="곡 전체 점검 (checkup.json에 저장, 제안만)")
    k.add_argument("project")

    t = sub.add_parser("lyrics", help="가사 시각을 Suno 가사 정렬(audio-lyrics-alignment 결과)로 바꾸기")
    t.add_argument("project")
    t.add_argument("--suno", required=True, help="정렬 결과 JSON 파일 (또는 '시작 끝 단어' 줄)")

    st = sub.add_parser("stems", help="Suno 스템 파일(<악기>-<테이크>.wav)을 원곡에 맞춰 가져오기")
    st.add_argument("project")
    st.add_argument("folder")
    st.add_argument("--clip-id")
    st.add_argument("--mode", choices=["two", "twelve"])

    mi = sub.add_parser("midi", help="스템의 Suno MIDI(<악기>.mid)를 가져와 음표 만들기")
    mi.add_argument("project")
    mi.add_argument("folder")
    me = sub.add_parser("melody", help="악기별 소리에서 음표 다시 만들기 (melody.json)")
    me.add_argument("project")

    ms = sub.add_parser("master", help="선택한 수정본을 합쳐 완성본 만들기 (앱의 완성본 설정대로)")
    ms.add_argument("project")
    cd = sub.add_parser("codec", help="완성본을 음원 사이트의 압축(AAC, Opus, Vorbis)으로 들어 보기 (코덱 미리듣기)")
    cd.add_argument("project")
    ex = sub.add_parser("export", help="완성본을 폴더로 내보내기 (WAV, 가사, 만든 과정)")
    ex.add_argument("project")
    ex.add_argument("folder")

    sub.add_parser("mcp", help="stdio MCP 서버 실행")
    sub.add_parser("root", help="프로젝트 폴더 위치 출력")

    args = ap.parse_args(argv)
    try:
        if args.cmd == "import":
            from .importer import import_song

            import_song(args.song_dir, args.suno_words, args.slug, args.force)
        elif args.cmd == "new-beat":
            from .beat import new_beat

            print(f"프로젝트: {new_beat(args.title)}")
        elif args.cmd == "list":
            for d in list_projects():
                p = Project(d)
                print(f"{d.name}\t{p.meta['title']}\t짚음 {len(p.marks)}\t후보 {len(p.candidates)}")
        elif args.cmd == "add-candidate":
            from .candidates import add_candidate

            item = add_candidate(Project.open(args.project), args.file, args.label, args.mark, args.note, args.offset)
            print(json.dumps(item, ensure_ascii=False, indent=2))
        elif args.cmd == "similar":
            from .similar import find_similar

            entry = find_similar(Project.open(args.project), args.mark_id, args.limit)
            print(f"비슷한 곳 {len(entry['suggestions'])}개")
        elif args.cmd == "donors":
            from .donors import find_donors

            entry = find_donors(Project.open(args.project), args.mark_id, args.limit)
            print(f"다른 반복 {len(entry['donors'])}곳")
        elif args.cmd == "render":
            from .chain import render

            item = render(Project.open(args.project), args.mark_id)
            # the fix number counts per marker; a fix has none only past the app's Int (never "None번")
            n = f" {item['number']}번" if item.get("number") is not None else ""
            print("카드를 모두 꺼서 지웠어요" if item.get("removed") else f"고친 소리{n}: {item['note']}")
        elif args.cmd == "checkup":
            from .checkup import checkup

            r = checkup(Project.open(args.project))
            print(f"찾은 것 {len(r['findings'])}개")
        elif args.cmd == "lyrics":
            from .importer import retime_lyrics

            retime_lyrics(Project.open(args.project), args.suno)
        elif args.cmd == "stems":
            from .stems import import_stems

            import_stems(Project.open(args.project), args.folder, {"clip_id": args.clip_id, "mode": args.mode})
        elif args.cmd == "midi":
            from .melody import import_midi

            import_midi(Project.open(args.project), args.folder)
        elif args.cmd == "melody":
            from .melody import build

            build(Project.open(args.project))
        elif args.cmd == "master":
            from .master import build

            m = build(Project.open(args.project))
            L = m["loudness"]
            print(f"완성본: {m['duration']:.2f}초, {L['after']['i']} LUFS, 최대 {L['after']['tp']} dBTP "
                  f"(음량 {L['gain_db']:+.2f} dB), 주의 {len(m['warnings'])}개")
        elif args.cmd == "codec":
            from .codec import build

            c = build(Project.open(args.project))
            for v in c["versions"]:
                o = v["overs"]["samples"]
                print(f"{v['service']} · {v['codec']} {v['kbps']}: 최대 {v['tp']} dBTP"
                      + (f", 0 dBFS를 넘는 샘플 {o}개" if o else ""))
            for k in c["skipped"]:
                print(f"건너뜀: {k['preset']} ({k['why']})")
        elif args.cmd == "export":
            from .master import export

            r = export(Project.open(args.project), args.folder)
            print(f"내보냄: {r['folder']}")
        elif args.cmd == "mcp":
            from .mcp_server import run

            run()
        elif args.cmd == "root":
            print(projects_root())
    except ProjectError as e:
        print(f"✗ {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
