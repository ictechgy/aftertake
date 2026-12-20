"""Tests for user-configured custom external stem runners (Option A)."""
from __future__ import annotations

import asyncio
import hashlib
import json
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

