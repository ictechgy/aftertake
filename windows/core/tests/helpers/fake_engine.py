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
"""
import json
import os
import subprocess
import sys
import threading
import time

# flood_utf8: one line of 1-, 2-, 3- and 4-byte characters, written this many times (engine_process.rs knows both)
FLOOD_UTF8_LINE = "가나다 é ü 日本語 🎵🎸 한글-ㅅㅆ 끝\n"
FLOOD_UTF8_LINES = 6000


def main(argv):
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
        os.replace(path + ".tmp", path)
        print("점검 끝: 1곳", flush=True)
        return 0
    if mode == "master":
        # 완성본: the song copied as master-fake.wav, then master.json (WAV before JSON, as the engine writes)
        project = argv[1]
        with open(os.path.join(project, "project.json"), encoding="utf-8") as f:
            meta = json.load(f)
        with open(os.path.join(project, meta["audio"]), "rb") as f:
            audio = f.read()
        wav = os.path.join(project, "master-fake.wav")
        with open(wav + ".tmp", "wb") as f:
            f.write(audio)
        os.replace(wav + ".tmp", wav)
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
        os.replace(path + ".tmp", path)
        print("완성본: master-fake.wav", flush=True)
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
