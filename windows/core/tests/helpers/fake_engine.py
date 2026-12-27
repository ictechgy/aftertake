"""A stand-in for the engine, for windows/core/tests/engine_process.rs: it prints, fails, reads and waits the
way the real one does, and nothing else. Standard library only; runs on Python 3.9 and later.

    fake_engine.py progress            lines as the engine prints them while it works
    fake_engine.py fail                a failure: the reason on stderr, exit code 2
    fake_engine.py env --json          what it was told through the environment, as JSON
    fake_engine.py stdin --json        what it read from standard input, as JSON
    fake_engine.py flood               a megabyte on each of stdout and stderr
    fake_engine.py flood_utf8          Korean, accents and emoji on both pipes at once, from two threads, in
                                       small flushed pieces that end inside characters
    fake_engine.py sleep <file>        starts a helper of its own that keeps writing to <file>, then waits
    fake_engine.py checkup <project>   곡 점검: writes the project's checkup.json with one place found
    fake_engine.py master <project>    완성본: the song copied as master-fake.wav, and its master.json
    fake_engine.py stems-local <project> --mode <m> --quality <q> [--accept-research-weights]
                                       로컬 스템 분리: progress lines as the hybrid prints them, then the song copied
                                       as each part, stems.json (the old one kept as stems.backup.json and named in
                                       its "backup") and melody.json; its arguments in stems-local-args.json;
                                       6stems fails as ONNX Runtime refuses it
    fake_engine.py stems-restore <project> --json
                                       이전 스템 되돌리기: stems.backup.json becomes stems.json again
"""
import json
import math
import os
import subprocess
import sys
import threading
import time

# flood_utf8: one line of 1-, 2-, 3- and 4-byte characters, written this many times (engine_process.rs knows both)
FLOOD_UTF8_LINE = "가나다 é ü 日本語 🎵🎸 한글-ㅅㅆ 끝\n"
FLOOD_UTF8_LINES = 6000


# The Windows errors that mean "held by someone else for a moment" (ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION,
# ERROR_USER_MAPPED_FILE), and how long a rename tries again: the engine's `_os.replace` and the core's
# `files::atomic::replace` use the same codes and the same 40 x 50 ms.
HELD_WINERRORS = (5, 32, 1224)
REPLACE_TRIES = 40
REPLACE_WAIT = 0.05


def replace(src, dst):
    """`os.replace`, tried again while Windows says the target is held: the core under test looks at the
    project's files every millisecond or so (poll_ms 1), and a virus scanner may open a new file too. Any
    other error, and every error on macOS, is raised at once."""
    for left in range(REPLACE_TRIES - 1, -1, -1):
        try:
            os.replace(src, dst)
            return
        except PermissionError as exc:
            if left == 0 or getattr(exc, "winerror", None) not in HELD_WINERRORS:
                raise
        time.sleep(REPLACE_WAIT)


def write_json(path, data):
    with open(path + ".tmp", "w", encoding="utf-8", newline="\n") as f:
        json.dump(data, f, ensure_ascii=False)
    replace(path + ".tmp", path)


def main(argv):
    retake_delay_ms = 0
    render_delay_ms = 0
    render_write_candidate = False
    while argv:
        if argv[:1] == ["--retake-delay-ms"]:
            retake_delay_ms = int(argv[1])
            argv = argv[2:]
        elif argv[:1] == ["--render-delay-ms"]:
            render_delay_ms = int(argv[1])
            argv = argv[2:]
        elif argv[:1] == ["--render-write-candidate"]:
            render_write_candidate = True
            argv = argv[1:]
        else:
            break
    mode = argv[0] if argv else ""
    if mode == "progress":
        print("프로젝트: /p/가상의-노래", flush=True)
        print("스템 나누는 중 1/2", flush=True)
        print("스템 나누는 중 2/2", flush=True)
        sys.stdout.write("음정 재는 중 50%\r음정 재는 중 100%\r\n")      # a progress bar rewrites its line
        sys.stdout.flush()
        print("", flush=True)
        print("내보냄: /p/가상의-노래/master.wav", flush=True)
        print("다 됐어요 ✓ 日本語 中文", flush=True)
        return 0
    if mode == "fail":
        print("가져오는 중", flush=True)
        print("✗ 곡을 찾지 못했어요: 없는-곡", file=sys.stderr, flush=True)
        return 2
    if mode == "env":
        keys = ["AFTERTAKE_LANG", "AFTERTAKE_PROJECTS", "PYTHONUTF8", "PYTHONIOENCODING", "PYTHONUNBUFFERED", "FAKE_EXTRA"]
        print(json.dumps({"env": {k: os.environ.get(k) for k in keys}, "utf8_mode": sys.flags.utf8_mode,
                          "stdout": sys.stdout.encoding.lower(), "stdin": sys.stdin.encoding.lower(),
                          "title": "가상의 노래", "argv": argv}, ensure_ascii=False))
        return 0
    if mode == "stdin":
        text = sys.stdin.read()
        print("읽는 중", file=sys.stderr, flush=True)
        print(json.dumps({"chars": len(text), "text": text, "parsed": json.loads(text)}, ensure_ascii=False))
        return 0
    if mode == "flood":
        line = "가나다라마바사아자차카타파하 0123456789\n"
        for _ in range((1 << 20) // len(line.encode("utf-8")) + 1):
            sys.stdout.write(line)
            sys.stderr.write(line)
        return 0
    if mode == "flood_utf8":
        # the same text on both pipes, written at the same time: every piece is 7 bytes (stdout) or 5 bytes
        # (stderr), so nearly every write ends inside a 2-, 3- or 4-byte character
        data = (FLOOD_UTF8_LINE * FLOOD_UTF8_LINES).encode("utf-8")

        def pour(stream, size):
            for at in range(0, len(data), size):
                stream.write(data[at:at + size])
                stream.flush()

        writers = [threading.Thread(target=pour, args=(sys.stdout.buffer, 7)),
                   threading.Thread(target=pour, args=(sys.stderr.buffer, 5))]
        for w in writers:
            w.start()
        for w in writers:
            w.join()
        return 0
    if mode == "sleep":
        subprocess.Popen([sys.executable, os.path.abspath(__file__), "heartbeat", argv[1]])
        print("시작", flush=True)
        time.sleep(600)
        return 0
    if mode == "checkup":
        found = {"schema_version": 1, "algorithm": "checkup-v1", "at": "",
                 "checks": [{"check": "sibilance", "name": "ㅅ·ㅈ·ㅊ 소리", "found": 1, "ran": True}],
                 "findings": [{"id": "sibilance-0.5", "check": "sibilance", "scope": "place", "start": 0.5, "end": 0.7,
                               "fmin": 5000, "fmax": 10000, "score": 9, "kind": "noise",
                               "title": "'스' 소리가 날카로운 것 같아요", "detail": "9dB",
                               "chain": [{"kind": "deess", "on": True, "amount": 0.5}]}]}
        path = os.path.join(argv[1], "checkup.json")
        with open(path + ".tmp", "w", encoding="utf-8", newline="\n") as f:
            json.dump(found, f, ensure_ascii=False)
        replace(path + ".tmp", path)
        print("점검 끝: 1곳", flush=True)
        return 0
    if mode == "render" and (render_delay_ms > 0 or render_write_candidate):
        print("render-start", flush=True)
        if render_delay_ms > 0:
            time.sleep(render_delay_ms / 1000)
        if render_write_candidate:
            project, mark_id = argv[1], argv[2]
            expected_mark = None
            idx = 3
            while idx < len(argv):
                if argv[idx] == "--expect-mark" and idx + 1 < len(argv):
                    try:
                        expected_mark = json.loads(argv[idx + 1])
                    except Exception as exc:
                        print(f"invalid --expect-mark: {exc}", file=sys.stderr, flush=True)
                        return 2
                    idx += 2
                else:
                    idx += 1
            try:
                with open(os.path.join(project, "marks.json"), encoding="utf-8") as f:
                    marks_doc = json.load(f)
            except Exception as exc:
                print(f"marks.json read failed: {exc}", file=sys.stderr, flush=True)
                return 2
            _INT_MIN = -(2 ** 63)
            _INT_MAX = 2 ** 63 - 1
            _CARDS = ("declick", "tonal", "attenuate", "denoise", "deess", "deshimmer", "eq", "dyneq", "warmth", "pitch")
            _REFS = ("near", "repeat")
            _KINDS = ("noise", "beat", "melody", "ending", "other")
            _AMOUNTS = ("soft", "normal", "hard")

            def _is_fin(v):
                if not isinstance(v, (int, float)) or isinstance(v, bool):
                    return False
                try:
                    return math.isfinite(float(v))
                except OverflowError:
                    return False

            def _json_i64(v):
                if type(v) is float and v.is_integer():
                    v = int(v)
                return v if type(v) is int and _INT_MIN <= v <= _INT_MAX else None

            def _valid_anchor(anchor):
                if anchor is None:
                    return True
                return (
                    isinstance(anchor, dict)
                    and _json_i64(anchor.get("line")) is not None
                    and _json_i64(anchor.get("word")) is not None
                    and isinstance(anchor.get("text"), str)
                    and _is_fin(anchor.get("word_start"))
                    and _is_fin(anchor.get("offset"))
                    and isinstance(anchor.get("est"), bool)
                )

            def _valid_disk_mark(obj):
                if not isinstance(obj, dict):
                    return False
                if not isinstance(obj.get("id"), str):
                    return False
                if not (_is_fin(obj.get("start")) and _is_fin(obj.get("end"))):
                    return False
                if not isinstance(obj.get("kind"), str) or obj["kind"] not in _KINDS:
                    return False
                if not isinstance(obj.get("amount"), str) or obj["amount"] not in _AMOUNTS:
                    return False
                keep = obj.get("keep")
                if not isinstance(keep, list) or not all(isinstance(x, str) for x in keep):
                    return False
                for req in ("note", "status", "created", "updated"):
                    if not isinstance(obj.get(req), str):
                        return False
                if not _valid_anchor(obj.get("anchor")):
                    return False
                for opt_str in ("requested", "source", "chosen_candidate_id", "harmonics", "stem", "pitch_part"):
                    val = obj.get(opt_str)
                    if val is not None and not isinstance(val, str):
                        return False
                for opt_num in ("fmin", "fmax"):
                    val = obj.get(opt_num)
                    if val is not None and not _is_fin(val):
                        return False
                pitch = obj.get("pitch")
                if pitch is not None and _json_i64(pitch) is None:
                    return False
                chain = obj.get("chain")
                if chain is not None:
                    if not isinstance(chain, list):
                        return False
                    for card in chain:
                        if not isinstance(card, dict):
                            return False
                        if not isinstance(card.get("kind"), str):
                            return False
                        if not isinstance(card.get("on"), bool):
                            return False
                        if not _is_fin(card.get("amount")):
                            return False
                        ref = card.get("ref")
                        if ref is not None and not isinstance(ref, str):
                            return False
                        offset = card.get("offset")
                        if offset is not None and not _is_fin(offset):
                            return False
                return True

            def _valid_marks_file(doc):
                if not isinstance(doc, dict):
                    return False
                sv = _json_i64(doc.get("schema_version"))
                if sv is None or sv > 1:
                    return False
                marks = doc.get("marks")
                if not isinstance(marks, list) or not all(_valid_disk_mark(m) for m in marks):
                    return False
                taken = doc.get("taken_ai_marks")
                if taken is not None and (
                    not isinstance(taken, dict)
                    or not all(isinstance(k, str) and isinstance(v, str) for k, v in taken.items())
                ):
                    return False
                return True

            if not _valid_marks_file(marks_doc):
                print("marks.json invalid schema_version or marks", file=sys.stderr, flush=True)
                return 2
            matches = [m for m in marks_doc["marks"] if isinstance(m, dict) and m.get("id") == mark_id]
            if len(matches) != 1:
                print(f"mark missing or duplicated: {mark_id}", file=sys.stderr, flush=True)
                return 2
            mark = matches[0]
            if expected_mark is not None:
                def _valid_mark(obj, req_disk):
                    if not isinstance(obj, dict):
                        return False
                    if not isinstance(obj.get("id"), str) or not obj["id"]:
                        return False
                    if not (_is_fin(obj.get("start")) and _is_fin(obj.get("end"))):
                        return False
                    if not isinstance(obj.get("kind"), str) or obj["kind"] not in _KINDS:
                        return False
                    if not isinstance(obj.get("amount"), str) or obj["amount"] not in _AMOUNTS:
                        return False
                    keep = obj.get("keep")
                    if not isinstance(keep, list) or not all(isinstance(x, str) for x in keep):
                        return False
                    if not isinstance(obj.get("created"), str):
                        return False
                    if req_disk:
                        for req in ("note", "status", "updated"):
                            if not isinstance(obj.get(req), str):
                                return False
                        if not _valid_anchor(obj.get("anchor")):
                            return False
                        for opt in ("requested", "source", "chosen_candidate_id"):
                            val = obj.get(opt)
                            if val is not None and not isinstance(val, str):
                                return False
                    for opt_num in ("fmin", "fmax"):
                        val = obj.get(opt_num)
                        if val is not None and not _is_fin(val):
                            return False
                    for opt_str in ("harmonics", "stem", "pitch_part"):
                        val = obj.get(opt_str)
                        if val is not None and not isinstance(val, str):
                            return False
                    pitch = obj.get("pitch")
                    if pitch is not None and _json_i64(pitch) is None:
                        return False
                    chain = obj.get("chain")
                    if chain is not None:
                        if not isinstance(chain, list):
                            return False
                        seen = set()
                        for card in chain:
                            if not isinstance(card, dict):
                                return False
                            ck = card.get("kind")
                            if not isinstance(ck, str) or ck not in _CARDS or ck in seen:
                                return False
                            seen.add(ck)
                            if not isinstance(card.get("on"), bool):
                                return False
                            ca = card.get("amount")
                            if not _is_fin(ca) or not (0.0 <= float(ca) <= 1.0):
                                return False
                            ref = card.get("ref")
                            if ref is not None and (not isinstance(ref, str) or ref not in _REFS):
                                return False
                            for ok in ("offset", "cents", "shift_ms"):
                                cv = card.get(ok)
                                if cv is not None and not _is_fin(cv):
                                    return False
                            if card.get("cents") is not None and abs(float(card["cents"])) > 200.0:
                                return False
                            if card.get("shift_ms") is not None and abs(float(card["shift_ms"])) > 120.0:
                                return False
                            if (ref or ("near" if ck == "attenuate" else None)) == "repeat" and card.get("offset") is not None and abs(float(card["offset"])) < 0.5:
                                return False
                            fmt = card.get("formant")
                            if fmt is not None and not isinstance(fmt, bool):
                                return False
                    return True

                def _opt_eq(a, b):
                    return (a is None and b is None) or (a is not None and b is not None and abs(float(a) - float(b)) <= 1e-6)

                def _norm_chain(c):
                    if c is None:
                        return None
                    return sorted(
                        (
                            item["kind"],
                            item["on"],
                            round(float(item["amount"]), 3),
                            None if item.get("cents") is None else round(float(item["cents"]), 2),
                            None if item.get("shift_ms") is None else round(float(item["shift_ms"]), 2),
                            item.get("ref") or ("near" if item["kind"] == "attenuate" else None),
                            None if item.get("offset") is None else round(float(item["offset"]), 3),
                            item.get("formant"),
                        )
                        for item in c
                    )

                try:
                    ok_match = (
                        _valid_mark(expected_mark, False)
                        and _valid_mark(mark, True)
                        and mark["id"] == expected_mark["id"]
                        and mark["created"] == expected_mark["created"]
                        and mark["kind"] == expected_mark["kind"]
                        and mark["amount"] == expected_mark["amount"]
                        and sorted(set(mark["keep"])) == sorted(set(expected_mark["keep"]))
                        and abs(float(mark["start"]) - float(expected_mark["start"])) <= 1e-6
                        and abs(float(mark["end"]) - float(expected_mark["end"])) <= 1e-6
                        and _opt_eq(mark.get("fmin"), expected_mark.get("fmin"))
                        and _opt_eq(mark.get("fmax"), expected_mark.get("fmax"))
                        and mark.get("harmonics") == expected_mark.get("harmonics")
                        and mark.get("stem") == expected_mark.get("stem")
                        and _json_i64(mark.get("pitch")) == _json_i64(expected_mark.get("pitch"))
                        and mark.get("pitch_part") == expected_mark.get("pitch_part")
                        and (mark.get("chain") is None) == (expected_mark.get("chain") is None)
                        and _norm_chain(mark.get("chain")) == _norm_chain(expected_mark.get("chain"))
                    )
                except Exception:
                    ok_match = False
                if not ok_match:
                    print(f"mark changed: {mark_id}", file=sys.stderr, flush=True)
                    return 2
            cdir = os.path.join(project, "candidates")
            os.makedirs(cdir, exist_ok=True)
            rel = f"candidates/cards-{mark_id}.wav"
            with open(os.path.join(project, "audio.wav"), "rb") as src, open(os.path.join(project, rel), "wb") as dst:
                dst.write(src.read())
            cpath = os.path.join(project, "candidates.json")
            if os.path.exists(cpath):
                with open(cpath, encoding="utf-8") as f:
                    cdoc = json.load(f)
            else:
                cdoc = {"schema_version": 1, "candidates": []}
            cid = f"cards-{mark_id}"
            cdoc["candidates"] = [c for c in cdoc.get("candidates", []) if c.get("id") != cid]
            cdoc["candidates"].append({
                "id": cid,
                "mark_id": mark_id,
                "file": rel,
                "label": f"fx-{mark_id}",
                "created": "2026-12-27T00:00:00Z",
                "chain": mark.get("chain"),
            })
            write_json(cpath, cdoc)
        print("render-done", flush=True)
        return 0
    if mode == "master":
        # 완성본: the song copied as master-fake.wav, then master.json (WAV before JSON, as the engine writes)
        project = argv[1]
        write_json(os.path.join(project, "master-args.json"), argv)
        with open(os.path.join(project, "project.json"), encoding="utf-8") as f:
            meta = json.load(f)
        with open(os.path.join(project, meta["audio"]), "rb") as f:
            audio = f.read()
        wav = os.path.join(project, "master-fake.wav")
        with open(wav + ".tmp", "wb") as f:
            f.write(audio)
        replace(wav + ".tmp", wav)
        made = {"schema_version": 1, "created": "2026-12-14T10:00:00.000+09:00", "file": "master-fake.wav",
                "sample_rate": meta["sample_rate"], "channels": meta["channels"], "duration": meta["duration"],
                "inputs": {"fixes": [], "bases": [], "settings": {"denoise": False, "soften": False, "loudness": True,
                                                                  "target": -14.0, "ceiling": -1.0}},
                "changed": [], "loudness": {"on": True, "target": -14.0, "ceiling": -1.0, "before": {"i": -20.0, "tp": -6.0},
                                            "gain_db": 5.0, "after": {"i": -15.0, "tp": -1.0}, "stopped_by_peak": False},
                "warnings": []}
        path = os.path.join(project, "master.json")
        with open(path + ".tmp", "w", encoding="utf-8", newline="\n") as f:
            json.dump(made, f, ensure_ascii=False)
        replace(path + ".tmp", path)
        print("완성본: master-fake.wav", flush=True)
        return 0
    if mode == "stems-local":
        project = argv[1]
        write_json(os.path.join(project, "stems-local-args.json"), argv)
        opts = {}
        i = 2
        while i < len(argv):
            if argv[i] == "--accept-research-weights":
                opts[argv[i]] = "1"
                i += 1
            elif i + 1 < len(argv):
                opts[argv[i]] = argv[i + 1]
                i += 2
            else:
                i += 1
        if opts.get("--mode") == "6stems":
            print("✗ 이 컴퓨터의 로컬 스템 분리(ONNX)는 6stems를 지원하지 않아요.", file=sys.stderr, flush=True)
            return 2
        for line in ("보컬 분리 중… 50% (1/1)", "드럼·베이스 분리 중… 100% (1/1)"):
            print(line, flush=True)
        with open(os.path.join(project, "project.json"), encoding="utf-8") as f:
            meta = json.load(f)
        with open(os.path.join(project, meta["audio"]), "rb") as f:
            audio = f.read()
        parts = ["vocals", "drums", "bass", "other"] if opts.get("--mode") == "4stems" else ["vocals", "instrumental"]
        os.makedirs(os.path.join(project, "stems"), exist_ok=True)
        for part in parts:
            with open(os.path.join(project, "stems", part + ".wav"), "wb") as f:
                f.write(audio)
        old = os.path.join(project, "stems.json")
        backup = None
        if os.path.exists(old):
            with open(old, encoding="utf-8") as f:
                kept = json.load(f)
            write_json(os.path.join(project, "stems.backup.json"), kept)
            src = kept.get("source") or {}
            backup = {"provider": src.get("provider", "suno"), "mode": src.get("mode"),
                      "part_count": len(kept.get("parts", [])), "at": kept.get("at", "")}
        four = opts.get("--mode") == "4stems"
        req_model = opts.get("--model")
        if four and req_model in ("subroformer", "scnet", "htdemucs"):
            model_name = req_model
        elif four:
            model_name = "kim-melband-roformer+scnet-large"
        else:
            model_name = "kim-melband-roformer"
        if model_name == "subroformer":
            weights_lic = "MIT (ArchiMickey/SubRoformer) / MUSDB18-HQ + 500 internal songs trained"
            tier = "dataset_notice"
        elif model_name == "scnet":
            weights_lic = "MIT (starrytong/SCNet#35) / MUSDB18-HQ trained"
            tier = "dataset_notice"
        elif model_name == "htdemucs":
            weights_lic = "Research / MUSDB18 (#327)"
            tier = "author_restricted"
        elif four:
            weights_lic = "MIT (KimberleyJSN #18) / MUSDB18+MoisesDB (#3) + MIT/MUSDB18-HQ (SCNet#35)"
            tier = "dataset_notice"
        else:
            weights_lic = "MIT (KimberleyJSN #18) / MUSDB18+MoisesDB trained (#3)"
            tier = "dataset_notice"
        made = {"schema_version": 1, "generation": "fake01", "at": "2026-12-14T10:00:00Z", "leftover_db": -160.0,
                "parts": [{"part": p, "name": p, "file": "stems/" + p + ".wav", "fix": True, "pitch_ok": True,
                           "alignment": "aligned", "drift_ms": 0.0, "level_db": -6.0, "silent": False} for p in parts],
                "source": {"provider": "local-onnx", "mode": opts.get("--mode"),
                           "model": model_name,
                           "weights_license": weights_lic,
                           "license_tier": tier, "commercial_safe": False,
                           "sample_locked": True, "residual_rms_db": -160.0, "quality": opts.get("--quality")}}
        if backup:
            made["backup"] = backup
        write_json(os.path.join(project, "melody.json"), {"hop": 0.01, "tracks": [
            {"part": "vocals", "name": "보컬", "source": "pitch", "notes": [{"s": 0.5, "e": 0.9, "pitch": 69}]}]})
        write_json(old, made)
        print("로컬 스템 " + str(len(parts)) + "개, 합친 것과 원본의 차이 -160.0dB", flush=True)
        return 0
    if mode == "stems-restore":
        project = argv[1]
        kept = os.path.join(project, "stems.backup.json")
        if not os.path.exists(kept):
            print("✗ 되돌릴 이전 스템이 없어요.", file=sys.stderr, flush=True)
            return 2
        with open(kept, encoding="utf-8") as f:
            data = json.load(f)
        write_json(os.path.join(project, "stems.json"), data)
        os.remove(kept)
        print(json.dumps({"restored": True, "parts": len(data.get("parts", []))}), flush=True)
        return 0
    if mode == "similar":
        project, mark_id = argv[1], argv[2]
        write_json(os.path.join(project, "suggestions.json"), {
            "schema_version": 1,
            "searches": [{
                "mark_id": mark_id,
                "algorithm": "audio-v1",
                "template": [0.2, 0.3],
                "suggestions": [
                    {"id": f"{mark_id}@600", "start": 0.6, "end": 0.7, "score": 0.91},
                    {"id": f"{mark_id}@850", "start": 0.85, "end": 0.95, "score": 0.82},
                ],
            }],
        })
        print(f"비슷한 곳 2개 -> suggestions.json ({mark_id})", flush=True)
        return 0
    if mode == "donors":
        project, mark_id = argv[1], argv[2]
        mark_span = [0.2, 0.3]
        band = None
        marks_path = os.path.join(project, "marks.json")
        if os.path.exists(marks_path):
            with open(marks_path, encoding="utf-8") as f:
                for row in json.load(f).get("marks", []):
                    if row.get("id") == mark_id:
                        mark_span = [row["start"], row["end"]]
                        if row.get("fmin") is not None and row.get("fmax") is not None:
                            band = [row["fmin"], row["fmax"]]
                        break
        write_json(os.path.join(project, "donors.json"), {
            "schema_version": 1,
            "searches": [{
                "mark_id": mark_id,
                "mark": mark_span,
                "band": band,
                "lyrics_offset": 0.0,
                "algorithm": "lyrics-env-v1",
                "donors": [
                    {"id": f"{mark_id}@L2", "line": 2, "section": "후렴", "text": "반복", "start": 1.2, "end": 1.3, "offset": 1.0, "score": 0.86, "flags": []},
                    {"id": f"{mark_id}@L3", "line": 3, "section": "브릿지", "text": "다른", "start": 1.6, "end": 1.7, "offset": 1.4, "score": 0.42, "flags": ["key"]},
                ],
            }],
        })
        print(f"다른 반복 2개 -> donors.json ({mark_id})", flush=True)
        return 0
    if mode == "import":
        args = argv[1:]
        project = None
        provider = None
        tool = None
        terms_url = None
        commercial = False
        sample_locked = False
        paths = []
        i = 0
        while i < len(args):
            a = args[i]
            if a == "--":
                paths = args[i + 1:]
                break
            elif a == "--attach-to" and i + 1 < len(args):
                project = args[i + 1]; i += 2
            elif a == "--provider" and i + 1 < len(args):
                provider = args[i + 1]; i += 2
            elif a == "--tool" and i + 1 < len(args):
                tool = args[i + 1]; i += 2
            elif a == "--terms-url" and i + 1 < len(args):
                terms_url = args[i + 1]; i += 2
            elif a == "--commercial-cleared":
                commercial = True; i += 1
            elif a == "--sample-locked":
                sample_locked = True; i += 1
            elif a in ("--json", "--stems-only", "--midi-only", "--force"):
                i += 1
            else:
                paths.append(a); i += 1
        if not project:
            return 2
        write_json(os.path.join(project, "stems-import-args.json"), argv)
        if any("mismatch" in os.path.basename(p) for p in paths) and sample_locked:
            print("✗ 가져온 스템이 원곡과 샘플 단위로 일치하지 않아 리테이크/음정 수정에 쓸 수 없어요.", file=sys.stderr, flush=True)
            return 1
        with open(os.path.join(project, "project.json"), encoding="utf-8") as f:
            meta = json.load(f)
        with open(os.path.join(project, meta["audio"]), "rb") as f:
            audio = f.read()
        os.makedirs(os.path.join(project, "stems"), exist_ok=True)
        for part in ("vocals", "instrumental"):
            with open(os.path.join(project, "stems", part + ".wav"), "wb") as f:
                f.write(audio)
        src = {"provider": provider or "import", "sample_locked": sample_locked}
        if tool:
            src["tool"] = tool
        if terms_url:
            src["terms_url"] = terms_url
        if commercial:
            src["commercial_safe"] = True
            src["license_tier"] = "cleared"
        else:
            src["commercial_safe"] = False
            src["license_tier"] = "unverified"
        made = {
            "schema_version": 1,
            "generation": "extfake1",
            "at": "2026-12-16T05:00:00Z",
            "parts": [{"part": p, "name": p, "file": "stems/" + p + ".wav", "fix": True, "pitch_ok": sample_locked}
                      for p in ("vocals", "instrumental")],
            "source": src,
        }
        write_json(os.path.join(project, "stems.json"), made)
        print(json.dumps({"folder": project, "attached": True, "mix": None, "stems": [os.path.basename(p) for p in paths], "midi": [], "skipped": []}), flush=True)
        return 0
    if mode == "stems-custom":
        project = argv[1]
        args = argv[2:]
        runner_id = None
        sample_locked = None
        i = 0
        while i < len(args):
            a = args[i]
            if a == "--runner" and i + 1 < len(args):
                runner_id = args[i + 1]; i += 2
            elif a == "--sample-locked" and i + 1 < len(args):
                sample_locked = args[i + 1]; i += 2
            elif a == "--json":
                i += 1
            else:
                i += 1
        write_json(os.path.join(project, "stems-custom-args.json"), argv)
        with open(os.path.join(project, "project.json"), encoding="utf-8") as f:
            meta = json.load(f)
        with open(os.path.join(project, meta["audio"]), "rb") as f:
            audio = f.read()
        os.makedirs(os.path.join(project, "stems"), exist_ok=True)
        for part in ("vocals", "instrumental"):
            with open(os.path.join(project, "stems", part + ".wav"), "wb") as f:
                f.write(audio)
        locked = sample_locked != "off"
        made = {
            "schema_version": 1,
            "generation": "custfake1",
            "at": "2026-12-17T01:00:00Z",
            "parts": [{"part": p, "name": p, "file": "stems/" + p + ".wav", "fix": True, "pitch_ok": locked}
                      for p in ("vocals", "instrumental")],
            "source": {
                "provider": "external",
                "tool": "Custom Runner",
                "runner_id": runner_id,
                "commercial_safe": False,
                "license_tier": "unverified",
                "sample_locked": locked,
            },
        }
        write_json(os.path.join(project, "stems.json"), made)
        print(json.dumps({"runner_id": runner_id, "sample_locked": locked}), flush=True)
        return 0
    if mode == "add-candidate":
        project = argv[1]
        wav_src = argv[2]
        write_json(os.path.join(project, "add-candidate-args.json"), argv)
        label = "직접 부른 목소리"
        mark_id = None
        retake_range = None
        i = 3
        while i < len(argv):
            a = argv[i]
            if a == "--label" and i + 1 < len(argv):
                label = argv[i + 1]; i += 2
            elif a == "--mark" and i + 1 < len(argv):
                mark_id = argv[i + 1]; i += 2
            elif a == "--retake-range" and i + 2 < len(argv):
                retake_range = [float(argv[i + 1]), float(argv[i + 2])]; i += 3
            elif a in ("--offset", "--xfade-ms", "--stem-generation") and i + 1 < len(argv):
                i += 2
            elif a in ("--no-align", "--json"):
                i += 1
            else:
                i += 1
        os.makedirs(os.path.join(project, "candidates"), exist_ok=True)
        out_rel = "candidates/retake-fake.wav"
        out_abs = os.path.join(project, out_rel)
        time.sleep(retake_delay_ms / 1000)
        with open(wav_src, "rb") as src, open(out_abs + ".tmp", "wb") as dst:
            dst.write(src.read())
        replace(out_abs + ".tmp", out_abs)
        cand_path = os.path.join(project, "candidates.json")
        doc = {"schema_version": 1, "candidates": []}
        if os.path.exists(cand_path):
            with open(cand_path, encoding="utf-8") as f:
                doc = json.load(f)
        entry = {
            "id": "retake-fake",
            "label": label,
            "file": out_rel,
            "created": "2026-12-16T05:00:00Z",
        }
        if mark_id:
            entry["mark_id"] = mark_id
        if retake_range:
            entry["region"] = retake_range
        doc.setdefault("schema_version", 1)
        doc.setdefault("candidates", []).append(entry)
        write_json(cand_path, doc)
        print(json.dumps({"id": "retake-fake", "file": out_rel, "mark_id": mark_id}), flush=True)
        return 0
    if mode == "heartbeat":
        n = 0
        while True:
            n += 1
            with open(argv[1], "w", encoding="utf-8") as f:
                f.write(str(n))
            time.sleep(0.05)
    print("✗ 모르는 명령: " + mode, file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
