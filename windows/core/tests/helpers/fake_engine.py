"""A stand-in for the engine, for windows/core/tests/engine_process.rs: it prints, fails, reads and waits the
way the real one does, and nothing else. Standard library only; runs on Python 3.9 and later.

    fake_engine.py progress            lines as the engine prints them while it works
    fake_engine.py fail                a failure: the reason on stderr, exit code 2
    fake_engine.py env --json          what it was told through the environment, as JSON
    fake_engine.py stdin --json        what it read from standard input, as JSON
    fake_engine.py flood               a megabyte on each of stdout and stderr
    fake_engine.py sleep <file>        starts a helper of its own that keeps writing to <file>, then waits
"""
import json
import os
import subprocess
import sys
import time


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
    if mode == "sleep":
        subprocess.Popen([sys.executable, os.path.abspath(__file__), "heartbeat", argv[1]])
        print("시작", flush=True)
        time.sleep(600)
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
