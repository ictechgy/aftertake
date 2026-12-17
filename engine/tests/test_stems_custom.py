"""Tests for user-configured custom external stem runners (Option A)."""
from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import cli, stems, stems_custom
from aftertake_engine.project import Project, ProjectError, decode, encode, read_json, write_json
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
        "import shutil, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "sub = out / 'htdemucs' / inp.stem\n"
        "sub.mkdir(parents=True, exist_ok=True)\n"
        "shutil.copyfile(inp.parent / 'truth_vocals.wav', sub / 'vocals.wav')\n"
        "shutil.copyfile(inp.parent / 'truth_inst.wav', sub / 'no_vocals.wav')\n"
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
        "import shutil, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "out.mkdir(parents=True, exist_ok=True)\n"
        "# Swap stems or drop instrumental energy: still aligned partially, but fails sample lock sum\n"
        "shutil.copyfile(inp.parent / 'truth_vocals.wav', out / 'audio_(Vocals)_bs_roformer.wav')\n"
        "shutil.copyfile(inp.parent / 'truth_vocals.wav', out / 'audio_(Instrumental)_bs_roformer.wav')\n",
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

    # Symlink-only output is skipped and refused
    sym_script = tmp_path / "sym_runner.py"
    sym_script.write_text(
        "import os, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "os.symlink(inp.parent / 'truth_vocals.wav', out / 'vocals.wav')\n",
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
        "import shutil, sys\n"
        "from pathlib import Path\n"
        "inp, out = Path(sys.argv[1]), Path(sys.argv[2])\n"
        "shutil.copyfile(inp.parent / 'truth_vocals.wav', out / 'vocals.wav')\n"
        "shutil.copyfile(inp.parent / 'truth_inst.wav', out / 'instrumental.wav')\n",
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
