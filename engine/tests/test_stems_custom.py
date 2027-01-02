"""Tests for user-configured custom external stem runners (Option A)."""
from __future__ import annotations

import asyncio
import hashlib
import json
import os
import socket
import sys
import threading
import time
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import candidates, cli, master, mcp_server, stems, stems_custom
from aftertake_engine.project import Project, ProjectError, decode, encode, read_json, write_json
from aftertake_engine.stems_local import StemsCancelled
from oshelp import symlink

SR = 48000


def _song(tmp_path: Path, slug: str = "song", sec: float = 1.0) -> Project:
    root = tmp_path / "projects" / slug
    t = np.arange(int(sec * SR)) / SR
    voc = 0.25 * np.sin(2 * np.pi * 220 * t)
    inst = 0.20 * np.sin(2 * np.pi * 110 * t)
    mix = np.stack([voc + inst, voc + inst], axis=1).astype(np.float32)
    encode(mix, root / "audio.wav", SR)
    encode(np.stack([voc, voc], axis=1).astype(np.float32), root / "truth_vocals.wav", SR)
    encode(np.stack([inst, inst], axis=1).astype(np.float32), root / "truth_inst.wav", SR)
    write_json(root / "project.json", {
        "schema_version": 1,
        "title": "Test Song",
        "slug": slug,
        "audio": "audio.wav",
        "sample_rate": SR,
        "channels": 2,
        "duration": sec,
    })
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    return Project(root)


def test_stem_filename_recognition_supports_audio_separator_and_demucs_aliases():
    assert stems._split_stem_part("audio_(Vocals)_bs_roformer_ep_317.wav")[1] == "vocals"
    assert stems._split_stem_part("audio_(Instrumental)_bs_roformer_ep_317.wav")[1] == "instrumental"
    assert stems._split_stem_part("track_(No_Vocals)_demucs.wav")[1] == "instrumental"
    assert stems._split_stem_part("no_vocals.wav")[1] == "instrumental"
    assert stems._split_stem_part("accompaniment.wav")[1] == "instrumental"


def test_custom_runner_crud_validation_and_symlink_guards(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))

    assert stems_custom.load_runners() == []

    saved = stems_custom.upsert_runner({
        "name": "My BS-RoFormer",
        "executable": sys.executable,
        "args": ["script.py", "--in", "{input}", "--out", "{output_dir}", "--sr", "{sample_rate}"],
        "sample_locked": "auto",
        "terms_url": "https://example.com/terms",
        "commercial_cleared": True,
        "timeout_seconds": 120,
    })
    assert saved["id"] == "my-bs-roformer"
    assert len(stems_custom.load_runners()) == 1

    # Invalid runner configurations fail loudly
    bad_payloads = [
        {"name": "", "executable": sys.executable, "args": ["{input}", "{output_dir}"]},
        {"id": "BAD ID!", "name": "x", "executable": sys.executable, "args": ["{input}", "{output_dir}"]},
        {"name": "x", "executable": sys.executable, "args": ["{input}"]},
        {"name": "x", "executable": sys.executable, "args": ["{output_dir}"]},
        {"name": "x", "executable": sys.executable, "args": ["{input}", "{output_dir}"], "sample_locked": "invalid"},
        {"name": "x", "executable": sys.executable, "args": ["{input}", "{output_dir}"], "terms_url": "file:///etc/passwd"},
        {"name": "x", "executable": sys.executable, "args": ["{input}", "{output_dir}"], "timeout_seconds": 2},
    ]
    for bad in bad_payloads:
        with pytest.raises(ProjectError):
            stems_custom.upsert_runner(bad)

    assert stems_custom.remove_runner("my-bs-roformer") is True
    assert stems_custom.remove_runner("my-bs-roformer") is False
    assert stems_custom.load_runners() == []

    # Symlink config is refused
    cfg.unlink(missing_ok=True)
    target = tmp_path / "other.json"
    write_json(target, {"schema_version": 1, "runners": []})
    symlink(cfg, target)
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        stems_custom.load_runners()


def test_custom_runner_execution_lossless_nested_backup_and_modes(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "custom-song")

    # Runner 1: nested Demucs-like output dir with `vocals.wav` + `no_vocals.wav`, lossless exact sum
    lossless_script = tmp_path / "lossless_runner.py"
    lossless_script.write_text(
        f"TRUTH_VOC = {str(p.root / 'truth_vocals.wav')!r}\n"
        f"TRUTH_INST = {str(p.root / 'truth_inst.wav')!r}\n"
        "import shutil, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "sub = out / 'htdemucs' / inp.stem\n"
        "sub.mkdir(parents=True, exist_ok=True)\n"
        "shutil.copyfile(TRUTH_VOC, sub / 'vocals.wav')\n"
        "shutil.copyfile(TRUTH_INST, sub / 'no_vocals.wav')\n"
        "print('separated cleanly')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "demucs-lossless",
        "name": "Local Separator CLI",
        "executable": sys.executable,
        "args": [str(lossless_script), "{input}", "{output_dir}"],
        "sample_locked": "auto",
        "terms_url": "https://example.com/my-model",
        "commercial_cleared": True,
    })

    # Seed an existing Suno stem set first so we verify backup creation on custom runner overwrite
    stems.import_stems(p, [p.root / "truth_vocals.wav"], {"clip_id": "suno-prev", "mode": "vocals"}, log=lambda *_: None)
    assert stems.read(p)["source"]["provider"] == "suno"

    res = stems_custom.run_custom_stem_runner(p, "demucs-lossless", log=lambda *_: None)
    assert res["source"]["provider"] == "external"
    assert res["source"]["tool"] == "Local Separator CLI"
    assert res["source"]["runner_id"] == "demucs-lossless"
    assert res["source"]["commercial_safe"] is True
    assert res["source"]["sample_locked"] is True
    assert {pt["part"] for pt in res["parts"]} == {"vocals", "instrumental"}
    assert all(pt["pitch_ok"] is True for pt in res["parts"])
    assert stems.read(p).get("backup") is not None

    # Restore previous stems from backup works cleanly
    restored = stems.restore_stems_backup(p, log=lambda *_: None)
    assert restored["source"]["provider"] == "suno"

    # Runner 2: audio-separator filenames with non-matching audio (only triggers SampleLockRefused on require)
    lossy_script = tmp_path / "lossy_runner.py"
    lossy_script.write_text(
        f"TRUTH_VOC = {str(p.root / 'truth_vocals.wav')!r}\n"
        "import shutil, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "out.mkdir(parents=True, exist_ok=True)\n"
        "# Swap stems or drop instrumental energy: still aligned partially, but fails sample lock sum\n"
        "shutil.copyfile(TRUTH_VOC, out / 'audio_(Vocals)_bs_roformer.wav')\n"
        "shutil.copyfile(TRUTH_VOC, out / 'audio_(Instrumental)_bs_roformer.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "roformer-lossy",
        "name": "audio-separator BS-RoFormer",
        "executable": sys.executable,
        "args": [str(lossy_script), "{input}", "{output_dir}"],
        "sample_locked": "auto",
    })
    with pytest.raises(stems.SampleLockRefused):
        stems_custom.run_custom_stem_runner(p, "roformer-lossy", sample_locked_override="require", log=lambda *_: None)

    fallback_res = stems_custom.run_custom_stem_runner(p, "roformer-lossy", log=lambda *_: None)
    assert fallback_res["source"].get("sample_locked") is not True
    assert {pt["part"] for pt in fallback_res["parts"]} == {"vocals", "instrumental"}
    assert np.allclose(decode(p.root / fallback_res["parts"][0]["file"], SR, 2).shape[0], SR)


def test_custom_runner_failures_cancel_and_cli(tmp_path, monkeypatch, capsys):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "cli-song")

    # Symlink-only (or Windows junction-only) output is skipped and refused
    outside_dir = tmp_path / "outside_stems"
    outside_dir.mkdir()
    outside_voc = outside_dir / "vocals.wav"
    outside_voc.write_bytes((p.root / "truth_vocals.wav").read_bytes())
    sym_script = tmp_path / "sym_runner.py"
    sym_script.write_text(
        f"OUTSIDE_VOC = {str(outside_voc)!r}\n"
        f"OUTSIDE_DIR = {str(outside_dir)!r}\n"
        "import os, subprocess, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "try:\n"
        "    os.symlink(OUTSIDE_VOC, out / 'vocals.wav')\n"
        "except OSError:\n"
        "    if sys.platform != 'win32':\n"
        "        raise\n"
        "    subprocess.run(\n"
        "        ['cmd', '/c', 'mklink', '/J', str(out / 'linked_stems'), OUTSIDE_DIR],\n"
        "        check=True,\n"
        "        stdout=subprocess.DEVNULL,\n"
        "        stderr=subprocess.DEVNULL,\n"
        "    )\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "sym-only",
        "name": "Symlink Runner",
        "executable": sys.executable,
        "args": [str(sym_script), "{input}", "{output_dir}"],
    })
    with pytest.raises(ProjectError, match="만들지 않았어요"):
        stems_custom.run_custom_stem_runner(p, "sym-only", log=lambda *_: None)

    # Non-zero exit raises ProjectError cleanly
    fail_script = tmp_path / "fail_runner.py"
    fail_script.write_text("import sys; print('model crash detail'); sys.exit(3)\n", encoding="utf-8", newline="\n")
    stems_custom.upsert_runner({
        "id": "fail-cli",
        "name": "Fail Runner",
        "executable": sys.executable,
        "args": [str(fail_script), "{input}", "{output_dir}"],
    })
    with pytest.raises(ProjectError, match="model crash detail"):
        stems_custom.run_custom_stem_runner(p, "fail-cli", log=lambda *_: None)

    # CLI end-to-end: add -> list -> stems-custom -> remove
    ok_script = tmp_path / "ok_runner.py"
    ok_script.write_text(
        f"TRUTH_VOC = {str(p.root / 'truth_vocals.wav')!r}\n"
        f"TRUTH_INST = {str(p.root / 'truth_inst.wav')!r}\n"
        "import shutil, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "shutil.copyfile(TRUTH_VOC, out / 'vocals.wav')\n"
        "shutil.copyfile(TRUTH_INST, out / 'instrumental.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    assert cli.main([
        "stem-runners", "add",
        "--id", "cli-ok",
        "--name", "CLI Ok Runner",
        "--executable", sys.executable,
        "--arg", str(ok_script),
        "--arg", "{input}",
        "--arg", "{output_dir}",
        "--json",
    ]) == 0
    added = json.loads(capsys.readouterr().out)
    assert added["id"] == "cli-ok"

    assert cli.main(["stem-runners", "list", "--json"]) == 0
    listed = json.loads(capsys.readouterr().out)
    assert any(r["id"] == "cli-ok" for r in listed["runners"])

    assert cli.main(["stems-custom", "cli-song", "--runner", "cli-ok", "--json"]) == 0
    ran = json.loads(capsys.readouterr().out)
    assert ran["source"]["runner_id"] == "cli-ok" and ran["source"]["sample_locked"] is True

    assert cli.main(["stem-runners", "remove", "cli-ok", "--json"]) == 0
    rm = json.loads(capsys.readouterr().out)
    assert rm == {"removed": True, "id": "cli-ok"}


def test_stem_filename_recognition_prioritizes_parenthesized_part_over_model_suffix():
    assert stems._split_stem_part_detail("audio_(Instrumental)_Kim_Vocal_2.wav") == ("audio", "instrumental", 1, None)
    assert stems._split_stem_part_detail("audio_(Vocals)_UVR-MDX-NET-Inst_1.wav") == ("audio", "vocals", 1, None)
    assert stems._split_stem_part_detail("audio_(Vocals)_UVR-MDX-NET-Inst_HQ_3.wav") == ("audio", "vocals", 1, None)
    assert stems._split_stem_part_detail("audio_(Vocals)_model_bs_roformer_ep_317_sdr_12.9755.wav") == ("audio", "vocals", 1, None)
    assert stems._split_stem_part_detail("song_vocals_2.wav") == ("song", "vocals", 2, None)
    assert stems._split_stem_part_detail("song (vocals) (take 2).wav") == ("song", "vocals", 2, None)


def test_custom_runner_strict_validation_and_slug65_parity(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))

    slug = stems_custom.slugify_runner_id("a" * 80)
    assert len(slug) == 64 and slug == "a" * 64

    bad_payloads = [
        {"name": 123, "executable": sys.executable, "args": ["{input}", "{output_dir}"]},
        {"name": "bad-exe", "executable": 42, "args": ["{input}", "{output_dir}"]},
        {"name": "bad-bool", "executable": sys.executable, "args": ["{input}", "{output_dir}"], "commercial_cleared": "false"},
        {"name": "bad-int-bool", "executable": sys.executable, "args": ["{input}", "{output_dir}"], "commercial_cleared": 1},
        {"name": "bad-timeout-bool", "executable": sys.executable, "args": ["{input}", "{output_dir}"], "timeout_seconds": True},
    ]
    for bad in bad_payloads:
        with pytest.raises(ProjectError):
            stems_custom.upsert_runner(bad)

    for bad_sv in (0, 99, "1", True):
        write_json(cfg, {"schema_version": bad_sv, "runners": []})
        with pytest.raises(ProjectError):
            stems_custom.load_runners()


def test_custom_runner_is_told_which_ffmpeg_to_use(tmp_path, monkeypatch):
    """By its full path, since a source build's ffmpeg has a versioned file name; over one set outside."""
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(tmp_path / "cfg" / "stem_runners.json"))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "ffmpeg-song")
    named = tmp_path / "tools" / "ffmpeg-macos-aarch64-v9.0"
    monkeypatch.setattr(stems_custom, "ffmpeg", lambda: str(named))
    monkeypatch.setenv("AFTERTAKE_FFMPEG", "/somewhere/else/ffmpeg")
    seen = tmp_path / "env.json"
    script = tmp_path / "show_env.py"
    script.write_text(
        "import json, os, shutil, sys\n"
        "from pathlib import Path\n"
        f"Path({str(seen)!r}).write_text(json.dumps([os.environ['AFTERTAKE_FFMPEG'], os.environ['PATH']]), encoding='utf-8')\n"
        f"shutil.copyfile({str(p.root / 'truth_vocals.wav')!r}, Path(sys.argv[2]) / 'vocals.wav')\n"
        f"shutil.copyfile({str(p.root / 'truth_inst.wav')!r}, Path(sys.argv[2]) / 'instrumental.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "env-runner", "name": "Env Runner", "executable": sys.executable,
        "args": [str(script), "{input}", "{output_dir}"],
    })
    stems_custom.run_custom_stem_runner(p, "env-runner", log=lambda *_: None)
    ffmpeg_env, path_env = json.loads(seen.read_text(encoding="utf-8"))
    assert ffmpeg_env == str(named)
    assert path_env.split(os.pathsep)[0] == str(named.parent)


def test_custom_runner_input_isolation_and_expected_sha256(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "iso-song")
    orig_sha = hashlib.sha256(p.audio_path.read_bytes()).hexdigest()

    clobber_script = tmp_path / "clobber_input.py"
    clobber_script.write_text(
        f"TRUTH_VOC = {str(p.root / 'truth_vocals.wav')!r}\n"
        f"TRUTH_INST = {str(p.root / 'truth_inst.wav')!r}\n"
        "import shutil, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "inp.write_bytes(b'corrupted-temp-copy')\n"
        "out.mkdir(parents=True, exist_ok=True)\n"
        "shutil.copyfile(TRUTH_VOC, out / 'vocals.wav')\n"
        "shutil.copyfile(TRUTH_INST, out / 'instrumental.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "clobber-ok",
        "name": "Temp Input Clobber Runner",
        "executable": sys.executable,
        "args": [str(clobber_script), "{input}", "{output_dir}"],
    })
    res = stems_custom.run_custom_stem_runner(p, "clobber-ok", log=lambda *_: None)
    assert res["source"]["sample_locked"] is True
    assert hashlib.sha256(p.audio_path.read_bytes()).hexdigest() == orig_sha

    with pytest.raises(ProjectError):
        stems.import_stems(
            p,
            [p.root / "truth_vocals.wav"],
            {"provider": "external", "tool": "manual"},
            expected_audio_sha256="0" * 64,
            log=lambda *_: None,
        )


def test_custom_runner_cancel_and_early_eof_timeout_kill_process_tree(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "proc-song")

    # Runner spawns a grandchild that connects back to our loopback server, writes b"ready\n", then blocks on recv.
    # Closing stdout immediately tests early EOF; when the tree is terminated, the OS closes the grandchild socket.
    child_script = tmp_path / "child_holder.py"
    child_script.write_text(
        "import socket, sys, time\n"
        "port = int(sys.argv[1])\n"
        "s = socket.create_connection(('127.0.0.1', port), timeout=5)\n"
        "s.sendall(b'ready\\n')\n"
        "s.settimeout(30)\n"
        "while s.recv(64):\n"
        "    time.sleep(0.05)\n",
        encoding="utf-8",
        newline="\n",
    )
    parent_script = tmp_path / "parent_holder.py"
    parent_script.write_text(
        f"CHILD = {str(child_script)!r}\n"
        "import subprocess, sys\n"
        "port = sys.argv[3]\n"
        "close_stdio = sys.argv[4] == 'close'\n"
        "if close_stdio:\n"
        "    sys.stdout.close()\n"
        "    sys.stderr.close()\n"
        "c = subprocess.Popen([sys.executable, CHILD, port], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n"
        "c.wait()\n",
        encoding="utf-8",
        newline="\n",
    )

    def _run_and_verify_kill(runner_id: str, close_stdio: bool, on_ready) -> float:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as srv:
            srv.bind(("127.0.0.1", 0))
            srv.listen(1)
            srv.settimeout(10.0)
            port = srv.getsockname()[1]

            stems_custom.upsert_runner({
                "id": runner_id,
                "name": runner_id,
                "executable": sys.executable,
                "args": [str(parent_script), "{input}", "{output_dir}", str(port), "close" if close_stdio else "keep"],
                "timeout_seconds": 3 if close_stdio else 60,
            })

            conn_box: list[socket.socket] = []
            ready_evt = threading.Event()
            done_evt = threading.Event()

            def _accept_worker() -> None:
                try:
                    conn, _ = srv.accept()
                    conn.settimeout(10.0)
                    buf = conn.recv(16)
                    assert buf == b"ready\n"
                    conn_box.append(conn)
                    ready_evt.set()
                    done_evt.wait(timeout=15.0)
                except OSError:
                    ready_evt.set()

            t = threading.Thread(target=_accept_worker, daemon=True)
            t.start()
            t0 = time.monotonic()
            try:
                elapsed = on_ready(ready_evt, t0)
                assert ready_evt.is_set() and len(conn_box) == 1
                conn = conn_box[0]
                conn.settimeout(5.0)
                try:
                    tail_bytes = conn.recv(64)
                except (ConnectionResetError, BrokenPipeError):
                    # Forced Windows Job Object / TerminateProcess teardown can emit TCP RST on loopback.
                    tail_bytes = b""
                assert tail_bytes == b""
                return elapsed
            finally:
                done_evt.set()
                for c in conn_box:
                    c.close()
                t.join(timeout=2.0)

    # 1. Cooperative cancel kills grandchild tree promptly
    cancelled = threading.Event()

    def _run_cancel(ready_evt: threading.Event, t0: float) -> float:
        def _cancel_once_ready() -> bool:
            if ready_evt.is_set():
                cancelled.set()
            return cancelled.is_set()

        with pytest.raises(StemsCancelled):
            stems_custom.run_custom_stem_runner(p, "cancel-tree", cancel_check=_cancel_once_ready, log=lambda *_: None)
        return time.monotonic() - t0

    cancel_elapsed = _run_and_verify_kill("cancel-tree", False, _run_cancel)
    assert cancel_elapsed < 10.0

    # 2. Early stdout/stderr EOF still enforces deadline timeout and kills grandchild tree
    monkeypatch.setattr(stems_custom, "MIN_TIMEOUT", 1)

    def _run_timeout(ready_evt: threading.Event, t0: float) -> float:
        with pytest.raises(ProjectError, match="초과"):
            stems_custom.run_custom_stem_runner(p, "timeout-tree", log=lambda *_: None)
        return time.monotonic() - t0

    timeout_elapsed = _run_and_verify_kill("timeout-tree", True, _run_timeout)
    assert 2.0 <= timeout_elapsed < 12.0


def test_custom_runner_provenance_snapshot_and_master_preserve_runner_id(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "master-song", sec=2.0)
    write_json(p.root / "marks.json", {
        "schema_version": 1,
        "marks": [{"id": "m1", "start": 0.4, "end": 0.8, "kind": "noise", "note": ""}],
    })
    write_json(p.root / "lyrics.json", {"lines": []})

    script = tmp_path / "master_runner.py"
    script.write_text(
        f"TRUTH_VOC = {str(p.root / 'truth_vocals.wav')!r}\n"
        f"TRUTH_INST = {str(p.root / 'truth_inst.wav')!r}\n"
        "import shutil, sys\n"
        "from pathlib import Path\n"
        "out = Path(sys.argv[2])\n"
        "out.mkdir(parents=True, exist_ok=True)\n"
        "shutil.copyfile(TRUTH_VOC, out / 'vocals.wav')\n"
        "shutil.copyfile(TRUTH_INST, out / 'instrumental.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "custom-prov-runner",
        "name": "Cleared Local Tool",
        "executable": sys.executable,
        "args": [str(script), "{input}", "{output_dir}"],
        "terms_url": "https://example.com/custom-terms",
        "commercial_cleared": True,
    })
    stems_res = stems_custom.run_custom_stem_runner(p, "custom-prov-runner", log=lambda *_: None)

    snap = stems.provenance_snapshot(p)
    assert snap["runner_id"] == "custom-prov-runner"
    assert snap["tool"] == "Cleared Local Tool"
    assert snap["terms_url"] == "https://example.com/custom-terms"

    cand_wav = tmp_path / "stem_cand.wav"
    encode(decode(p.audio_path, SR, 2), cand_wav, SR)
    cand = candidates.add_candidate(
        p,
        cand_wav,
        "custom stem fix",
        "m1",
        extra={"stem": {"part": "vocals", "name": "보컬", "generation": stems_res["generation"], "pitch_ok": True}},
    )
    marks_doc = read_json(p.root / "marks.json")
    marks_doc["marks"][0]["chosen_candidate_id"] = cand["id"]
    write_json(p.root / "marks.json", marks_doc)

    built = master.build(p)
    for rec in (built["stem_provenance"], read_json(p.root / "master.json")["stem_provenance"]):
        assert rec["runner_id"] == "custom-prov-runner"
        assert rec["tool"] == "Cleared Local Tool"
        assert rec["terms_url"] == "https://example.com/custom-terms"
        assert rec["commercial_safe"] is True
        assert rec["used_in_master"] is True


def test_mcp_profiles_exclude_custom_stem_runners():
    forbidden = ("stems_custom", "custom_stem", "stem_runner")
    for profile in mcp_server.PROFILES:
        tools = asyncio.run(mcp_server.build_server(profile).list_tools())
        assert tools
        for tool in tools:
            haystack = f"{tool.name} {tool.description or ''}".lower()
            for token in forbidden:
                assert token not in haystack, f"profile={profile} tool={tool.name} exposed {token}"


def test_stale_runner_temp_cleanup_removes_dead_pid_and_keeps_live_pid(tmp_path):
    import os

    dead_dir = tmp_path / "aftertake-runner-dead"
    dead_dir.mkdir()
    (dead_dir / ".pid").write_text("99999999\n", encoding="utf-8", newline="\n")
    (dead_dir / "stems.wav").write_bytes(b"stale")

    live_dir = tmp_path / "aftertake-runner-live"
    live_dir.mkdir()
    (live_dir / ".pid").write_text(f"{os.getpid()}\n", encoding="utf-8", newline="\n")

    old_nopid = tmp_path / "aftertake-runner-old-nopid"
    old_nopid.mkdir()
    fresh_nopid = tmp_path / "aftertake-runner-fresh-nopid"
    fresh_nopid.mkdir()

    other_dir = tmp_path / "aftertake-other-dir"
    other_dir.mkdir()
    symlink(tmp_path / "aftertake-runner-symlink", other_dir)

    old_ts = time.time() - 8000.0
    import os as _stdlib_os
    _stdlib_os.utime(old_nopid, (old_ts, old_ts))

    removed = stems_custom._cleanup_stale_runner_temps(tmp_path, max_age_s=7200.0)
    assert removed == 2
    assert not dead_dir.exists()
    assert not old_nopid.exists()
    assert live_dir.exists()
    assert fresh_nopid.exists()
    assert other_dir.exists()
    if (tmp_path / "aftertake-runner-symlink").is_symlink():
        assert (tmp_path / "aftertake-runner-symlink").is_symlink()


def test_mcp_import_stems_rejects_commercial_cleared(tmp_path, monkeypatch):
    from mcp.server.mcpserver.exceptions import ToolError

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "mcp-clearance")
    stems_dir = tmp_path / "ext_stems"
    stems_dir.mkdir()
    (stems_dir / "vocals.wav").write_bytes((p.root / "truth_vocals.wav").read_bytes())
    (stems_dir / "instrumental.wav").write_bytes((p.root / "truth_inst.wav").read_bytes())

    with pytest.raises(ToolError, match="commercial_cleared"):
        mcp_server.import_stems(p.root.name, str(stems_dir), commercial_cleared=True, sample_locked=True)

    res = mcp_server.import_stems(p.root.name, str(stems_dir), tool="DAW", commercial_cleared=False, sample_locked=True)
    assert res["source"].get("commercial_safe") is not True
    assert res["source"].get("sample_locked") is True


def test_stem_runners_shared_contract_cases(tmp_path, monkeypatch):
    contract_path = Path(__file__).resolve().parents[2] / "contract" / "cases" / "stem-runners.json"
    cases = json.loads(contract_path.read_text(encoding="utf-8"))

    for item in cases["slugs"]:
        assert stems_custom.slugify_runner_id(item["input"]) == item["expected"]

    for item in cases["valid_runners"]:
        assert stems_custom.validate_runner(item["input"]) == item["expected"]

    for item in cases["invalid_runners"]:
        with pytest.raises(ProjectError, match="."):
            stems_custom.validate_runner(item["runner"])

    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    for item in cases["invalid_docs"]:
        write_json(cfg, item["doc"])
        with pytest.raises(ProjectError, match="."):
            stems_custom.load_runners()


def test_deformer_12stem_filename_mapping_and_complementary_merges(tmp_path):
    p = _song(tmp_path, "deformer-12stem")
    t = np.arange(SR) / SR
    stems_dir = tmp_path / "deformer_out"
    stems_dir.mkdir()
    names = [
        "drums", "bass", "vocals", "piano", "ac_guitar", "e_guitar",
        "wind", "pitched_perc", "keys", "sitar", "sfx", "strings",
    ]
    for i, name in enumerate(names):
        freq = 110.0 * (i + 1)
        sig = 0.05 * np.sin(2 * np.pi * freq * t)
        encode(np.stack([sig, sig], axis=1).astype(np.float32), stems_dir / f"{name}.wav", SR)

    res = stems.import_stems(
        p,
        stems_dir,
        source={
            "provider": "external",
            "tool": "DeFormer CLI (비상업·연구용)",
            "runner_id": "deformer-cli",
            "terms_url": "https://huggingface.co/facebook/DeFormer",
            "commercial_safe": True,
        },
        sample_locked=False,
    )
    assert res["skipped"] == []
    by_part = {entry["part"]: entry for entry in res["parts"]}
    assert {"drums", "bass", "vocals", "guitar", "keyboard", "woodwinds", "percussion", "other", "fx", "strings"} <= set(by_part)

    # Complementary pairs must merge both subparts instead of dropping one as a competing take.
    guitar_files = {item["source_file"] for item in by_part["guitar"]["takes"]}
    assert guitar_files == {"ac_guitar.wav", "e_guitar.wav"}
    assert "ac_guitar.wav" in by_part["guitar"]["source_file"]
    assert "e_guitar.wav" in by_part["guitar"]["source_file"]

    keyboard_files = {item["source_file"] for item in by_part["keyboard"]["takes"]}
    assert keyboard_files == {"piano.wav", "keys.wav"}
    assert "piano.wav" in by_part["keyboard"]["source_file"]
    assert "keys.wav" in by_part["keyboard"]["source_file"]

    assert by_part["woodwinds"]["source_file"] == "wind.wav"
    assert by_part["percussion"]["source_file"] == "pitched_perc.wav"
    assert by_part["other"]["source_file"] == "sitar.wav"
    assert by_part["fx"]["source_file"] == "sfx.wav"

    # Even if commercial_safe=True was passed, DeFormer stays author_restricted / False.
    assert res["source"]["license_tier"] == "author_restricted"
    assert res["source"]["commercial_safe"] is False


def test_deformer_license_classification_forces_author_restricted():
    from aftertake_engine import models

    assert models.classify_license("CC BY-NC 4.0") == "author_restricted"
    assert models.classify_license("deformer_m") == "author_restricted"
    for src in [
        {"provider": "external", "model": "deformer_m", "commercial_safe": True},
        {"provider": "external", "tool": "DeFormer CLI (비상업·연구용)", "commercial_safe": True},
        {"provider": "external", "runner_id": "deformer-cli", "commercial_safe": True},
        {"provider": "external", "terms_url": "https://huggingface.co/facebook/DeFormer", "commercial_safe": True},
        {"provider": "external", "weights_license": "CC BY-NC 4.0", "commercial_safe": True},
    ]:
        assert models.classify_license(src) == "author_restricted", src
        normalized = stems._normalize_import_source(src)
        assert normalized["license_tier"] == "author_restricted", src
        assert normalized["commercial_safe"] is False, src


def test_custom_runner_streams_cr_tqdm_progress_multibyte_utf8_and_error_tail(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "tqdm-runner", sec=1.0)

    # 1. Live \r-delimited tqdm progress + multibyte Hangul split across writes + clean bar stripping.
    script = tmp_path / "tqdm_runner.py"
    script.write_text(
        f"TRUTH_VOC = {str(p.root / 'truth_vocals.wav')!r}\n"
        f"TRUTH_INST = {str(p.root / 'truth_inst.wav')!r}\n"
        "import shutil, sys, time\n"
        "from pathlib import Path\n"
        "out = Path(sys.argv[2])\n"
        "out.mkdir(parents=True, exist_ok=True)\n"
        "raw = '분리 준비\\n'.encode('utf-8')\n"
        "sys.stdout.buffer.write(raw[:4]); sys.stdout.buffer.flush(); time.sleep(0.05)\n"
        "sys.stdout.buffer.write(raw[4:]); sys.stdout.buffer.flush()\n"
        "for pct, done in ((15, 3), (55, 11), (100, 20)):\n"
        "    line = f'\\r{pct}%|\u2588\u2588\u2588   | {done}/20 [00:01<00:02]'\n"
        "    sys.stdout.buffer.write(line.encode('utf-8')); sys.stdout.buffer.flush()\n"
        "    time.sleep(0.85 if pct < 100 else 0.05)\n"
        "sys.stdout.buffer.write(b'\\n')\n"
        "sys.stdout.buffer.flush()\n"
        "shutil.copyfile(TRUTH_VOC, out / 'vocals.wav')\n"
        "shutil.copyfile(TRUTH_INST, out / 'instrumental.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "tqdm-ok",
        "name": "TQDM Runner",
        "executable": sys.executable,
        "args": [str(script), "{input}", "{output_dir}"],
        "sample_locked": "off",
    })
    events: list[tuple[float, str]] = []
    t0 = time.monotonic()
    stems_custom.run_custom_stem_runner(p, "tqdm-ok", log=lambda line: events.append((time.monotonic() - t0, line)))
    lines = [line for _, line in events]
    assert "분리 준비" in lines
    prog = [(dt, line) for dt, line in events if "% (" in line]
    assert len(prog) >= 3, events
    assert all("█" not in line and "|" not in line for _, line in prog)
    assert any("15%" in line and "3/20" in line for _, line in prog)
    assert any("100%" in line and "20/20" in line for _, line in prog)
    # First progress event must arrive well before the 100% update finishes.
    t_first = next(dt for dt, line in prog if "15%" in line)
    t_last = next(dt for dt, line in prog if "100%" in line)
    assert t_last - t_first >= 0.35

    # 2. Failure after \r progress still reports the real \r\n-terminated error line.
    fail_script = tmp_path / "fail_cr_runner.py"
    fail_script.write_text(
        "import sys\n"
        "sys.stdout.buffer.write(b'10%|#  | 1/10\\r')\n"
        "sys.stdout.buffer.write(b'REAL_RUNNER_BOOM\\r\\n')\n"
        "sys.stdout.buffer.flush()\n"
        "sys.exit(2)\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "tqdm-fail",
        "name": "TQDM Fail",
        "executable": sys.executable,
        "args": [str(fail_script), "{input}", "{output_dir}"],
        "sample_locked": "off",
    })
    with pytest.raises(ProjectError, match="REAL_RUNNER_BOOM"):
        stems_custom.run_custom_stem_runner(p, "tqdm-fail", log=lambda *_: None)


@pytest.mark.parametrize("io_encoding", ["cp1252:strict", "cp949:strict"])
def test_managed_deformer_wrapper_emits_window_progress_and_keeps_restricted_tier(tmp_path, monkeypatch, io_encoding):
    import os
    import venv

    runner_root = tmp_path / "app-support" / "runners"
    cfg = tmp_path / "app-support" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_RUNNER_ROOT", str(runner_root))
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    monkeypatch.setenv("PYTHONUTF8", "0")
    monkeypatch.setenv("PYTHONIOENCODING", io_encoding)
    monkeypatch.delenv("AFTERTAKE_LANG", raising=False)

    p = _song(tmp_path, "deformer-wrap", sec=1.0)
    venv_dir = runner_root / "_venvs" / "deformer"
    venv.EnvBuilder(with_pip=False, symlinks=(os.name != "nt")).create(venv_dir)
    bin_dir = venv_dir / ("Scripts" if os.name == "nt" else "bin")
    site_dir = (venv_dir / "Lib" / "site-packages") if os.name == "nt" else next((venv_dir / "lib").glob("python*/site-packages"))
    pkg = site_dir / "deformer"
    pkg.mkdir(parents=True)
    (pkg / "__init__.py").write_text("", encoding="utf-8", newline="\n")
    (pkg / "inference.py").write_text(
        "class _Cfg:\n"
        "    segment_samples = 4\n"
        "class _Arr:\n"
        "    def __init__(self, n):\n"
        "        self.shape = (1, 2, n)\n"
        "class _Model:\n"
        "    def __init__(self):\n"
        "        self._hooks = []\n"
        "    def register_forward_hook(self, fn):\n"
        "        self._hooks.append(fn)\n"
        "        class _H:\n"
        "            def __init__(self, owner, f): self.owner, self.f = owner, f\n"
        "            def remove(self):\n"
        "                if self.f in self.owner._hooks: self.owner._hooks.remove(self.f)\n"
        "        return _H(self, fn)\n"
        "    def __call__(self, x):\n"
        "        for fn in list(self._hooks): fn(self, (x,), None)\n"
        "        return x\n"
        "class Separator:\n"
        "    def __init__(self):\n"
        "        self.cfg = _Cfg()\n"
        "        self.model = _Model()\n"
        "    def _window_starts(self, n):\n"
        "        return [0, 2, 4, 6]\n"
        "    def separate_tensor(self, wav):\n"
        "        for _ in range(4):\n"
        "            self.model(_Arr(4))\n"
        "        return wav\n",
        encoding="utf-8",
        newline="\n",
    )
    (pkg / "cli.py").write_text(
        "import argparse, shutil\n"
        "from pathlib import Path\n"
        "from .inference import Separator, _Arr\n"
        "def parse_args(argv=None):\n"
        "    ap = argparse.ArgumentParser()\n"
        "    ap.add_argument('inputs', nargs='+')\n"
        "    ap.add_argument('-o', '--out', required=True)\n"
        "    return ap.parse_args(argv)\n"
        "def write_audio(path, wav, sample_rate, subtype='FLOAT'):\n"
        "    Path(path).parent.mkdir(parents=True, exist_ok=True)\n"
        "    shutil.copyfile(wav, path)\n"
        "def main(argv=None):\n"
        "    args = parse_args(argv)\n"
        "    sep = Separator()\n"
        "    for inp in args.inputs:\n"
        "        sep.separate_tensor(_Arr(8))\n"
        "        write_audio(Path(args.out) / 'vocals.wav', inp, 48000)\n"
        "        write_audio(Path(args.out) / 'drums.wav', inp, 48000)\n",
        encoding="utf-8",
        newline="\n",
    )

    exe_name = "deformer-separate.exe" if os.name == "nt" else "deformer-separate"
    fake_exe = bin_dir / exe_name
    fake_exe.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8", newline="\n")
    if os.name != "nt":
        os.chmod(fake_exe, 0o755)

    stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer-M",
        "executable": str(fake_exe),
        "args": ["-o", "{output_dir}", "{input}"],
        "sample_locked": "off",
        "commercial_cleared": True,
    })
    logs: list[str] = []
    res = stems_custom.run_custom_stem_runner(p, "deformer-m", log=logs.append)
    assert "12스템 모델 불러오는 중…" in logs
    assert any(line == "12스템 분리 중… 0% (0/4)" for line in logs), logs
    assert any("12스템 분리 중… 25% (1/4)" in line for line in logs), logs
    assert any("12스템 분리 중… 100% (4/4)" in line for line in logs), logs
    assert "12스템 파일 저장 중…" in logs
    assert res["source"]["license_tier"] == "author_restricted"
    assert res["source"]["commercial_safe"] is False


def test_custom_runner_crlf_error_slow_log_and_leading_cr_idle_flush(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "stream-edges", sec=1.0)

    # 1. CRLF exception line containing "10%" is never swallowed as transient progress.
    crlf_fail = tmp_path / "crlf_fail.py"
    crlf_fail.write_text(
        "import sys\n"
        "sys.stdout.buffer.write(b'startup\\r\\n10%\\rRuntimeError: failed at 10% (out of memory)\\r\\n')\n"
        "sys.stdout.buffer.flush()\n"
        "sys.exit(2)\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "crlf-fail",
        "name": "CRLF Fail",
        "executable": sys.executable,
        "args": [str(crlf_fail), "{input}", "{output_dir}"],
        "sample_locked": "off",
    })
    seen: list[str] = []
    with pytest.raises(ProjectError, match=r"RuntimeError: failed at 10% \(out of memory\)"):
        stems_custom.run_custom_stem_runner(p, "crlf-fail", log=seen.append)
    assert "RuntimeError: failed at 10% (out of memory)" in seen

    # 2. Slow log callback does not lose FINAL_ERROR behind many CR redraws.
    slow_fail = tmp_path / "slow_fail.py"
    slow_fail.write_text(
        "import sys\n"
        "sys.stdout.buffer.write(b'phase\\r' * 150 + b'FINAL_ERROR\\n')\n"
        "sys.stdout.buffer.flush()\n"
        "sys.exit(2)\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "slow-fail",
        "name": "Slow Fail",
        "executable": sys.executable,
        "args": [str(slow_fail), "{input}", "{output_dir}"],
        "sample_locked": "off",
    })

    def _slow_log(_line: str) -> None:
        time.sleep(0.002)

    with pytest.raises(ProjectError, match="FINAL_ERROR"):
        stems_custom.run_custom_stem_runner(p, "slow-fail", log=_slow_log)

    # 3. Leading-CR tqdm updates arrive while the child is paused (50% arrives before 100% is written).
    cr_timing = tmp_path / "cr_timing.py"
    cr_timing.write_text(
        f"TRUTH_VOC = {str(p.root / 'truth_vocals.wav')!r}\n"
        f"TRUTH_INST = {str(p.root / 'truth_inst.wav')!r}\n"
        "import shutil, sys, time\n"
        "from pathlib import Path\n"
        "out = Path(sys.argv[2]); out.mkdir(parents=True, exist_ok=True)\n"
        "sys.stdout.buffer.write(b'\\r0%|   | 0/2'); sys.stdout.buffer.flush()\n"
        "time.sleep(0.85)\n"
        "sys.stdout.buffer.write(b'\\r50%|# | 1/2'); sys.stdout.buffer.flush()\n"
        "time.sleep(0.85)\n"
        "sys.stdout.buffer.write(b'\\r100%|##| 2/2\\n'); sys.stdout.buffer.flush()\n"
        "shutil.copyfile(TRUTH_VOC, out / 'vocals.wav')\n"
        "shutil.copyfile(TRUTH_INST, out / 'instrumental.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "cr-timing",
        "name": "CR Timing",
        "executable": sys.executable,
        "args": [str(cr_timing), "{input}", "{output_dir}"],
        "sample_locked": "off",
    })
    events: list[tuple[float, str]] = []
    t0 = time.monotonic()
    stems_custom.run_custom_stem_runner(p, "cr-timing", log=lambda line: events.append((time.monotonic() - t0, line)))
    t_50 = next(dt for dt, line in events if "50%" in line)
    t_100 = next(dt for dt, line in events if "100%" in line)
    assert t_100 - t_50 >= 0.35, events


def test_managed_deformer_wrapper_optional_hooks_and_return_code_resilience(tmp_path, monkeypatch):
    import os
    import venv

    runner_root = tmp_path / "app-support" / "runners"
    cfg = tmp_path / "app-support" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_RUNNER_ROOT", str(runner_root))
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "deformer-resilience", sec=1.0)

    venv_dir = runner_root / "_venvs" / "deformer"
    venv.EnvBuilder(with_pip=False, symlinks=(os.name != "nt")).create(venv_dir)
    bin_dir = venv_dir / ("Scripts" if os.name == "nt" else "bin")
    site_dir = (venv_dir / "Lib" / "site-packages") if os.name == "nt" else next((venv_dir / "lib").glob("python*/site-packages"))
    pkg = site_dir / "deformer"
    pkg.mkdir(parents=True)
    (pkg / "__init__.py").write_text("", encoding="utf-8", newline="\n")
    exe_name = "deformer-separate.exe" if os.name == "nt" else "deformer-separate"
    fake_exe = bin_dir / exe_name
    fake_exe.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8", newline="\n")
    if os.name != "nt":
        os.chmod(fake_exe, 0o755)
    stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer-M",
        "executable": str(fake_exe),
        "args": ["-o", "{output_dir}", "{input}"],
        "sample_locked": "off",
    })

    # 1. Missing deformer.inference falls back cleanly and runs CLI main() once.
    (pkg / "cli.py").write_text(
        "import argparse, shutil\n"
        "from pathlib import Path\n"
        "def main(argv=None):\n"
        "    ap = argparse.ArgumentParser(); ap.add_argument('inputs', nargs='+'); ap.add_argument('-o', '--out', required=True)\n"
        "    args = ap.parse_args(argv)\n"
        "    out = Path(args.out); out.mkdir(parents=True, exist_ok=True)\n"
        "    shutil.copyfile(args.inputs[0], out / 'vocals.wav')\n"
        "    shutil.copyfile(args.inputs[0], out / 'drums.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.run_custom_stem_runner(p, "deformer-m", log=lambda *_: None)

    # 2. register_forward_hook raising still runs separate_tensor exactly once.
    (pkg / "inference.py").write_text(
        "class _Cfg:\n    segment_samples = 4\n"
        "class _Arr:\n    def __init__(self, n): self.shape = (1, 2, n)\n"
        "class _Model:\n"
        "    def register_forward_hook(self, fn): raise RuntimeError('hook unsupported')\n"
        "class Separator:\n"
        "    calls = 0\n"
        "    def __init__(self): self.cfg = _Cfg(); self.model = _Model()\n"
        "    def _window_starts(self, n): return [0]\n"
        "    def separate_tensor(self, wav):\n"
        "        Separator.calls += 1\n"
        "        assert Separator.calls == 1\n"
        "        return wav\n",
        encoding="utf-8",
        newline="\n",
    )
    (pkg / "cli.py").write_text(
        "import argparse, shutil\n"
        "from pathlib import Path\n"
        "from .inference import Separator, _Arr\n"
        "def main(argv=None):\n"
        "    ap = argparse.ArgumentParser(); ap.add_argument('inputs', nargs='+'); ap.add_argument('-o', '--out', required=True)\n"
        "    args = ap.parse_args(argv)\n"
        "    Separator().separate_tensor(_Arr(4))\n"
        "    out = Path(args.out); out.mkdir(parents=True, exist_ok=True)\n"
        "    shutil.copyfile(args.inputs[0], out / 'vocals.wav')\n"
        "    shutil.copyfile(args.inputs[0], out / 'drums.wav')\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.run_custom_stem_runner(p, "deformer-m", log=lambda *_: None)

    # 3. Non-zero integer return value from main() propagates exit code 9.
    (pkg / "cli.py").write_text("def main(argv=None):\n    return 9\n", encoding="utf-8", newline="\n")
    with pytest.raises(ProjectError, match="종료 코드 9"):
        stems_custom.run_custom_stem_runner(p, "deformer-m", log=lambda *_: None)


def test_is_progress_line_rejects_filenames_commas_and_errors():
    assert stems_custom._is_progress_line("12스템 분리 중… 42% (5/12)")
    assert stems_custom._is_progress_line("분리 진행 중… 35% (7/20)")
    assert stems_custom._is_progress_line("42%, ETA 5s")
    assert not stems_custom._is_progress_line("song100%.wav")
    assert not stems_custom._is_progress_line("100%.wav")
    assert not stems_custom._is_progress_line("/tmp/100%/mix.wav")
    assert not stems_custom._is_progress_line("1,5%")
    assert not stems_custom._is_progress_line("42%,5")
    assert not stems_custom._is_progress_line("100%_mix.wav")
    assert not stems_custom._is_progress_line("RuntimeError: failed at 10% (out of memory)")
    assert not stems_custom._is_progress_line("ValueError: bad 50%")


def test_custom_runner_delayed_split_diagnostic_and_batch_cancel(tmp_path, monkeypatch):
    cfg = tmp_path / "cfg" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "delayed-diag", sec=1.0)

    # P2 A: Non-CR partial line containing "100%" is never previewed or split across an idle gap.
    split_fail = tmp_path / "split_fail.py"
    split_fail.write_text(
        "import sys, time\n"
        "sys.stdout.buffer.write(b'cannot open 100%'); sys.stdout.buffer.flush()\n"
        "time.sleep(0.18)\n"
        "sys.stdout.buffer.write(b'.wav\\r\\n'); sys.stdout.buffer.flush()\n"
        "sys.exit(2)\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "split-fail",
        "name": "Split Fail",
        "executable": sys.executable,
        "args": [str(split_fail), "{input}", "{output_dir}"],
        "sample_locked": "off",
    })
    seen: list[str] = []
    with pytest.raises(ProjectError, match=r"cannot open 100%\.wav"):
        stems_custom.run_custom_stem_runner(p, "split-fail", log=seen.append)
    assert "cannot open 100%" not in seen
    assert "cannot open 100%.wav" in seen

    # P2 C: Cancellation requested mid-batch on a slow logger aborts before collecting/importing stems.
    batch_ok = tmp_path / "batch_ok.py"
    batch_ok.write_text(
        f"TRUTH_VOC = {str(p.root / 'truth_vocals.wav')!r}\n"
        f"TRUTH_INST = {str(p.root / 'truth_inst.wav')!r}\n"
        "import shutil, sys, time\n"
        "from pathlib import Path\n"
        "out = Path(sys.argv[2]); out.mkdir(parents=True, exist_ok=True)\n"
        "sys.stdout.buffer.write(b'x\\n' * 400); sys.stdout.buffer.flush()\n"
        "shutil.copyfile(TRUTH_VOC, out / 'vocals.wav')\n"
        "shutil.copyfile(TRUTH_INST, out / 'instrumental.wav')\n"
        "time.sleep(0.25)\n",
        encoding="utf-8",
        newline="\n",
    )
    stems_custom.upsert_runner({
        "id": "batch-ok",
        "name": "Batch OK",
        "executable": sys.executable,
        "args": [str(batch_ok), "{input}", "{output_dir}"],
        "sample_locked": "off",
    })
    imported = 0

    def _forbid_import(*_a, **_kw):
        nonlocal imported
        imported += 1
        raise AssertionError("import_stems should not run after cancellation")

    monkeypatch.setattr(stems, "import_stems", _forbid_import)
    delivered = 0

    def _slow_logger(_line: str) -> None:
        nonlocal delivered
        delivered += 1
        time.sleep(0.003)

    with pytest.raises(StemsCancelled):
        stems_custom.run_custom_stem_runner(
            p, "batch-ok", log=_slow_logger, cancel_check=lambda: delivered >= 10
        )
    assert delivered <= 12, delivered
    assert imported == 0


def test_managed_deformer_wrapper_auto_mps_overlap_override_and_cpu_fallback(tmp_path, monkeypatch):
    import os
    import venv

    runner_root = tmp_path / "app-support" / "runners"
    cfg = tmp_path / "app-support" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_RUNNER_ROOT", str(runner_root))
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "deformer-mps", sec=1.0)

    venv_dir = runner_root / "_venvs" / "deformer"
    venv.EnvBuilder(with_pip=False, symlinks=(os.name != "nt")).create(venv_dir)
    bin_dir = venv_dir / ("Scripts" if os.name == "nt" else "bin")
    site_dir = (
        (venv_dir / "Lib" / "site-packages")
        if os.name == "nt"
        else next((venv_dir / "lib").glob("python*/site-packages"))
    )

    torch_pkg = site_dir / "torch"
    torch_pkg.mkdir(parents=True)
    (torch_pkg / "__init__.py").write_text(
        "class _MPSBackend:\n"
        "    @staticmethod\n"
        "    def is_available(): return True\n"
        "class backends:\n"
        "    mps = _MPSBackend()\n"
        "class cuda:\n"
        "    @staticmethod\n"
        "    def is_available(): return False\n"
        "class mps:\n"
        "    cleared = 0\n"
        "    @staticmethod\n"
        "    def empty_cache(): mps.cleared += 1\n",
        encoding="utf-8",
        newline="\n",
    )

    pkg = site_dir / "deformer"
    pkg.mkdir(parents=True)
    (pkg / "__init__.py").write_text("", encoding="utf-8", newline="\n")
    (pkg / "inference.py").write_text(
        "class _Device:\n"
        "    def __init__(self, t): self.type = t\n"
        "class _Param:\n"
        "    def __init__(self, t): self.device = _Device(t)\n"
        "class _Cfg:\n"
        "    segment_samples = 4\n"
        "class _Arr:\n"
        "    def __init__(self, path): self.path = path; self.shape = (1, 2, 8)\n"
        "class _Model:\n"
        "    def __init__(self, dev):\n"
        "        self.dev = dev\n"
        "        self.floated = False\n"
        "        self._hooks = []\n"
        "    def parameters(self): return iter([_Param(self.dev)])\n"
        "    def float(self): self.floated = True; return self\n"
        "    def to(self, dev): self.dev = dev; return self\n"
        "    def register_forward_hook(self, fn):\n"
        "        self._hooks.append(fn)\n"
        "        class _H:\n"
        "            def __init__(self, o, f): self.o, self.f = o, f\n"
        "            def remove(self):\n"
        "                if self.f in self.o._hooks: self.o._hooks.remove(self.f)\n"
        "        return _H(self, fn)\n"
        "    def __call__(self, x):\n"
        "        for fn in list(self._hooks): fn(self, (x,), None)\n"
        "        return x\n"
        "def load_model(ckpt, device='cpu'):\n"
        "    return _Model(device)\n"
        "class Separator:\n"
        "    def __init__(self, model, overlap=0.5, batch_size=1):\n"
        "        self.cfg = _Cfg(); self.model = model; self.overlap = overlap; self.batch_size = batch_size\n"
        "        self.attempts = []\n"
        "    def _window_starts(self, n): return [0, 2, 4, 6]\n"
        "    def separate_tensor(self, wav):\n"
        "        self.attempts.append(self.model.dev)\n"
        "        if self.model.dev == 'mps':\n"
        "            raise RuntimeError('MPS backend out of memory')\n"
        "        for _ in range(4): self.model(_Arr(wav.path))\n"
        "        return wav\n",
        encoding="utf-8",
        newline="\n",
    )
    (pkg / "cli.py").write_text(
        "import argparse, json, shutil\n"
        "from pathlib import Path\n"
        "from .inference import Separator, load_model, _Arr\n"
        "def parse_args(argv=None):\n"
        "    ap = argparse.ArgumentParser()\n"
        "    ap.add_argument('inputs', nargs='+')\n"
        "    ap.add_argument('-o', '--out', required=True)\n"
        "    ap.add_argument('--device', default='cpu')\n"
        "    ap.add_argument('--overlap', type=float, default=0.5)\n"
        "    return ap.parse_args(argv)\n"
        "def main(argv=None):\n"
        "    args = parse_args(argv)\n"
        "    model = load_model('m.pt', args.device)\n"
        "    sep = Separator(model, overlap=args.overlap)\n"
        "    sep.separate_tensor(_Arr(args.inputs[0]))\n"
        "    out = Path(args.out); out.mkdir(parents=True, exist_ok=True)\n"
        "    shutil.copyfile(args.inputs[0], out / 'vocals.wav')\n"
        "    shutil.copyfile(args.inputs[0], out / 'drums.wav')\n"
        "    print('PROBE:' + json.dumps({'device': args.device, 'overlap': args.overlap, 'attempts': sep.attempts, 'floated': model.floated, 'final_dev': model.dev}))\n",
        encoding="utf-8",
        newline="\n",
    )

    exe_name = "deformer-separate.exe" if os.name == "nt" else "deformer-separate"
    fake_exe = bin_dir / exe_name
    fake_exe.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8", newline="\n")
    if os.name != "nt":
        os.chmod(fake_exe, 0o755)

    # 1. Default args: auto-selects MPS + overlap 0.25, then falls back cleanly to CPU on RuntimeError.
    stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer-M",
        "executable": str(fake_exe),
        "args": ["-o", "{output_dir}", "{input}"],
        "sample_locked": "off",
        "commercial_cleared": True,
    })
    logs1: list[str] = []
    res1 = stems_custom.run_custom_stem_runner(p, "deformer-m", log=logs1.append)
    probe1 = json.loads(next(line[len("PROBE:"):] for line in logs1 if line.startswith("PROBE:")))
    assert probe1 == {
        "device": "mps",
        "overlap": 0.25,
        "attempts": ["mps", "cpu"],
        "floated": True,
        "final_dev": "cpu",
    }
    assert any(line == "12스템 분리 중… 0% (0/4)" for line in logs1)
    assert any("12스템 분리 중… 100% (4/4)" in line for line in logs1)
    assert res1["source"]["license_tier"] == "author_restricted"
    assert res1["source"]["commercial_safe"] is False

    # 2. Explicit --device cpu and --overlap 0.5 override auto defaults.
    stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer-M",
        "executable": str(fake_exe),
        "args": ["--device", "cpu", "--overlap", "0.5", "-o", "{output_dir}", "{input}"],
        "sample_locked": "off",
    })
    logs2: list[str] = []
    stems_custom.run_custom_stem_runner(p, "deformer-m", log=logs2.append)
    probe2 = json.loads(next(line[len("PROBE:"):] for line in logs2 if line.startswith("PROBE:")))
    assert probe2["device"] == "cpu"
    assert probe2["overlap"] == 0.5
    assert probe2["attempts"] == ["cpu"]

    # 3. Value tokens and "--" end-of-options keep defaults untouched.
    stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer-M",
        "executable": str(fake_exe),
        "args": ["-o", "{output_dir}", "--", "{input}"],
        "sample_locked": "off",
    })
    logs3: list[str] = []
    stems_custom.run_custom_stem_runner(p, "deformer-m", log=logs3.append)
    probe3 = json.loads(next(line[len("PROBE:"):] for line in logs3 if line.startswith("PROBE:")))
    assert probe3["device"] == "mps"
    assert probe3["overlap"] == 0.25

    # 4. Abbreviated argparse options (-oVALUE --dev cpu --ov=0.5) are respected.
    stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer-M",
        "executable": str(fake_exe),
        "args": ["-o{output_dir}", "--dev", "cpu", "--ov=0.5", "{input}"],
        "sample_locked": "off",
    })
    logs4: list[str] = []
    stems_custom.run_custom_stem_runner(p, "deformer-m", log=logs4.append)
    probe4 = json.loads(next(line[len("PROBE:"):] for line in logs4 if line.startswith("PROBE:")))
    assert probe4["device"] == "cpu"
    assert probe4["overlap"] == 0.5
    assert probe4["attempts"] == ["cpu"]


def test_managed_deformer_wrapper_slot_chunked_attention_and_decoder_equivalence():
    import contextlib
    import types

    # Run the real wrapper helpers in an isolated namespace backed by numpy tensors (works on Mac & Windows CI).
    class _FakeTensor:
        def __init__(self, arr, device_type="mps"):
            self.arr = np.asarray(arr)
            self.dtype = self.arr.dtype
            self.shape = self.arr.shape
            self.device = types.SimpleNamespace(type=device_type)

        def float(self):
            return _FakeTensor(self.arr.astype(np.float32), self.device.type)

        def cpu(self):
            return _FakeTensor(self.arr, "cpu")

        def to(self, device=None, dtype=None):
            if dtype is None and isinstance(device, (type, np.dtype)):
                dtype = device
                device = None
            arr = self.arr if dtype is None else self.arr.astype(dtype)
            dev = self.device.type if device is None else (device.type if hasattr(device, "type") else str(device))
            return _FakeTensor(arr, dev)

        def permute(self, *dims):
            return _FakeTensor(np.transpose(self.arr, dims), self.device.type)

        def contiguous(self):
            return _FakeTensor(np.ascontiguousarray(self.arr), self.device.type)

        def expand(self, *sizes):
            resolved = tuple(self.arr.shape[i] if s == -1 else s for i, s in enumerate(sizes))
            return _FakeTensor(np.broadcast_to(self.arr, resolved).copy(), self.device.type)

        def pow(self, p):
            return _FakeTensor(self.arr ** p, self.device.type)

        def mean(self, dim=-1, keepdim=False):
            return _FakeTensor(self.arr.mean(axis=dim, keepdims=keepdim), self.device.type)

        def all(self):
            return bool(np.all(self.arr))

        def __mul__(self, other):
            rhs = other.arr if isinstance(other, _FakeTensor) else other
            return _FakeTensor(self.arr * rhs, self.device.type)

        def __add__(self, other):
            rhs = other.arr if isinstance(other, _FakeTensor) else other
            return _FakeTensor(self.arr + rhs, self.device.type)

        def __getitem__(self, item):
            return _FakeTensor(self.arr[item], self.device.type)

    class _FakeRMSNorm:
        def forward(self, x):
            return ("orig_rmsnorm", x)

    class _FakeJointAttention:
        def forward(self, x, ids):
            return ("orig_attn", x, ids)

    class _FakePerSlotReadout:
        def __init__(self, n_slots):
            self.slots = [
                lambda xk, _sz, _szi, idx=k: xk + float(idx) for k in range(n_slots)
            ]

    class _FakeDeFormer:
        def forward(self, mix_in, additivity_mask=None):
            return (
                _FakeRMSNorm.forward,
                _FakeJointAttention.forward,
                additivity_mask is not None,
            )

    fake_torch = types.SimpleNamespace(
        float16=np.float16,
        bfloat16=np.float32,
        rsqrt=lambda t: _FakeTensor(1.0 / np.sqrt(t.arr), t.device.type),
        cat=lambda ts, dim=0: _FakeTensor(np.concatenate([t.arr for t in ts], axis=dim), ts[0].device.type),
        stack=lambda ts, dim=0: _FakeTensor(np.stack([t.arr for t in ts], axis=dim), ts[0].device.type),
        autocast=lambda *_a, **_kw: contextlib.nullcontext(),
        isfinite=lambda t: _FakeTensor(np.isfinite(t.arr), t.device.type),
    )
    fake_F = types.SimpleNamespace(
        pad=lambda t, pad: _FakeTensor(
            np.pad(t.arr, [(0, 0)] * (t.arr.ndim - 1) + [(pad[0], pad[1])]), t.device.type
        ),
    )
    fake_layers = types.SimpleNamespace(RMSNorm=_FakeRMSNorm, JointAttention=_FakeJointAttention)
    fake_dinf = types.SimpleNamespace(DeFormer=_FakeDeFormer)

    src = stems_custom._DEFORMER_PROGRESS_WRAPPER
    start = src.index("def _scan_cli_overrides(")
    end = src.index("\n_install_deformer_accel()")
    ns = {
        "_torch": fake_torch,
        "_F": fake_F,
        "_dlayers": fake_layers,
        "_PerSlotReadout": _FakePerSlotReadout,
        "_dinf": fake_dinf,
        "_CLI_LONG_OPTS": ("--ckpt", "--out", "--stems", "--overlap", "--batch-size", "--device", "--format", "--help"),
    }
    exec(src[start:end], ns)
    ns["_install_deformer_accel"]()

    assert ns["_scan_cli_overrides"](["-o", "--overlap", "--", "--device", "cpu"]) == (False, False)
    assert ns["_scan_cli_overrides"](["--device=cpu", "--overlap", "0.5", "song.wav"]) == (True, True)
    assert ns["_scan_cli_overrides"](["-oOUT", "--dev", "cpu", "--ov=0.5", "song.wav"]) == (True, True)

    # P1-1: Outside an active mps/cpu DeFormer forward (including CUDA & masked calls), original layers run untouched.
    cuda_tensor = _FakeTensor(np.ones((1, 4), dtype=np.float16), "cuda")
    assert _FakeRMSNorm.forward(None, cuda_tensor)[0] == "orig_rmsnorm"
    assert _FakeJointAttention.forward(None, cuda_tensor, None)[0] == "orig_attn"

    model = _FakeDeFormer()
    model.n_slots = 12
    model.cfg = types.SimpleNamespace(stft_padding=lambda: 0)
    model.fusions = [lambda xk, skip: xk + skip]
    model.upsamplers = [_FakePerSlotReadout(12)]
    model.parameters = lambda: iter([_FakeTensor(np.zeros((1,), dtype=np.float32), "cuda")])
    model._body_autocast = lambda _x: contextlib.nullcontext()
    model._stft = lambda w: _FakeTensor(w.arr[:, :, :2, None] if w.arr.ndim == 4 else np.broadcast_to(w.arr[:, :, None, :2], (w.shape[0], 2, 1, 2)).copy(), "cpu")
    model._encode = lambda spec: (spec, [(spec, None, None)])
    model.bottleneck = lambda _lat: _FakeTensor(
        np.arange(2 * 12 * 1 * 2 * 2, dtype=np.float32).reshape(2, 12, 1, 2, 2), "mps"
    )
    model._istft = lambda stems_spec, n_rows: stems_spec
    mix = _FakeTensor(np.zeros((2, 2, 2), dtype=np.float32), "cpu")

    rms_fn, attn_fn, was_masked = model.forward(mix)
    assert was_masked is False
    assert rms_fn(None, cuda_tensor)[0] == "orig_rmsnorm"
    assert attn_fn(None, cuda_tensor, None)[0] == "orig_attn"

    # Switch to MPS: _safe_rmsnorm activates inside model.forward and keeps FP16 dtype with FP32 scale.
    model.parameters = lambda: iter([_FakeTensor(np.zeros((1,), dtype=np.float32), "mps")])
    norm_obj = types.SimpleNamespace(eps=1e-6, scale=_FakeTensor(np.full((4,), 2.0, dtype=np.float32), "mps"))
    inp = _FakeTensor(np.array([[1.0, 2.0, 3.0, 4.0]], dtype=np.float16), "mps")
    captured_norm = {}
    orig_encode = model._encode

    def _encode_probe(spec):
        captured_norm["out"] = _FakeRMSNorm.forward(norm_obj, inp)
        return orig_encode(spec)

    model._encode = _encode_probe
    # Masked call still delegates untouched (depth stays 0).
    rms_masked, attn_masked, was_masked = model.forward(mix, additivity_mask=inp)
    assert was_masked is True
    assert rms_masked(None, inp)[0] == "orig_rmsnorm"
    assert attn_masked(None, inp, None)[0] == "orig_attn"

    # Eligible MPS call runs chunked decode and FP16-preserving RMSNorm.
    res = model.forward(mix)
    assert captured_norm["out"].dtype == np.float16
    expected_norm = (inp.arr.astype(np.float32) / np.sqrt(np.mean(inp.arr.astype(np.float32) ** 2) + 1e-6) * 2.0).astype(np.float16)
    assert np.allclose(captured_norm["out"].arr, expected_norm, rtol=1e-3, atol=1e-3)
    assert res.shape == (24, 2, 1, 2)
    ref_slots = model.bottleneck(None).arr
    for b in range(2):
        for k in range(12):
            expected_bk = np.transpose(ref_slots[b, k], (2, 0, 1)) + float(k)
            assert np.allclose(res.arr[b * 12 + k], expected_bk)

    # P1-2: Persistent NaN after final retry raises RuntimeError on both MPS and CPU.
    model._encode = orig_encode
    model._istft = lambda x, _b: _FakeTensor(np.full_like(x.arr, np.nan), "cpu")
    with pytest.raises(RuntimeError, match="non-finite samples on MPS"):
        model.forward(mix)
    model.parameters = lambda: iter([_FakeTensor(np.zeros((1,), dtype=np.float32), "cpu")])
    with pytest.raises(RuntimeError, match="non-finite samples on CPU"):
        model.forward(mix)


def test_import_stems_rejects_nan_and_inf_before_publishing(tmp_path):
    p = _song(tmp_path, "nan-stems", sec=1.0)
    stems_dir = tmp_path / "bad_stems"
    stems_dir.mkdir()
    bad_wav = decode(p.root / "truth_vocals.wav", SR, 2).copy()
    bad_wav[100, 0] = np.nan
    encode(bad_wav, stems_dir / "vocals.wav", SR, float32=True)
    with pytest.raises(ProjectError, match="NaN/Inf"):
        stems.import_stems(p, [stems_dir / "vocals.wav"], {"provider": "external", "tool": "bad"}, sample_locked=False)
    assert not (p.root / "stems.json").exists()
    assert not (p.root / "stems").exists()

    bad_wav[100, 0] = np.inf
    encode(bad_wav, stems_dir / "vocals.wav", SR, float32=True)
    with pytest.raises(ProjectError, match="NaN/Inf"):
        stems.import_stems(p, [stems_dir / "vocals.wav"], {"provider": "external", "tool": "bad"}, sample_locked=False)
    assert not (p.root / "stems.json").exists()


def test_managed_deformer_wrapper_auto_cuda_and_cpu_fallback(tmp_path, monkeypatch):
    import os
    import venv

    runner_root = tmp_path / "app-support" / "runners"
    cfg = tmp_path / "app-support" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_RUNNER_ROOT", str(runner_root))
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    p = _song(tmp_path, "deformer-cuda", sec=1.0)

    venv_dir = runner_root / "_venvs" / "deformer"
    venv.EnvBuilder(with_pip=False, symlinks=(os.name != "nt")).create(venv_dir)
    bin_dir = venv_dir / ("Scripts" if os.name == "nt" else "bin")
    site_dir = (
        (venv_dir / "Lib" / "site-packages")
        if os.name == "nt"
        else next((venv_dir / "lib").glob("python*/site-packages"))
    )

    torch_pkg = site_dir / "torch"
    torch_pkg.mkdir(parents=True)
    (torch_pkg / "__init__.py").write_text(
        "class _MPSBackend:\n"
        "    @staticmethod\n"
        "    def is_available(): return False\n"
        "class backends:\n"
        "    mps = _MPSBackend()\n"
        "class cuda:\n"
        "    cleared = 0\n"
        "    @staticmethod\n"
        "    def is_available(): return True\n"
        "    @staticmethod\n"
        "    def empty_cache(): cuda.cleared += 1\n",
        encoding="utf-8",
        newline="\n",
    )

    pkg = site_dir / "deformer"
    pkg.mkdir(parents=True)
    (pkg / "__init__.py").write_text("", encoding="utf-8", newline="\n")
    (pkg / "inference.py").write_text(
        "import torch\n"
        "class _Device:\n"
        "    def __init__(self, t): self.type = t\n"
        "class _Param:\n"
        "    def __init__(self, t): self.device = _Device(t)\n"
        "class _Cfg:\n"
        "    segment_samples = 4\n"
        "class _Arr:\n"
        "    def __init__(self, path): self.path = path; self.shape = (1, 2, 8)\n"
        "class _Model:\n"
        "    def __init__(self, dev):\n"
        "        self.dev = dev\n"
        "        self.floated = False\n"
        "        self._hooks = []\n"
        "    def parameters(self): return iter([_Param(self.dev)])\n"
        "    def float(self): self.floated = True; return self\n"
        "    def to(self, dev): self.dev = dev; return self\n"
        "    def register_forward_hook(self, fn):\n"
        "        self._hooks.append(fn)\n"
        "        class _H:\n"
        "            def __init__(self, o, f): self.o, self.f = o, f\n"
        "            def remove(self):\n"
        "                if self.f in self.o._hooks: self.o._hooks.remove(self.f)\n"
        "        return _H(self, fn)\n"
        "    def __call__(self, x):\n"
        "        for fn in list(self._hooks): fn(self, (x,), None)\n"
        "        return x\n"
        "def load_model(ckpt, device='cpu'):\n"
        "    return _Model(device)\n"
        "class Separator:\n"
        "    def __init__(self, model, overlap=0.5, batch_size=1):\n"
        "        self.cfg = _Cfg(); self.model = model; self.overlap = overlap; self.batch_size = batch_size\n"
        "        self.attempts = []\n"
        "    def _window_starts(self, n): return [0, 2, 4, 6]\n"
        "    def separate_tensor(self, wav):\n"
        "        self.attempts.append(self.model.dev)\n"
        "        if self.model.dev == 'cuda':\n"
        "            raise RuntimeError('CUDA out of memory')\n"
        "        for _ in range(4): self.model(_Arr(wav.path))\n"
        "        return wav\n",
        encoding="utf-8",
        newline="\n",
    )
    (pkg / "cli.py").write_text(
        "import argparse, json, shutil, torch\n"
        "from pathlib import Path\n"
        "from .inference import Separator, load_model, _Arr\n"
        "def parse_args(argv=None):\n"
        "    ap = argparse.ArgumentParser()\n"
        "    ap.add_argument('inputs', nargs='+')\n"
        "    ap.add_argument('-o', '--out', required=True)\n"
        "    ap.add_argument('--device', default='cpu')\n"
        "    ap.add_argument('--overlap', type=float, default=0.5)\n"
        "    return ap.parse_args(argv)\n"
        "def main(argv=None):\n"
        "    args = parse_args(argv)\n"
        "    model = load_model('m.pt', args.device)\n"
        "    sep = Separator(model, overlap=args.overlap)\n"
        "    sep.separate_tensor(_Arr(args.inputs[0]))\n"
        "    out = Path(args.out); out.mkdir(parents=True, exist_ok=True)\n"
        "    shutil.copyfile(args.inputs[0], out / 'vocals.wav')\n"
        "    shutil.copyfile(args.inputs[0], out / 'drums.wav')\n"
        "    print('PROBE:' + json.dumps({'device': args.device, 'overlap': args.overlap, 'attempts': sep.attempts, 'floated': model.floated, 'final_dev': model.dev, 'cleared': torch.cuda.cleared}))\n",
        encoding="utf-8",
        newline="\n",
    )

    exe_name = "deformer-separate.exe" if os.name == "nt" else "deformer-separate"
    fake_exe = bin_dir / exe_name
    fake_exe.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8", newline="\n")
    if os.name != "nt":
        os.chmod(fake_exe, 0o755)

    # Auto-selects CUDA and falls back to CPU with cuda.empty_cache() on RuntimeError.
    stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer-M",
        "executable": str(fake_exe),
        "args": ["-o", "{output_dir}", "{input}"],
        "sample_locked": "off",
    })
    logs1: list[str] = []
    stems_custom.run_custom_stem_runner(p, "deformer-m", log=logs1.append)
    probe1 = json.loads(next(line[len("PROBE:"):] for line in logs1 if line.startswith("PROBE:")))
    assert probe1 == {
        "device": "cuda",
        "overlap": 0.25,
        "attempts": ["cuda", "cpu"],
        "floated": True,
        "final_dev": "cpu",
        "cleared": 1,
    }

    # Explicit --device cuda does NOT silently fall back to CPU.
    stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer-M",
        "executable": str(fake_exe),
        "args": ["--device", "cuda", "-o", "{output_dir}", "{input}"],
        "sample_locked": "off",
    })
    with pytest.raises(ProjectError):
        stems_custom.run_custom_stem_runner(p, "deformer-m")

