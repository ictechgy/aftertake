from __future__ import annotations

import hashlib
import io
import json
import os
import stat
import sys
import tarfile
from pathlib import Path

import pytest

from aftertake_engine import mcp_server, project, stems_custom, stems_runner_install as installer
from aftertake_engine.project import ProjectError


def _make_tar(path: Path, entries: list[tuple[str, bytes | str, str]]) -> Path:
    with tarfile.open(path, "w:gz") as tf:
        for name, data, kind in entries:
            info = tarfile.TarInfo(name=name)
            if kind == "file":
                raw = data.encode("utf-8") if isinstance(data, str) else data
                info.size = len(raw)
                info.mode = 0o755
                tf.addfile(info, io.BytesIO(raw))
            elif kind == "sym":
                info.type = tarfile.SYMTYPE
                info.linkname = str(data)
                tf.addfile(info)
            elif kind == "link":
                info.type = tarfile.LNKTYPE
                info.linkname = str(data)
                tf.addfile(info)
            elif kind == "dir":
                info.type = tarfile.DIRTYPE
                tf.addfile(info)
    return path


def _setup_isolated_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> tuple[Path, Path]:
    runner_root = tmp_path / "app-support" / "runners"
    cfg_file = tmp_path / "app-support" / "stem_runners.json"
    monkeypatch.setenv("AFTERTAKE_RUNNER_ROOT", str(runner_root))
    monkeypatch.setenv("AFTERTAKE_STEM_RUNNERS", str(cfg_file))
    monkeypatch.delenv("AFTERTAKE_DISABLE_NC_RUNNER_INSTALL", raising=False)
    return runner_root, cfg_file


def test_catalog_and_nc_feature_flag(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    full = installer.list_managed_runners()
    ids = [r["id"] for r in full]
    assert ids == ["deformer-m", "deformer-s", "audio-separator", "demucs-cli"]
    dm = next(r for r in full if r["id"] == "deformer-m")
    assert dm["non_commercial_only"] is True
    assert dm["code_license"] == "CC-BY-NC-4.0"
    assert dm["installed"] is False

    monkeypatch.setenv("AFTERTAKE_DISABLE_NC_RUNNER_INSTALL", "1")
    filtered = installer.list_managed_runners()
    assert [r["id"] for r in filtered] == ["audio-separator", "demucs-cli"]
    with pytest.raises(ProjectError):
        installer.install_managed_runner("deformer-m", accept_terms=True, accept_noncommercial=True)


def test_consent_gates_required(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    with pytest.raises(ProjectError):
        installer.install_managed_runner("audio-separator", accept_terms=False)
    with pytest.raises(ProjectError):
        installer.install_managed_runner("deformer-m", accept_terms=True, accept_noncommercial=False)


def test_mcp_does_not_expose_runner_installer() -> None:
    names = {t.name for t in getattr(mcp_server, "TOOLS", [])}
    if not names:
        source = Path(mcp_server.__file__).read_text(encoding="utf-8")
        assert "stems_runner_install" not in source
        assert "install_managed_runner" not in source
        assert "uninstall_managed_runner" not in source
    else:
        assert "install_managed_runner" not in names
        assert "stems_runner_install" not in names


def test_download_sha256_mismatch_refuses_and_cleans_tmp(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    payload = b"hello-bytes"

    class _FakeResp:
        headers = {"Content-Length": str(len(payload))}

        def __init__(self) -> None:
            self._buf = io.BytesIO(payload)

        def read(self, n: int = -1) -> bytes:
            return self._buf.read(n)

        def __enter__(self) -> "_FakeResp":
            return self

        def __exit__(self, *args) -> None:
            pass

    monkeypatch.setattr(installer.urllib.request, "urlopen", lambda req, timeout=60: _FakeResp())
    dest = tmp_path / "model.pt"
    with pytest.raises(ProjectError, match="무결성"):
        installer._download_verified("https://example.com/model.pt", dest, expected_sha256="0" * 64)
    assert not dest.exists()
    assert list(tmp_path.glob("*.tmp")) == []


def test_safe_extract_tar_refuses_traversal_and_symlinks(tmp_path: Path) -> None:
    bad_trav = _make_tar(tmp_path / "trav.tar.gz", [("../escape.txt", "boom", "file")])
    with pytest.raises(ProjectError):
        installer._safe_extract_tar(bad_trav, tmp_path / "out1")

    bad_abs = _make_tar(tmp_path / "abs.tar.gz", [("/tmp/evil.txt", "boom", "file")])
    with pytest.raises(ProjectError):
        installer._safe_extract_tar(bad_abs, tmp_path / "out2")

    bad_sym = _make_tar(tmp_path / "sym.tar.gz", [("link", "/etc/passwd", "sym")])
    with pytest.raises(ProjectError):
        installer._safe_extract_tar(bad_sym, tmp_path / "out3")

    good = _make_tar(tmp_path / "good.tar.gz", [("pkg/pyproject.toml", "[project]\nname='x'\n", "file")])
    out = installer._safe_extract_tar(good, tmp_path / "out4")
    assert (out / "pkg" / "pyproject.toml").is_file()


def test_shared_deformer_venv_install_and_refcount_uninstall(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner_root, cfg_file = _setup_isolated_env(tmp_path, monkeypatch)
    fake_uv = tmp_path / "bin" / "uv"
    fake_uv.parent.mkdir(parents=True)
    fake_uv.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    fake_uv.chmod(0o755)
    monkeypatch.setattr(installer, "ensure_uv", lambda **kw: fake_uv)

    def _fake_download(url: str, dest: Path, *, expected_sha256: str | None = None, **kw) -> Path:
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.name.endswith(".tar.gz"):
            _make_tar(dest, [("DeFormer-test/pyproject.toml", "[project]\nname='deformer'\n", "file")])
        else:
            dest.write_bytes(b"ckpt-" + dest.name.encode("utf-8"))
        return dest

    def _fake_run(argv: list[str], **kw) -> None:
        if argv[1] == "venv":
            venv_dir = Path(argv[-1])
            bin_dir = venv_dir / ("Scripts" if os.name == "nt" else "bin")
            bin_dir.mkdir(parents=True, exist_ok=True)
            py = bin_dir / ("python.exe" if os.name == "nt" else "python")
            py.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            py.chmod(0o755)
        elif argv[1] == "pip" and argv[2] == "install":
            venv_py = Path(argv[4])
            ep = venv_py.parent / ("deformer-separate.exe" if os.name == "nt" else "deformer-separate")
            ep.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            ep.chmod(0o755)

    monkeypatch.setattr(installer, "_download_verified", _fake_download)
    monkeypatch.setattr(installer, "_run_streaming", _fake_run)

    # Install both DeFormer-M and DeFormer-S (shared venv_group = "deformer").
    res_m = installer.install_managed_runner("deformer-m", accept_terms=True, accept_noncommercial=True)
    res_s = installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    assert res_m["runner"]["id"] == "deformer-m"
    assert res_s["runner"]["id"] == "deformer-s"
    assert cfg_file.is_file()
    assert [r["id"] for r in stems_custom.load_runners()] == ["deformer-m", "deformer-s"]

    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["deformer-m"]["installed"] and listed["deformer-m"]["registered"]
    assert listed["deformer-s"]["installed"] and listed["deformer-s"]["registered"]

    shared_venv = runner_root / "_venvs" / "deformer"
    assert shared_venv.is_dir()

    # Uninstalling deformer-m removes only its checkpoint and keeps shared venv for deformer-s.
    um = installer.uninstall_managed_runner("deformer-m")
    assert um["removed_checkpoint"] is True
    assert um["removed_venv"] is False
    assert shared_venv.is_dir()
    assert not (runner_root / "checkpoints" / "deformer_m.pt").exists()
    assert (runner_root / "checkpoints" / "deformer_s.pt").is_file()
    assert [r["id"] for r in stems_custom.load_runners()] == ["deformer-s"]

    # Uninstalling deformer-s removes the last receipt, so the shared venv is deleted too.
    us = installer.uninstall_managed_runner("deformer-s")
    assert us["removed_checkpoint"] is True
    assert us["removed_venv"] is True
    assert not shared_venv.exists()
    assert stems_custom.load_runners() == []


def test_stems_custom_isolates_env_and_prepends_ffmpeg_dir(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    fake_ff_dir = tmp_path / "bundled-ff"
    fake_ff_dir.mkdir()
    fake_ff = fake_ff_dir / "ffmpeg"
    fake_ff.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    fake_ff.chmod(0o755)
    monkeypatch.setattr(stems_custom, "ffmpeg", lambda: str(fake_ff))

    monkeypatch.setenv("PYTHONPATH", "/bad/py")
    monkeypatch.setenv("PYTHONHOME", "/bad/home")
    monkeypatch.setenv("VIRTUAL_ENV", "/bad/venv")
    monkeypatch.setenv("PYTHONNOUSERSITE", "1")

    script = tmp_path / "dump_env.py"
    script.write_text(
        "import json, os, sys, wave\n"
        "from pathlib import Path\n"
        "out = Path(sys.argv[2])\n"
        "data = {k: os.environ.get(k) for k in ('PYTHONPATH','PYTHONHOME','VIRTUAL_ENV','PYTHONNOUSERSITE','PATH')}\n"
        "(out / 'env.json').write_text(json.dumps(data), encoding='utf-8')\n"
        "for name in ('vocals.wav', 'other.wav'):\n"
        "    with wave.open(str(out / name), 'wb') as w:\n"
        "        w.setnchannels(2); w.setsampwidth(2); w.setframerate(44100)\n"
        "        w.writeframes(b'\\x00' * 4 * 4410)\n",
        encoding="utf-8",
    )
    stems_custom.upsert_runner({
        "id": "env-check",
        "name": "Env Check",
        "executable": sys.executable,
        "args": [str(script), "{input}", "{output_dir}"],
        "sample_locked": "off",
    })

    # Minimal synthetic song project.
    proj_dir = tmp_path / "song"
    proj_dir.mkdir()
    import wave
    wav = proj_dir / "song.wav"
    with wave.open(str(wav), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(44100)
        w.writeframes(b"\x00" * 4 * 4410)
    project.write_json(proj_dir / "project.json", {
        "schema_version": 1,
        "title": "Synth",
        "slug": "song",
        "audio": "song.wav",
        "sample_rate": 44100,
        "channels": 2,
        "duration": 0.1,
    })
    proj = project.Project(proj_dir)

    captured_env: dict[str, str] = {}
    orig_popen_tree = stems_custom._os.popen_tree

    def _spy_popen_tree(argv, **kw):
        captured_env.update(kw.get("env") or {})
        return orig_popen_tree(argv, **kw)

    monkeypatch.setattr(stems_custom._os, "popen_tree", _spy_popen_tree)
    stems_custom.run_custom_stem_runner(proj, "env-check", log=lambda *a, **k: None)

    for forbidden in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV", "PYTHONNOUSERSITE"):
        assert forbidden not in captured_env
    path_parts = captured_env["PATH"].split(os.pathsep)
    assert str(fake_ff_dir) in path_parts[:2]
    assert str(Path(sys.executable).resolve().parent) in path_parts[:2]
