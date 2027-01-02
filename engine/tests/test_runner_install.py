from __future__ import annotations

import errno
import hashlib
import io
import json
import os
import stat
import subprocess
import sys
import tarfile
from pathlib import Path
from types import SimpleNamespace

import pytest

from aftertake_engine import mcp_server, messages, project, stems, stems_custom, stems_runner_install as installer
from aftertake_engine.project import ProjectError
from oshelp import symlink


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
    assert ids == ["deformer-m", "deformer-s", "audio-separator", "demucs-cli",
                   "stem-fission-small", "stem-fission-large-vocals"]
    dm = next(r for r in full if r["id"] == "deformer-m")
    assert dm["non_commercial_only"] is True
    assert dm["code_license"] == "CC-BY-NC-4.0"
    assert dm["installed"] is False

    monkeypatch.setenv("AFTERTAKE_DISABLE_NC_RUNNER_INSTALL", "1")
    filtered = installer.list_managed_runners()
    # the Demucs CLI's public weights are research-only (#327): gated like DeFormer
    assert [r["id"] for r in filtered] == ["audio-separator", "stem-fission-small", "stem-fission-large-vocals"]
    with pytest.raises(ProjectError):
        installer.install_managed_runner("deformer-m", accept_terms=True, accept_noncommercial=True)
    with pytest.raises(ProjectError):
        installer.install_managed_runner("demucs-cli", accept_terms=True, accept_noncommercial=True)


def test_consent_gates_required(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    with pytest.raises(ProjectError):
        installer.install_managed_runner("audio-separator", accept_terms=False)
    with pytest.raises(ProjectError):
        installer.install_managed_runner("deformer-m", accept_terms=True, accept_noncommercial=False)
    with pytest.raises(ProjectError, match="비상업"):
        installer.install_managed_runner("demucs-cli", accept_terms=True, accept_noncommercial=False)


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
    monkeypatch.setenv("PYTHONDONTWRITEBYTECODE", "1")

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

    for forbidden in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV", "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE"):
        assert forbidden not in captured_env
    path_parts = captured_env["PATH"].split(os.pathsep)
    # AfterTake's (LGPL) ffmpeg wins over any ffmpeg beside the runner's executable
    assert path_parts[0] == str(fake_ff_dir)
    assert path_parts[1] == str(Path(sys.executable).resolve().parent)


# -- round 3: pins, ownership of registry entries, partial installs, cancel --------------------------------
def _fake_pypi_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, calls: list[list[str]] | None = None):
    """Fake uv / downloads for in-process installs: `uv venv` makes bin/python, `uv pip install X` makes X's
    entrypoint, checkpoints are written with the bytes the test asks for."""
    fake_uv = tmp_path / "bin" / "uv"
    fake_uv.parent.mkdir(parents=True, exist_ok=True)
    fake_uv.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    fake_uv.chmod(0o755)
    monkeypatch.setattr(installer, "ensure_uv", lambda **kw: fake_uv)
    monkeypatch.setattr(installer._os, "mac_build_tools_ready", lambda: True)
    entry_for = {"audio-separator": "audio-separator", "demucs": "demucs"}

    def _fake_run(argv: list[str], **kw) -> None:
        if calls is not None:
            calls.append(list(argv))
        if argv[1] == "venv":
            bin_dir = Path(argv[-1]) / ("Scripts" if os.name == "nt" else "bin")
            bin_dir.mkdir(parents=True, exist_ok=True)
            py = bin_dir / ("python.exe" if os.name == "nt" else "python")
            py.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            py.chmod(0o755)
        elif argv[1:3] == ["pip", "install"]:
            venv_py = Path(argv[argv.index("--python") + 1])
            target = argv[-1]
            name = next((ep for key, ep in entry_for.items() if target.startswith(key)), "deformer-separate")
            ep = venv_py.parent / (f"{name}.exe" if os.name == "nt" else name)
            ep.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            ep.chmod(0o755)

    monkeypatch.setattr(installer, "_run_streaming", _fake_run)
    return fake_uv


def test_pypi_pins_cutoff_python_and_receipt(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    calls: list[list[str]] = []
    _fake_pypi_env(tmp_path, monkeypatch, calls)
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"demucs": "4.1.0", "torch": "2.16.0"}})

    specs = {r["id"]: r for r in installer.MANAGED_RUNNERS}
    assert specs["audio-separator"]["pypi_spec"] == f"audio-separator[cpu]=={installer.AUDIO_SEPARATOR_VERSION}"
    assert specs["demucs-cli"]["pypi_spec"] == f"demucs=={installer.DEMUCS_VERSION}"
    assert installer.RUNNER_PYTHON == "3.12.13"
    assert installer.PYPI_EXCLUDE_NEWER.endswith("Z")

    res = installer.install_managed_runner("demucs-cli", accept_terms=True, accept_noncommercial=True)
    venv_call = next(c for c in calls if c[1] == "venv")
    assert venv_call[venv_call.index("--python") + 1] == installer.RUNNER_PYTHON
    assert "--clear" in venv_call and "only-managed" in venv_call
    pip_call = next(c for c in calls if c[1:3] == ["pip", "install"])
    assert pip_call[pip_call.index("--exclude-newer") + 1] == installer.PYPI_EXCLUDE_NEWER
    assert pip_call[-1] == "demucs==4.1.0"

    receipt = res["receipt"]
    assert receipt["exclude_newer"] == installer.PYPI_EXCLUDE_NEWER
    assert receipt["python_request"] == "3.12.13" and receipt["python_version"] == "3.12.13"
    assert receipt["uv_version"] == "0.12.1" and receipt["packages"]["demucs"] == "4.1.0"
    assert receipt["package_spec"] == "demucs==4.1.0"
    assert receipt["registered_id"] == "demucs-cli"
    saved = {r["id"]: r for r in stems_custom.load_runners()}["demucs-cli"]
    assert saved["args"] == ["-n", "htdemucs", "-o", "{output_dir}", "{input}"]
    assert saved["sample_locked"] == "auto"


def test_deformer_sample_locked_off_and_honest_catalog(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    by_id = {r["id"]: r for r in installer.list_managed_runners()}
    assert by_id["deformer-m"]["sample_locked"] == "off" and by_id["deformer-s"]["sample_locked"] == "off"
    assert by_id["audio-separator"]["sample_locked"] == "auto" and by_id["demucs-cli"]["sample_locked"] == "auto"
    assert "10" in by_id["deformer-m"]["summary"] and "MPS" in by_id["deformer-m"]["summary"]
    assert by_id["deformer-s"]["approx_size_mb"] == 900 and by_id["deformer-m"]["approx_size_mb"] == 1350
    assert by_id["demucs-cli"]["non_commercial_only"] is True
    assert by_id["demucs-cli"]["default_args"] == ["-n", "htdemucs", "-o", "{output_dir}", "{input}"]
    assert installer._RUNNERS_BY_ID["deformer-m"]["default_timeout_seconds"] == 7200
    assert installer._RUNNERS_BY_ID["deformer-s"]["default_timeout_seconds"] == 7200
    monkeypatch.setenv("AFTERTAKE_LANG", "en")
    en = {r["id"]: r for r in installer.list_managed_runners()}
    assert "lanes" in en["deformer-m"]["summary"] and "MPS" in en["deformer-m"]["summary"]
    assert en["demucs-cli"]["name"].startswith("Demucs CLI (research")


@pytest.mark.parametrize("rid, manual", [
    ("audio-separator", {"id": "audio-separator", "name": "My audio-separator", "executable": "audio-separator",
                         "args": ["--output_dir", "{output_dir}", "{input}"]}),
    ("demucs-cli", {"id": "demucs-cli", "name": "My demucs", "executable": "/opt/tools/demucs",
                    "args": ["-n", "htdemucs_ft", "-o", "{output_dir}", "{input}"], "timeout_seconds": 900}),
])
def test_manual_registration_survives_managed_install_and_uninstall(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, rid: str, manual: dict
) -> None:
    _, cfg_file = _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    before = stems_custom.upsert_runner(manual)

    res = installer.install_managed_runner(rid, accept_terms=True, accept_noncommercial=True)
    reg_id = res["runner"]["id"]
    assert reg_id == f"managed-{rid}"
    assert res["receipt"]["registered_id"] == reg_id
    runners = {r["id"]: r for r in stems_custom.load_runners()}
    assert runners[rid] == before                      # the hand-made entry, byte for byte
    assert runners[reg_id]["executable"] == res["receipt"]["executable"]
    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed[rid]["registered_id"] == reg_id and listed[rid]["installed"] is True

    # a second install (repair) keeps writing to its own entry, never the user's
    res2 = installer.install_managed_runner(rid, accept_terms=True, accept_noncommercial=True)
    assert res2["runner"]["id"] == reg_id

    out = installer.uninstall_managed_runner(rid)
    assert out["removed_registration"] is True
    runners = {r["id"]: r for r in stems_custom.load_runners()}
    assert runners == {rid: before}


def test_uninstall_keeps_entry_the_user_pointed_elsewhere(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    installer.install_managed_runner("audio-separator", accept_terms=True)
    edited = dict(stems_custom.get_runner("audio-separator"))
    edited["executable"] = "/Users/me/tools/audio-separator"
    stems_custom.upsert_runner(edited)

    out = installer.uninstall_managed_runner("audio-separator")
    assert out["removed_registration"] is False and out["kept_registration"] == "audio-separator"
    assert stems_custom.get_runner("audio-separator")["executable"] == "/Users/me/tools/audio-separator"
    assert out["removed_venv"] is True


def test_manual_entry_inside_runners_root_is_never_claimed_by_another_install(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    other_exe = runner_root / "custom-user-tool" / "audio-separator"
    other_exe.parent.mkdir(parents=True, exist_ok=True)
    other_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    before = stems_custom.upsert_runner({
        "id": "audio-separator",
        "name": "Custom inside runners root",
        "executable": str(other_exe),
        "args": ["--output_dir", "{output_dir}", "{input}"],
    })
    res = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert res["runner"]["id"] == "managed-audio-separator"
    assert stems_custom.get_runner("audio-separator") == before
    out = installer.uninstall_managed_runner("audio-separator")
    assert out["removed_registration"] is True
    assert stems_custom.get_runner("audio-separator") == before


def test_system_demucs_cli_id_and_direct_demucs_stay_author_restricted(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import numpy as np
    from aftertake_engine import models
    from aftertake_engine.project import Project, encode, write_json

    assert models.classify_license(
        {"provider": "external", "commercial_safe": True, "tool": "My Splitter", "runner_id": "system-demucs-cli"}
    ) == "author_restricted"
    assert models.classify_license(
        {"provider": "external", "commercial_safe": True, "tool": "My Splitter", "runner_id": "system-deformer-m"}
    ) == "author_restricted"
    assert stems_custom._inferred_restricted_tier(Path("/opt/bin/demucs"), ["-o", "{output_dir}", "{input}"]) == "author_restricted"
    assert stems_custom._inferred_restricted_tier(Path("/opt/bin/demucs"), ["-n", "htdemucs_ft", "-o", "{output_dir}", "{input}"]) == "author_restricted"
    assert stems_custom._inferred_restricted_tier(Path("/opt/bin/demucs"), ["-n", "custom-cleared", "-o", "{output_dir}", "{input}"]) is None
    assert stems_custom._inferred_restricted_tier(Path("/opt/bin/deformer-separate"), ["--ckpt", "x"]) == "author_restricted"

    if sys.platform == "win32":
        return

    # Direct renamed demucs executable with htdemucs and commercial_cleared=True still records author_restricted
    root = tmp_path / "projects" / "song"
    sr = 48000
    t = np.arange(int(0.5 * sr)) / sr
    mix = np.stack([0.2 * np.sin(2 * np.pi * 220 * t)] * 2, axis=1).astype(np.float32)
    encode(mix, root / "audio.wav", sr)
    write_json(root / "project.json", {
        "schema_version": 1, "title": "demucs-tier-test", "slug": "song",
        "audio": "audio.wav", "sample_rate": sr, "channels": 2, "duration": 0.5,
    })
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    proj = Project(root)
    src_wav = root / "audio.wav"
    fake_demucs = tmp_path / "demucs"
    fake_demucs.write_text(
        "#!/bin/sh\nout=''\nwhile [ $# -gt 0 ]; do if [ \"$1\" = '-o' ]; then out=\"$2\"; shift 2; else shift; fi; done\n"
        f"mkdir -p \"$out\"\ncp '{src_wav}' \"$out/vocals.wav\"\ncp '{src_wav}' \"$out/no_vocals.wav\"\n",
        encoding="utf-8",
    )
    fake_demucs.chmod(0o755)
    _setup_isolated_env(tmp_path, monkeypatch)
    stems_custom.upsert_runner({
        "id": "my-splitter",
        "name": "My Renamed Tool",
        "executable": str(fake_demucs),
        "args": ["-n", "htdemucs", "-o", "{output_dir}", "{input}"],
        "sample_locked": "off",
        "commercial_cleared": True,
    })
    res = stems_custom.run_custom_stem_runner(proj, "my-splitter")
    assert res["source"]["license_tier"] == "author_restricted"
    assert "commercial_safe" not in res["source"] or res["source"]["commercial_safe"] is False


def test_reinstall_verifies_checkpoint_sha256(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    good = b"real-deformer-s-weights"
    monkeypatch.setattr(installer, "MANAGED_RUNNERS", tuple(
        {**r, "checkpoint": ("deformer_s.pt", hashlib.sha256(good).hexdigest())} if r["id"] == "deformer-s" else r
        for r in installer.MANAGED_RUNNERS))
    monkeypatch.setattr(installer, "_RUNNERS_BY_ID", {r["id"]: r for r in installer.MANAGED_RUNNERS})
    downloads: list[str] = []

    def _fake_download(url: str, dest: Path, **kw) -> Path:
        downloads.append(dest.name)
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.name.endswith(".tar.gz"):
            _make_tar(dest, [("DeFormer-x/pyproject.toml", "[project]\nname='deformer'\n", "file")])
        else:
            dest.write_bytes(good)
        return dest

    monkeypatch.setattr(installer, "_download_verified", _fake_download)
    ckpt = runner_root / "checkpoints" / "deformer_s.pt"
    ckpt.parent.mkdir(parents=True)
    ckpt.write_bytes(b"truncated")                       # a damaged file from an earlier, interrupted run
    installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    assert "deformer_s.pt" in downloads and ckpt.read_bytes() == good

    downloads.clear()
    installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    assert "deformer_s.pt" not in downloads              # intact: kept, not fetched again


def test_partial_install_is_listed_and_cleaned(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    venv = runner_root / "_venvs" / "demucs-cli" / "bin"
    venv.mkdir(parents=True)                             # a cancelled install: venv started, no receipt
    (runner_root / "checkpoints").mkdir(parents=True)
    stale = runner_root / "checkpoints" / ".deformer_m.pt.999999.tmp"
    stale.write_bytes(b"half")
    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["demucs-cli"]["partial"] is True and listed["demucs-cli"]["installed"] is False
    assert listed["deformer-m"]["partial"] is True        # a half-downloaded checkpoint
    assert listed["deformer-s"]["partial"] is False and listed["audio-separator"]["partial"] is False

    installer.uninstall_managed_runner("demucs-cli")
    out = installer.uninstall_managed_runner("deformer-m")
    assert out["removed_tmp"] == 1 and not stale.exists()
    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert not any(r["partial"] for r in listed.values())
    assert not (runner_root / "_venvs" / "demucs-cli").exists()


def test_corrupt_sibling_receipt_keeps_shared_venv(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    def _fake_download(url: str, dest: Path, **kw) -> Path:
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.name.endswith(".tar.gz"):
            _make_tar(dest, [("DeFormer-x/pyproject.toml", "[project]\nname='deformer'\n", "file")])
        else:
            dest.write_bytes(b"w")
        return dest

    monkeypatch.setattr(installer, "_download_verified", _fake_download)
    monkeypatch.setattr(installer, "_sha256_file", lambda path, cancel_check=None: installer._RUNNERS_BY_ID[
        "deformer-m" if path.name == "deformer_m.pt" else "deformer-s"]["checkpoint"][1])
    installer.install_managed_runner("deformer-m", accept_terms=True, accept_noncommercial=True)
    installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    (runner_root / "receipts" / "deformer-s.json").write_text("{not json", encoding="utf-8")

    out = installer.uninstall_managed_runner("deformer-m")
    assert out["removed_venv"] is False and out["kept_venv_unreadable_receipt"] is True
    assert (runner_root / "_venvs" / "deformer").is_dir()
    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["deformer-s"]["partial"] is True and listed["deformer-s"]["installed"] is False
    out_s = installer.uninstall_managed_runner("deformer-s")    # the broken one can be cleaned up too
    assert out_s["removed_venv"] is True


def test_download_sweeps_stale_tmp_and_cancel_leaves_none(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    payload = b"x" * (installer._CHUNK_BYTES * 3)
    cancel_state = {"after_write": False, "saw_tmp_nonempty": False}

    class _Resp:
        headers = {"Content-Length": str(len(payload))}

        def __init__(self) -> None:
            self._buf = io.BytesIO(payload)
            self._calls = 0

        def read(self, n: int = -1) -> bytes:
            self._calls += 1
            data = self._buf.read(n)
            if self._calls == 1:
                cancel_state["after_write"] = True
            return data

        def __enter__(self):
            return self

        def __exit__(self, *a) -> None:
            pass

    monkeypatch.setattr(installer.urllib.request, "urlopen", lambda req, timeout=60: _Resp())
    dest = tmp_path / "dl" / "model.pt"
    dest.parent.mkdir()
    dead = dest.parent / ".model.pt.999999.tmp"      # a pid that is not running: an earlier killed run
    dead.write_bytes(b"old")
    keep = dest.parent / ".other.pt.999999.tmp"       # another file's leftover is not this download's business
    keep.write_bytes(b"other")
    tmp_path_active = dest.with_name(f".{dest.name}.{os.getpid()}.tmp")

    def _cancel_after_written_chunk() -> bool:
        if cancel_state["after_write"] and tmp_path_active.is_file() and tmp_path_active.stat().st_size > 0:
            cancel_state["saw_tmp_nonempty"] = True
            return True
        return False

    from aftertake_engine.stems_local import StemsCancelled
    with pytest.raises(StemsCancelled):
        installer._download_verified("https://example.com/model.pt", dest, cancel_check=_cancel_after_written_chunk)
    assert cancel_state["saw_tmp_nonempty"] is True
    assert not dead.exists() and keep.exists()
    assert sorted(p.name for p in dest.parent.iterdir()) == [".other.pt.999999.tmp"]


def test_ensure_uv_prefers_pinned_managed_uv(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    monkeypatch.delenv("AFTERTAKE_UV", raising=False)
    monkeypatch.setattr(installer, "_is_macos_arm64", lambda: True)
    ambient = tmp_path / "homebrew" / "uv"
    ambient.parent.mkdir()
    ambient.write_text("#!/bin/sh\necho uv 9.9.9\n", encoding="utf-8")
    ambient.chmod(0o755)
    monkeypatch.setenv("PATH", f"{ambient.parent}{os.pathsep}{os.environ.get('PATH', '')}")
    tools = runner_root.parent / "tools"

    def _fake_download(url: str, dest: Path, **kw) -> Path:
        assert url == installer.UV_MAC_ARM64_URL and kw["expected_sha256"] == installer.UV_MAC_ARM64_SHA256
        _make_tar(dest, [("uv-aarch64-apple-darwin/uv", "#!/bin/sh\necho uv 0.12.1\n", "file")])
        return dest

    monkeypatch.setattr(installer, "_download_verified", _fake_download)
    got = installer.ensure_uv(log=lambda _: None)
    assert got == tools / "uv" and got != ambient
    meta = json.loads((tools / "uv.json").read_text(encoding="utf-8"))
    assert meta["version"] == installer.UV_VERSION and meta["sha256"] == hashlib.sha256(got.read_bytes()).hexdigest()

    # reused as long as it is the same binary; replaced when it changed
    monkeypatch.setattr(installer, "_download_verified", lambda *a, **k: pytest.fail("downloaded again"))
    assert installer.ensure_uv(log=lambda _: None) == got
    got.write_text("#!/bin/sh\necho tampered\n", encoding="utf-8")
    monkeypatch.setattr(installer, "_download_verified", _fake_download)
    assert installer.ensure_uv(log=lambda _: None) == got
    assert "0.12.1" in got.read_text(encoding="utf-8")

    monkeypatch.setenv("AFTERTAKE_UV", str(ambient))       # an explicit choice still wins
    assert installer.ensure_uv(log=lambda _: None) == ambient


def test_managed_runner_tier_cannot_be_lifted(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from aftertake_engine import models

    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    for rid in ("demucs-cli", "managed-demucs-cli", "managed-demucs-cli-2", "managed-deformer-m", "managed-deformer-s",
                "deformer-m"):
        src = {"provider": "external", "tool": "My Renamed Splitter", "runner_id": rid, "commercial_safe": True}
        assert models.classify_license(src) == "author_restricted", rid
        assert stems._normalize_import_source(src)["license_tier"] == "author_restricted", rid
    plain = {"provider": "external", "tool": "My Splitter", "runner_id": "my-splitter", "commercial_safe": True}
    assert models.classify_license(plain) == "cleared"

    venv_exe = runner_root / "_venvs" / "deformer" / "bin" / "deformer-separate"
    assert installer.managed_tier_for_executable(venv_exe) == "author_restricted"
    assert installer.managed_tier_for_executable(runner_root / "_venvs" / "demucs-cli" / "bin" / "python") == "author_restricted"
    assert installer.managed_tier_for_executable(runner_root / "_venvs" / "audio-separator" / "bin" / "x") == "unverified"
    assert installer.managed_tier_for_executable(tmp_path / "elsewhere" / "demucs") is None


def test_incomplete_part_set_refusal_explains_itself() -> None:
    import numpy as np

    groups = {p: (False, [(Path(f"{p}.wav"), 1, None)]) for p in ("vocals", "drums", "bass", "guitar", "keyboard",
                                                                      "strings", "woodwinds", "brass", "percussion", "other")}
    with pytest.raises(stems.SampleLockRefused, match="2·4·6"):
        stems._try_sample_locked_import(None, np.zeros((10, 2), np.float32), -20.0, 48000, 2, groups,
                                        {"provider": "external"}, (Path("x"), 0, 0, 0, 0), [], lambda *_: None)


@pytest.mark.skipif(os.name == "nt", reason="the app stops a Windows engine with TerminateProcess + a Job Object")
def test_sigterm_cancel_reaps_uv_tree_and_leaves_no_tmp(tmp_path: Path) -> None:
    """The app's 취소 (and quitting mid-install) SIGTERM the real engine process: uv and its children die with it."""
    import signal
    import subprocess
    import time

    state = tmp_path / "state"
    state.mkdir()
    fake_uv = tmp_path / "bin" / "uv"
    fake_uv.parent.mkdir()
    fake_uv.write_text(
        f"#!{sys.executable}\n"
        "import os, pathlib, subprocess, sys, time\n"
        "args = sys.argv[1:]\n"
        "state = pathlib.Path(os.environ['FAKE_UV_STATE'])\n"
        "if args[:1] == ['venv']:\n"
        "    b = pathlib.Path(args[-1]) / 'bin'; b.mkdir(parents=True, exist_ok=True)\n"
        "    py = b / 'python'; py.write_text('#!/bin/sh\\nexit 0\\n'); py.chmod(0o755)\n"
        "    sys.exit(0)\n"
        "if args[:2] == ['pip', 'install']:\n"
        "    gc = subprocess.Popen([sys.executable, '-c', 'import time\\nwhile True: time.sleep(0.2)'])\n"
        "    (state / 'grandchild.pid').write_text(str(gc.pid))\n"
        "    (state / 'child.pid').write_text(str(os.getpid()))\n"
        "    print('Resolving dependencies', flush=True)\n"
        "    while True: time.sleep(0.2)\n"
        "sys.exit(0)\n",
        encoding="utf-8",
    )
    fake_uv.chmod(0o755)
    env = dict(os.environ)
    env.update({
        "AFTERTAKE_RUNNER_ROOT": str(tmp_path / "support" / "runners"),
        "AFTERTAKE_STEM_RUNNERS": str(tmp_path / "support" / "stem_runners.json"),
        "AFTERTAKE_UV": str(fake_uv),
        "FAKE_UV_STATE": str(state),
        "AFTERTAKE_LANG": "ko",
    })
    env.pop("AFTERTAKE_DISABLE_NC_RUNNER_INSTALL", None)
    engine = subprocess.Popen(
        [sys.executable, "-m", "aftertake_engine.cli", "stems-runner-install", "demucs-cli",
         "--accept-terms", "--accept-noncommercial", "--json"],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL,
    )
    try:
        deadline = time.monotonic() + 90
        while not (state / "grandchild.pid").exists() or not (state / "child.pid").exists():
            assert engine.poll() is None, engine.communicate()
            assert time.monotonic() < deadline, "fake uv never started"
            time.sleep(0.05)
        time.sleep(0.3)
        child = int((state / "child.pid").read_text(encoding="utf-8"))
        grandchild = int((state / "grandchild.pid").read_text(encoding="utf-8"))
        engine.send_signal(signal.SIGTERM)
        _, err = engine.communicate(timeout=30)
    finally:
        if engine.poll() is None:
            engine.kill()
    assert engine.returncode == 1
    assert "외부 러너 설치를 취소했어요" in err.decode("utf-8", "replace")
    from aftertake_engine import _os as engine_os

    deadline = time.monotonic() + 10
    while (engine_os.pid_alive(child) or engine_os.pid_alive(grandchild)) and time.monotonic() < deadline:
        time.sleep(0.05)
    assert not engine_os.pid_alive(child), "uv survived the cancel"
    assert not engine_os.pid_alive(grandchild), "uv's child survived the cancel"
    support = tmp_path / "support"
    assert [p for p in support.rglob("*.tmp")] == []
    assert not (support / "runners" / "receipts" / "demucs-cli.json").exists()
    assert not (support / "stem_runners.json").exists()


# -- round 11: Range resume, retry backoff, friendly localized errors --------------------------------
class _FakeHTTPResp:
    def __init__(
        self,
        chunks: list[bytes | BaseException],
        *,
        status: int = 200,
        headers: dict[str, str] | None = None,
    ) -> None:
        self._chunks = list(chunks)
        self.status = status
        self.headers = dict(headers or {})

    def read(self, n: int = -1) -> bytes:
        if not self._chunks:
            return b""
        item = self._chunks.pop(0)
        if isinstance(item, BaseException):
            raise item
        return item

    def getcode(self) -> int:
        return self.status

    def __enter__(self) -> "_FakeHTTPResp":
        return self

    def __exit__(self, *args) -> None:
        pass


def test_download_resumes_with_range_after_read_timeout(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    part1, part2, part3 = b"A" * 2048, b"B" * 2048, b"C" * 1024
    payload = part1 + part2 + part3
    sha = hashlib.sha256(payload).hexdigest()
    total = len(payload)
    seen_ranges: list[str | None] = []
    seen_timeouts: list[float] = []
    logs: list[str] = []

    def _fake_urlopen(req, timeout=0):
        seen_ranges.append(req.get_header("Range"))
        seen_timeouts.append(timeout)
        n = len(seen_ranges)
        if n == 1:
            return _FakeHTTPResp(
                [part1, TimeoutError("The read operation timed out")],
                status=200,
                headers={"Content-Length": str(total)},
            )
        if n == 2:
            assert req.get_header("Range") == f"bytes={len(part1)}-"
            return _FakeHTTPResp(
                [part2, TimeoutError("The read operation timed out")],
                status=206,
                headers={
                    "Content-Range": f"bytes {len(part1)}-{total - 1}/{total}",
                    "Content-Length": str(len(part2) + len(part3)),
                },
            )
        assert req.get_header("Range") == f"bytes={len(part1) + len(part2)}-"
        return _FakeHTTPResp(
            [part3],
            status=206,
            headers={
                "Content-Range": f"bytes {len(part1) + len(part2)}-{total - 1}/{total}",
                "Content-Length": str(len(part3)),
            },
        )

    monkeypatch.setattr(installer.urllib.request, "urlopen", _fake_urlopen)
    monkeypatch.setenv("AFTERTAKE_LANG", "ko")
    dest = tmp_path / "deformer_m.pt"
    out = installer._download_verified(
        "https://example.com/deformer_m.pt",
        dest,
        expected_sha256=sha,
        log=logs.append,
        retry_sleep=lambda _: None,
    )
    assert out == dest
    assert dest.read_bytes() == payload
    assert seen_ranges == [None, f"bytes={len(part1)}-", f"bytes={len(part1) + len(part2)}-"]
    assert all(t == installer._DOWNLOAD_TIMEOUT_S for t in seen_timeouts)
    assert any("이어서 다시 받아요" in m for m in logs)
    assert list(tmp_path.glob("*.tmp")) == []


def test_download_handles_200_ignore_range_and_premature_eof(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    part1, part2 = b"1" * 1024, b"2" * 1024
    payload = part1 + part2
    sha = hashlib.sha256(payload).hexdigest()
    calls = {"n": 0}

    def _fake_urlopen(req, timeout=0):
        calls["n"] += 1
        if calls["n"] == 1:
            # premature EOF: claims full length, closes after part1
            return _FakeHTTPResp([part1], status=200, headers={"Content-Length": str(len(payload))})
        assert req.get_header("Range") == f"bytes={len(part1)}-"
        # server ignores Range and sends 200 OK from byte 0: must truncate, never duplicate
        return _FakeHTTPResp([payload], status=200, headers={"Content-Length": str(len(payload))})

    monkeypatch.setattr(installer.urllib.request, "urlopen", _fake_urlopen)
    dest = tmp_path / "weights.pt"
    installer._download_verified(
        "https://example.com/weights.pt",
        dest,
        expected_sha256=sha,
        log=lambda _: None,
        retry_sleep=lambda _: None,
    )
    assert calls["n"] == 2
    assert dest.read_bytes() == payload
    assert list(tmp_path.glob("*.tmp")) == []


def test_download_invalid_content_range_and_416_reset_cleanly(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import urllib.error

    part1 = b"X" * 512
    payload = b"X" * 512 + b"Y" * 512
    sha = hashlib.sha256(payload).hexdigest()
    calls = {"n": 0}

    def _fake_urlopen(req, timeout=0):
        calls["n"] += 1
        if calls["n"] == 1:
            return _FakeHTTPResp([part1, TimeoutError("The read operation timed out")], status=200,
                                 headers={"Content-Length": str(len(payload))})
        if calls["n"] == 2:
            # mismatched Content-Range start
            return _FakeHTTPResp([b"BAD"], status=206,
                                 headers={"Content-Range": f"bytes 0-{len(payload) - 1}/{len(payload)}"})
        if calls["n"] == 3:
            assert req.get_header("Range") is None
            return _FakeHTTPResp([part1, TimeoutError("The read operation timed out")], status=200,
                                 headers={"Content-Length": str(len(payload))})
        if calls["n"] == 4:
            assert req.get_header("Range") == f"bytes={len(part1)}-"
            raise urllib.error.HTTPError(req.full_url, 416, "Range Not Satisfiable", {}, None)
        assert req.get_header("Range") is None
        return _FakeHTTPResp([payload], status=200, headers={"Content-Length": str(len(payload))})

    monkeypatch.setattr(installer.urllib.request, "urlopen", _fake_urlopen)
    dest = tmp_path / "range.pt"
    installer._download_verified(
        "https://example.com/range.pt",
        dest,
        expected_sha256=sha,
        log=lambda _: None,
        retry_sleep=lambda _: None,
    )
    assert calls["n"] == 5
    assert dest.read_bytes() == payload
    assert list(tmp_path.glob("*.tmp")) == []


def test_download_416_with_complete_verified_tmp_publishes_directly(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import urllib.error

    payload = b"Z" * 1024
    sha = hashlib.sha256(payload).hexdigest()
    calls = {"n": 0}

    def _fake_urlopen(req, timeout=0):
        calls["n"] += 1
        if calls["n"] == 1:
            return _FakeHTTPResp([payload, TimeoutError("The read operation timed out")], status=200,
                                 headers={"Content-Length": str(len(payload))})
        raise urllib.error.HTTPError(req.full_url, 416, "Range Not Satisfiable", {}, None)

    monkeypatch.setattr(installer.urllib.request, "urlopen", _fake_urlopen)
    dest = tmp_path / "done.pt"
    installer._download_verified(
        "https://example.com/done.pt",
        dest,
        expected_sha256=sha,
        log=lambda _: None,
        retry_sleep=lambda _: None,
    )
    assert calls["n"] == 2
    assert dest.read_bytes() == payload
    assert list(tmp_path.glob("*.tmp")) == []


def test_download_non_retryable_errors_fail_immediately(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import errno
    import ssl
    import urllib.error

    cases = [
        (urllib.error.HTTPError("https://example.com/a", 404, "Not Found", {}, None), "HTTP 404"),
        (ssl.SSLCertVerificationError("CERTIFICATE_VERIFY_FAILED"), "SSL"),
        (OSError(errno.ENOSPC, "No space left on device"), "저장 공간"),
    ]
    monkeypatch.setenv("AFTERTAKE_LANG", "ko")
    for exc, needle in cases:
        calls = {"n": 0}

        def _fail(req, timeout=0, _exc=exc):
            calls["n"] += 1
            raise _exc

        monkeypatch.setattr(installer.urllib.request, "urlopen", _fail)
        dest = tmp_path / "fail.pt"
        with pytest.raises(ProjectError, match=needle):
            installer._download_verified(
                "https://example.com/fail.pt",
                dest,
                log=lambda _: None,
                retry_sleep=lambda _: None,
            )
        assert calls["n"] == 1
        assert list(tmp_path.glob("*.tmp")) == []


@pytest.mark.parametrize("lang_code, timeout_needle, dns_needle, http503_needle", [
    ("ko", "시간 초과", "DNS", "HTTP 503"),
    ("en", "timed out", "DNS", "HTTP 503"),
    ("ja", "タイムアウト", "DNS", "HTTP 503"),
    ("zh-Hans", "超时", "DNS", "HTTP 503"),
])
def test_download_exhausted_retries_emit_friendly_localized_messages(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    lang_code: str,
    timeout_needle: str,
    dns_needle: str,
    http503_needle: str,
) -> None:
    import socket
    import urllib.error

    monkeypatch.setenv("AFTERTAKE_LANG", lang_code)
    errors = [
        (TimeoutError("The read operation timed out"), timeout_needle),
        (urllib.error.URLError(socket.gaierror(8, "nodename nor servname provided")), dns_needle),
        (urllib.error.HTTPError("https://example.com/m", 503, "Service Unavailable", {}, None), http503_needle),
    ]
    for exc, needle in errors:
        calls = {"n": 0}

        def _fail(req, timeout=0, _exc=exc):
            calls["n"] += 1
            raise _exc

        monkeypatch.setattr(installer.urllib.request, "urlopen", _fail)
        dest = tmp_path / "m.pt"
        with pytest.raises(ProjectError) as info:
            installer._download_verified(
                "https://example.com/m.pt",
                dest,
                max_attempts=2,
                log=lambda _: None,
                retry_sleep=lambda _: None,
            )
        msg = str(info.value)
        assert needle in msg
        assert "The read operation timed out" not in msg
        assert calls["n"] == 2
        assert list(tmp_path.glob("*.tmp")) == []


def test_safe_extract_tar_and_run_streaming_friendly_errors(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import errno
    import tarfile as _tarfile

    monkeypatch.setenv("AFTERTAKE_LANG", "ko")
    monkeypatch.delenv("UV_HTTP_TIMEOUT", raising=False)
    monkeypatch.delenv("UV_HTTP_RETRIES", raising=False)
    bad_tar = tmp_path / "broken.tar.gz"
    bad_tar.write_bytes(b"not-a-valid-tar-archive")
    with pytest.raises(ProjectError, match="압축 파일을 풀지 못했어요"):
        installer._safe_extract_tar(bad_tar, tmp_path / "out")

    # Extraction ENOSPC reports extraction space error, not download wording.
    orig_open = _tarfile.open
    def _enospc_tar(*a, **kw):
        raise OSError(errno.ENOSPC, "No space left on device")
    monkeypatch.setattr(_tarfile, "open", _enospc_tar)
    with pytest.raises(ProjectError, match="압축 파일을 풀지 못했어요"):
        installer._safe_extract_tar(bad_tar, tmp_path / "out2")
    monkeypatch.setattr(_tarfile, "open", orig_open)

    env = installer._clean_installer_env()
    assert env["UV_HTTP_TIMEOUT"] == "120"
    assert env["UV_HTTP_RETRIES"] == "5"

    # Explicit user overrides survive setdefault.
    monkeypatch.setenv("UV_HTTP_TIMEOUT", "42")
    monkeypatch.setenv("UV_HTTP_RETRIES", "3")
    env_override = installer._clean_installer_env()
    assert env_override["UV_HTTP_TIMEOUT"] == "42"
    assert env_override["UV_HTTP_RETRIES"] == "3"

    cases = [
        (["No space left on device (os error 28)"], "저장 공간이 부족해"),
        (["Failed to download wheel", "Caused by: os error 112 not enough space on the disk"], "저장 공간이 부족해"),
        (["Failed to fetch metadata", "Caused by: HTTP status client error (403 Forbidden)"], "HTTP 403"),
        (["Failed to download wheel", "Caused by: certificate verify failed (UnknownIssuer)"], "SSL"),
        (["Failed to download wheel", "Caused by: Permission denied (os error 13)"], "권한"),
        (["warning: The read operation timed out, retrying", "error: No space left on device (os error 28)"], "저장 공간이 부족해"),
        (["xcode-select: error: invalid active developer path"], "Xcode Command Line Tools"),
        (["Failed to download distribution due to network timeout"], "네트워크 연결이 불안정하거나 시간이 초과됐어요"),
        (["weird opaque internal crash xyz"], "종료 코드 1"),
    ]
    for lines, expected in cases:
        script = tmp_path / "fail_step.py"
        body = "".join(f"print({ln!r}, flush=True)\n" for ln in lines)
        script.write_text(
            f"import sys\n{body}sys.exit(1)\n",
            encoding="utf-8",
            newline="\n",
        )
        seen_logs: list[str] = []
        with pytest.raises(ProjectError) as info:
            installer._run_streaming([sys.executable, str(script)], env=env, log=seen_logs.append)
        assert expected in str(info.value)
        assert "The read operation timed out" not in str(info.value)
        assert all("The read operation timed out" not in m for m in seen_logs)
        assert "weird opaque internal crash xyz" not in str(info.value)


@pytest.mark.parametrize("lang_code, retry_needle, dl_needle, install_needle, timeout_needle", [
    ("ko", "다시 시도하고 있어요", "내려받는 중… (torch)", "가상환경에 패키지 설치", "시간이 초과됐어요"),
    ("en", "retrying", "Downloading package… (torch)", "Installing packages", "timed out"),
    ("ja", "再試行しています", "ダウンロード中…（torch）", "仮想環境にパッケージ", "タイムアウトしました"),
    ("zh-Hans", "正在重试", "正在下载软件包…（torch）", "隔离虚拟环境", "超时"),
])
def test_run_streaming_filters_raw_child_output_in_all_languages(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    lang_code: str,
    retry_needle: str,
    dl_needle: str,
    install_needle: str,
    timeout_needle: str,
) -> None:
    monkeypatch.setenv("AFTERTAKE_LANG", lang_code)
    env = installer._clean_installer_env()

    ok_script = tmp_path / "ok_retry.py"
    ok_script.write_text(
        "print('warning: The read operation timed out, retrying', flush=True)\n"
        "print('Downloading torch (70.1MiB)', flush=True)\n"
        "print('Installing collected packages', flush=True)\n"
        "print('opaque debug line that must not leak', flush=True)\n",
        encoding="utf-8",
        newline="\n",
    )
    ok_logs: list[str] = []
    installer._run_streaming([sys.executable, str(ok_script)], env=env, log=ok_logs.append)
    assert any(retry_needle in m for m in ok_logs)
    assert any(dl_needle in m for m in ok_logs)
    assert any(install_needle in m for m in ok_logs)
    assert all("The read operation timed out" not in m for m in ok_logs)
    assert all("opaque debug line" not in m for m in ok_logs)

    fail_script = tmp_path / "fail_timeout.py"
    fail_script.write_text(
        "import sys\nprint('The read operation timed out', flush=True)\nsys.exit(1)\n",
        encoding="utf-8",
        newline="\n",
    )
    fail_logs: list[str] = []
    with pytest.raises(ProjectError) as info:
        installer._run_streaming([sys.executable, str(fail_script)], env=env, log=fail_logs.append)
    assert timeout_needle in str(info.value)
    assert all("The read operation timed out" not in m for m in fail_logs)
    assert "The read operation timed out" not in str(info.value)


def test_download_206_completeness_and_unsolicited_partial_rejected(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    # 1) Unpinned 206 with bytes 2-5/* and 1-byte body after known_total=6 must resume, never publish 3 bytes.
    calls = {"n": 0}
    def _short_star_with_known_total(req, timeout=0):
        calls["n"] += 1
        if calls["n"] == 1:
            return _FakeHTTPResp([b"ab", TimeoutError("The read operation timed out")], status=200,
                                 headers={"Content-Length": "6"})
        if calls["n"] == 2:
            assert req.get_header("Range") == "bytes=2-"
            return _FakeHTTPResp([b"c"], status=206, headers={"Content-Range": "bytes 2-5/*"})
        assert req.get_header("Range") == "bytes=3-"
        return _FakeHTTPResp([b"def"], status=206, headers={"Content-Range": "bytes 3-5/6", "Content-Length": "3"})

    monkeypatch.setattr(installer.urllib.request, "urlopen", _short_star_with_known_total)
    dest = tmp_path / "star.bin"
    installer._download_verified("https://example.com/star.bin", dest, log=lambda _: None, retry_sleep=lambda _: None)
    assert dest.read_bytes() == b"abcdef"
    assert calls["n"] == 3

    # 2) Unpinned 206 with bytes 2-5/* when known_total is 0 (no Content-Length on attempt 1) rejects and restarts.
    calls["n"] = 0
    def _unverifiable_star(req, timeout=0):
        calls["n"] += 1
        if calls["n"] == 1:
            return _FakeHTTPResp([b"ab", TimeoutError("The read operation timed out")], status=200, headers={})
        if calls["n"] == 2:
            return _FakeHTTPResp([b"c"], status=206, headers={"Content-Range": "bytes 2-5/*"})
        assert req.get_header("Range") is None
        return _FakeHTTPResp([b"abcdef"], status=200, headers={"Content-Length": "6"})

    monkeypatch.setattr(installer.urllib.request, "urlopen", _unverifiable_star)
    dest2 = tmp_path / "star2.bin"
    installer._download_verified("https://example.com/star2.bin", dest2, log=lambda _: None, retry_sleep=lambda _: None)
    assert dest2.read_bytes() == b"abcdef"
    assert calls["n"] == 3

    # 3) Contradictory bytes 2-5/3 and unsolicited 206 at offset 0 are rejected.
    calls["n"] = 0
    def _contradictory_and_unsolicited(req, timeout=0):
        calls["n"] += 1
        if calls["n"] == 1:
            return _FakeHTTPResp([b"x"], status=206, headers={"Content-Range": "bytes 0-5/6"})
        if calls["n"] == 2:
            return _FakeHTTPResp([b"ab", TimeoutError("The read operation timed out")], status=200, headers={})
        if calls["n"] == 3:
            return _FakeHTTPResp([b"cdef"], status=206, headers={"Content-Range": "bytes 2-5/3"})
        assert req.get_header("Range") is None
        return _FakeHTTPResp([b"abcdef"], status=200, headers={"Content-Length": "6"})

    monkeypatch.setattr(installer.urllib.request, "urlopen", _contradictory_and_unsolicited)
    dest3 = tmp_path / "bad206.bin"
    installer._download_verified("https://example.com/bad206.bin", dest3, log=lambda _: None, retry_sleep=lambda _: None)
    assert dest3.read_bytes() == b"abcdef"
    assert calls["n"] == 4


def test_download_local_io_errors_and_cleanup_preserve_primary_error(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import builtins
    import errno
    import urllib.error

    monkeypatch.setenv("AFTERTAKE_LANG", "ko")

    # 1) OSError(EIO) on output close fails immediately as disk error (1 attempt, not retried as network).
    real_open = builtins.open
    class _FailCloseFile:
        def __init__(self, f): self._f = f
        def write(self, data): return self._f.write(data)
        def flush(self): self._f.flush()
        def close(self):
            self._f.close()
            raise OSError(errno.EIO, "input/output error")

    attempts = {"n": 0}
    def _ok_resp(req, timeout=0):
        attempts["n"] += 1
        return _FakeHTTPResp([b"hello"], status=200, headers={"Content-Length": "5"})

    def _wrapped_open(path, mode="r", *a, **kw):
        f = real_open(path, mode, *a, **kw)
        if str(path).endswith(".tmp") and "b" in mode and ("w" in mode or "a" in mode):
            return _FailCloseFile(f)
        return f

    monkeypatch.setattr(installer.urllib.request, "urlopen", _ok_resp)
    monkeypatch.setattr(builtins, "open", _wrapped_open)
    with pytest.raises(ProjectError, match="저장하지 못했어요"):
        installer._download_verified("https://example.com/eio.bin", tmp_path / "eio.bin",
                                     log=lambda _: None, retry_sleep=lambda _: None)
    assert attempts["n"] == 1
    monkeypatch.setattr(builtins, "open", real_open)

    # 2) PermissionError during 416 SHA-256 verification translates to localized disk error.
    calls = {"n": 0}
    def _resp_416(req, timeout=0):
        calls["n"] += 1
        if calls["n"] == 1:
            return _FakeHTTPResp([b"hello", TimeoutError("The read operation timed out")], status=200,
                                 headers={"Content-Length": "5"})
        raise urllib.error.HTTPError(req.full_url, 416, "Range Not Satisfiable", {}, None)

    monkeypatch.setattr(installer.urllib.request, "urlopen", _resp_416)
    monkeypatch.setattr(installer, "_sha256_file", lambda *a, **kw: (_ for _ in ()).throw(PermissionError("denied")))
    with pytest.raises(ProjectError, match="저장하지 못했어요"):
        installer._download_verified("https://example.com/p416.bin", tmp_path / "p416.bin",
                                     expected_sha256="a" * 64, log=lambda _: None, retry_sleep=lambda _: None)

    # 3) Cleanup unlink failure never masks the original checksum ProjectError.
    orig_sha = hashlib.sha256(b"hello").hexdigest()
    monkeypatch.setattr(installer, "_sha256_file", lambda *a, **kw: orig_sha)
    monkeypatch.setattr(installer.urllib.request, "urlopen",
                        lambda req, timeout=0: _FakeHTTPResp([b"hello"], status=200, headers={"Content-Length": "5"}))
    real_unlink = installer._os.unlink
    def _fail_final_unlink(p):
        if Path(p).exists():
            raise PermissionError("held")
        return True
    monkeypatch.setattr(installer._os, "unlink", _fail_final_unlink)
    with pytest.raises(ProjectError, match="무결성"):
        installer._download_verified("https://example.com/badsha.bin", tmp_path / "badsha.bin",
                                     expected_sha256="0" * 64, log=lambda _: None, retry_sleep=lambda _: None)
    monkeypatch.setattr(installer._os, "unlink", real_unlink)


def test_download_retry_ceilings_clamped_strictly(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    # 1) Oversized max_attempts=18 is strictly clamped to _DOWNLOAD_MAX_TOTAL_ATTEMPTS (16).
    calls = {"n": 0}
    def _always_timeout(req, timeout=0):
        calls["n"] += 1
        raise TimeoutError("The read operation timed out")

    monkeypatch.setattr(installer.urllib.request, "urlopen", _always_timeout)
    with pytest.raises(ProjectError):
        installer._download_verified("https://example.com/cap.bin", tmp_path / "cap.bin",
                                     max_attempts=18, log=lambda _: None, retry_sleep=lambda _: None)
    assert calls["n"] == installer._DOWNLOAD_MAX_TOTAL_ATTEMPTS

    # 2) Progressing attempts still stop at _DOWNLOAD_MAX_TOTAL_ATTEMPTS (16).
    calls["n"] = 0
    def _progress_then_timeout(req, timeout=0):
        calls["n"] += 1
        if calls["n"] == 1:
            return _FakeHTTPResp([b"a", TimeoutError("The read operation timed out")], status=200,
                                 headers={"Content-Length": "100"})
        return _FakeHTTPResp([b"a", TimeoutError("The read operation timed out")], status=206,
                             headers={"Content-Range": f"bytes {calls['n'] - 1}-{calls['n'] - 1}/100"})

    monkeypatch.setattr(installer.urllib.request, "urlopen", _progress_then_timeout)
    with pytest.raises(ProjectError):
        installer._download_verified("https://example.com/prog.bin", tmp_path / "prog.bin",
                                     max_attempts=2, log=lambda _: None, retry_sleep=lambda _: None)
    assert calls["n"] == installer._DOWNLOAD_MAX_TOTAL_ATTEMPTS


def _make_zip(path: Path, entries: list[tuple[str, bytes | str, int | None]]) -> Path:
    import zipfile

    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name, data, mode in entries:
            # Assign after construction so ZipInfo.__init__ on Windows does not normalize '\' to '/'.
            info = zipfile.ZipInfo(filename="placeholder")
            info.filename = name
            if mode is not None:
                info.external_attr = (mode & 0xFFFF) << 16
            raw = data.encode("utf-8") if isinstance(data, str) else data
            zf.writestr(info, raw)
    return path


def test_safe_extract_zip_refuses_traversal_links_drives_and_zip_bomb(tmp_path: Path) -> None:
    import zipfile

    bad_cases = [
        ("trav.zip", [("../escape.txt", b"boom", None)]),
        ("abs.zip", [("/abs.txt", b"boom", None)]),
        ("drive.zip", [("C:drive.txt", b"boom", None)]),
        ("backslash.zip", [(r"a\b.txt", b"boom", None)]),
        ("nullbyte.zip", [("uv\x00.exe", b"boom", None)]),
        ("symlink.zip", [("uv.exe", b"/etc/passwd", stat.S_IFLNK | 0o777)]),
    ]
    for idx, (fname, entries) in enumerate(bad_cases):
        zp = _make_zip(tmp_path / fname, entries)
        with pytest.raises(ProjectError):
            installer._safe_extract_zip(zp, tmp_path / f"bad-{idx}")

    empty_zip = tmp_path / "empty.zip"
    with zipfile.ZipFile(empty_zip, "w"):
        pass
    with pytest.raises(ProjectError, match="비어"):
        installer._safe_extract_zip(empty_zip, tmp_path / "bad-empty")

    corrupt_zip = tmp_path / "corrupt.zip"
    corrupt_zip.write_bytes(b"not-a-zip")
    with pytest.raises(ProjectError, match="풀지 못했어요"):
        installer._safe_extract_zip(corrupt_zip, tmp_path / "bad-corrupt")

    bomb_zip = _make_zip(tmp_path / "bomb.zip", [("uv.exe", b"A" * 128, None)])
    with pytest.raises(ProjectError, match="허용 크기"):
        installer._safe_extract_zip(bomb_zip, tmp_path / "bad-bomb", max_uncompressed_bytes=64)

    # Spoofed declared file_size=0 in header is rejected safely (CRC/BadZipFile).
    spoof_zip = _make_zip(tmp_path / "spoof.zip", [("uv.exe", b"B" * 128, None)])
    orig_infolist = zipfile.ZipFile.infolist
    def _spoof_infolist(self):
        items = orig_infolist(self)
        for it in items:
            it.file_size = 0
        return items
    with pytest.MonkeyPatch.context() as mp:
        mp.setattr(zipfile.ZipFile, "infolist", _spoof_infolist)
        with pytest.raises(ProjectError, match="풀지 못했어요"):
            installer._safe_extract_zip(spoof_zip, tmp_path / "bad-spoof", max_uncompressed_bytes=64)

    # Streamed byte counter catches an entry whose actual read exceeds max_uncompressed_bytes.
    stream_zip = _make_zip(tmp_path / "stream.zip", [("uv.exe", b"C" * 16, None)])
    with pytest.MonkeyPatch.context() as mp:
        mp.setattr(zipfile.ZipFile, "open", lambda self, info, mode="r": io.BytesIO(b"C" * 128))
        with pytest.raises(ProjectError, match="허용 크기"):
            installer._safe_extract_zip(stream_zip, tmp_path / "bad-stream", max_uncompressed_bytes=64)

    good_zip = _make_zip(
        tmp_path / "good.zip",
        [("uv-x86_64-pc-windows-msvc/uv.exe", b"fake-uv-win-binary", None)],
    )
    out = installer._safe_extract_zip(good_zip, tmp_path / "good-out")
    extracted = out / "uv-x86_64-pc-windows-msvc" / "uv.exe"
    assert extracted.read_bytes() == b"fake-uv-win-binary"


def test_ensure_uv_windows_x64_downloads_verifies_and_reuses_zip(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    monkeypatch.delenv("AFTERTAKE_UV", raising=False)
    monkeypatch.setattr(installer, "_is_macos_arm64", lambda: False)
    monkeypatch.setattr(installer, "_is_windows_x64", lambda: True)
    ambient = tmp_path / "ambient" / "uv"
    ambient.parent.mkdir()
    ambient.write_text("#!/bin/sh\necho uv 9.9.9\n", encoding="utf-8")
    ambient.chmod(0o755)
    monkeypatch.setenv("PATH", f"{ambient.parent}{os.pathsep}{os.environ.get('PATH', '')}")
    tools = runner_root.parent / "tools"

    def _fake_download(url: str, dest: Path, **kw) -> Path:
        assert url == installer.UV_WIN_X64_URL
        assert kw["expected_sha256"] == installer.UV_WIN_X64_SHA256
        assert dest.name == "uv.zip"
        _make_zip(dest, [("uv-x86_64-pc-windows-msvc/uv.exe", b"uv-0.12.1-win", None)])
        return dest

    monkeypatch.setattr(installer, "_download_verified", _fake_download)
    got = installer.ensure_uv(log=lambda _: None)
    assert got == tools / "uv.exe" and got != ambient
    assert got.read_bytes() == b"uv-0.12.1-win"
    meta = json.loads((tools / "uv.json").read_text(encoding="utf-8"))
    assert meta["version"] == installer.UV_VERSION
    assert meta["archive_sha256"] == installer.UV_WIN_X64_SHA256
    assert meta["sha256"] == hashlib.sha256(got.read_bytes()).hexdigest()

    # Reused without re-download while intact.
    monkeypatch.setattr(installer, "_download_verified", lambda *a, **k: pytest.fail("downloaded again"))
    assert installer.ensure_uv(log=lambda _: None) == got

    # Missing or empty archive_sha256 in uv.json forces verified re-download.
    for bad_meta in (
        {"version": installer.UV_VERSION, "sha256": meta["sha256"]},
        {"version": installer.UV_VERSION, "archive_sha256": "", "sha256": meta["sha256"]},
    ):
        (tools / "uv.json").write_text(json.dumps(bad_meta), encoding="utf-8")
        assert installer._managed_uv_ok(got, expected_archive_sha256=installer.UV_WIN_X64_SHA256) is False
        monkeypatch.setattr(installer, "_download_verified", _fake_download)
        assert installer.ensure_uv(log=lambda _: None) == got
        monkeypatch.setattr(installer, "_download_verified", lambda *a, **k: pytest.fail("downloaded again"))

    # Tampered binary triggers verified re-download.
    got.write_bytes(b"tampered")
    monkeypatch.setattr(installer, "_download_verified", _fake_download)
    assert installer.ensure_uv(log=lambda _: None) == got
    assert got.read_bytes() == b"uv-0.12.1-win"

    # Explicit AFTERTAKE_UV still wins.
    monkeypatch.setenv("AFTERTAKE_UV", str(ambient))
    assert installer.ensure_uv(log=lambda _: None) == ambient


def test_partial_cleanup_without_receipt_preserves_manual_deformer_m_sharing_s_venv(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    def _fake_download(url: str, dest: Path, **kw) -> Path:
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.name.endswith(".tar.gz"):
            _make_tar(dest, [("DeFormer-x/pyproject.toml", "[project]\nname='deformer'\n", "file")])
        else:
            dest.write_bytes(b"w")
        return dest

    monkeypatch.setattr(installer, "_download_verified", _fake_download)
    monkeypatch.setattr(
        installer,
        "_sha256_file",
        lambda path, cancel_check=None: installer._RUNNERS_BY_ID[
            "deformer-m" if path.name == "deformer_m.pt" else "deformer-s"
        ]["checkpoint"][1],
    )
    res_s = installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    shared_exe = res_s["receipt"]["executable"]
    manual_m = stems_custom.upsert_runner({
        "id": "deformer-m",
        "name": "DeFormer M",
        "executable": shared_exe,
        "args": ["--ckpt", str(tmp_path / "custom-m.pt"), "{input}", "-o", "{output_dir}"],
        "sample_locked": "off",
    })
    stale = runner_root / "checkpoints" / ".deformer_m.pt.999999.tmp"
    stale.write_bytes(b"half")

    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["deformer-m"]["partial"] is True
    assert listed["deformer-m"]["registered"] is False

    out = installer.uninstall_managed_runner("deformer-m")
    assert out["removed_registration"] is False
    assert out["removed_venv"] is False
    assert out["removed_tmp"] == 1
    assert not stale.exists()
    assert stems_custom.get_runner("deformer-m") == manual_m
    assert stems_custom.get_runner("deformer-s")["executable"] == shared_exe


def test_uninstall_rechecks_executable_under_registry_lock(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    installer.install_managed_runner("audio-separator", accept_terms=True)
    repointed = dict(stems_custom.get_runner("audio-separator"))
    repointed["executable"] = str(tmp_path / "other" / "audio-separator")

    real_load = stems_custom.load_runners
    fired = {"done": False}

    def _repoint_once():
        if not fired["done"]:
            fired["done"] = True
            # Write directly under the already-held lock to simulate a concurrent edit
            # landing between receipt inspection and lock acquisition.
            path = stems_custom.runners_path()
            data = {"schema_version": stems_custom.SCHEMA_VERSION, "runners": [repointed]}
            path.write_text(json.dumps(data), encoding="utf-8")
        return real_load()

    monkeypatch.setattr(stems_custom, "load_runners", _repoint_once)
    out = installer.uninstall_managed_runner("audio-separator")
    monkeypatch.setattr(stems_custom, "load_runners", real_load)
    assert fired["done"] is True
    assert out["removed_registration"] is False
    assert out["kept_registration"] == "audio-separator"
    assert stems_custom.get_runner("audio-separator")["executable"] == repointed["executable"]


def test_disk_full_recognizes_windows_winerror_and_isolated_uv_cache(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    for code in (112, 39):
        err = OSError("disk full")
        err.winerror = code
        assert installer._is_disk_full(err) is True

    other = OSError("access denied")
    other.winerror = 5
    assert installer._is_disk_full(other) is False

    env = installer._clean_installer_env()
    assert Path(env["UV_CACHE_DIR"]) == runner_root.parent / "tools" / "uv-cache"
    assert Path(env["UV_PYTHON_INSTALL_DIR"]) == runner_root.parent / "tools" / "python"


def test_cuda_accelerator_flags_specs_and_cpu_to_cuda_rebuild(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    gpu_info = {"name": "NVIDIA GeForce RTX 4070", "driver_version": "566.14", "memory_mb": 12288}
    assert installer.runner_accelerator_info(platform="win32", env={}, gpu_detector=lambda: gpu_info) == {
        "accelerator": "cuda",
        "cuda_tag": "cu128",
        "gpu_name": "NVIDIA GeForce RTX 4070",
    }
    assert installer.runner_accelerator_info(platform="win32", env={"AFTERTAKE_RUNNER_DEVICE": "cpu"}, gpu_detector=lambda: gpu_info) == {
        "accelerator": "cpu",
        "cuda_tag": None,
        "gpu_name": None,
    }
    assert installer.runner_accelerator_info(platform="win32", env={"AFTERTAKE_RUNNER_DEVICE": "cuda"}, gpu_detector=lambda: None) == {
        "accelerator": "cuda",
        "cuda_tag": "cu128",
        "gpu_name": None,
    }
    assert installer.runner_accelerator_info(platform="win32", env={}, gpu_detector=lambda: None) == {
        "accelerator": "cpu",
        "cuda_tag": None,
        "gpu_name": None,
    }

    flags = installer._uv_torch_flags({"accelerator": "cuda", "cuda_tag": "cu128"})
    assert flags == [
        "--torch-backend", "cu128",
        "--exclude-newer-package", "torch=false",
        "--exclude-newer-package", "torchaudio=false",
        "--exclude-newer-package", "torchvision=false",
    ]
    assert installer._uv_torch_flags({"accelerator": "cpu"}) == []

    sep_spec = installer._spec("audio-separator")
    assert installer._runner_pypi_spec(sep_spec, {"accelerator": "cuda"}) == f"audio-separator[gpu]=={installer.AUDIO_SEPARATOR_VERSION}"
    assert installer._runner_pypi_spec(sep_spec, {"accelerator": "cpu"}) == f"audio-separator[cpu]=={installer.AUDIO_SEPARATOR_VERSION}"

    monkeypatch.setenv("UV_TORCH_BACKEND", "cpu")
    clean_env = installer._clean_installer_env()
    assert "UV_TORCH_BACKEND" not in clean_env

    # First install on CPU, then upgrade to CUDA: venv must rebuild with cu128 flags + [gpu] extra.
    recorded_cmds: list[list[str]] = []
    real_run = installer._run_streaming
    target_torch = {"ver": "2.11.0"}

    def _spy_run(argv, **kwargs):
        recorded_cmds.append(list(argv))
        return real_run(argv, **kwargs)

    monkeypatch.setattr(installer, "_run_streaming", _spy_run)
    monkeypatch.setattr(
        installer,
        "_resolved_versions",
        lambda uv, py, env: {"uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": target_torch["ver"]}},
    )
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    cpu_res = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert cpu_res["receipt"]["accelerator"] == "cpu"
    assert cpu_res["receipt"]["package_spec"].startswith("audio-separator[cpu]==")

    recorded_cmds.clear()
    target_torch["ver"] = "2.11.0+cu128"
    monkeypatch.setattr(
        installer,
        "runner_accelerator_info",
        lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4070"},
    )
    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["audio-separator"]["accelerator"] == "cpu"
    assert listed["audio-separator"]["available_accelerator"] == "cuda"
    assert listed["audio-separator"]["gpu_name"] == "RTX 4070"
    assert listed["audio-separator"]["approx_size_mb"] == 4400

    cuda_res = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert cuda_res["receipt"]["accelerator"] == "cuda"
    assert cuda_res["receipt"]["cuda_tag"] == "cu128"
    assert cuda_res["receipt"]["gpu_name"] == "RTX 4070"
    assert cuda_res["receipt"]["package_spec"] == f"audio-separator[gpu]=={installer.AUDIO_SEPARATOR_VERSION}"
    assert any("venv" in cmd and "--clear" in cmd for cmd in recorded_cmds)
    pip_cmd = next(cmd for cmd in recorded_cmds if "pip" in cmd and "install" in cmd)
    assert "--torch-backend" in pip_cmd and "cu128" in pip_cmd
    assert "torch=false" in pip_cmd and "torchaudio=false" in pip_cmd and "torchvision=false" in pip_cmd
    assert f"audio-separator[gpu]=={installer.AUDIO_SEPARATOR_VERSION}" in pip_cmd

    # Shared-venv sibling receipt (real deformer-m + deformer-s in group "deformer") syncs accelerator fields on rebuild.
    def_venv = installer._venvs_dir() / "deformer"
    installer._venv_bin_dir(def_venv).mkdir(parents=True, exist_ok=True)
    def_exe = installer._venv_entrypoint(def_venv, "deformer-separate")
    installer._venv_python(def_venv).write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    def_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    ckpt_dir = installer._checkpoints_dir()
    ckpt_dir.mkdir(parents=True, exist_ok=True)
    (ckpt_dir / "deformer_m.pt").write_bytes(b"m")
    (ckpt_dir / "deformer_s.pt").write_bytes(b"s")
    (ckpt_dir / "DeFormer-LICENSE").write_text("CC-BY-NC-4.0\n", encoding="utf-8")
    monkeypatch.setattr(installer.urllib.request, "urlopen", lambda *a, **kw: (_ for _ in ()).throw(AssertionError("unexpected network request")))
    real_sha = installer._sha256_file
    monkeypatch.setattr(
        installer,
        "_sha256_file",
        lambda p, *a: installer.DEFORMER_M_SHA256 if Path(p).name == "deformer_m.pt" else installer.DEFORMER_S_SHA256 if Path(p).name == "deformer_s.pt" else real_sha(p, *a),
    )

    def _fake_def_run(argv, **kwargs):
        if len(argv) > 1 and argv[1] == "venv":
            t = Path(argv[-1])
            installer._venv_bin_dir(t).mkdir(parents=True, exist_ok=True)
            installer._venv_python(t).write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            installer._venv_entrypoint(t, "deformer-separate").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")

    monkeypatch.setattr(installer, "_run_streaming", _fake_def_run)
    sib_path = installer._receipt_path("deformer-m")
    installer.write_json(sib_path, {
        "schema_version": 1, "id": "deformer-m", "registered_id": "deformer-m",
        "venv_group": "deformer", "executable": str(def_exe),
        "accelerator": "cpu", "cuda_tag": None, "gpu_name": None,
    })
    target_torch["ver"] = "2.11.0"
    monkeypatch.setattr(
        installer,
        "runner_accelerator_info",
        lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None},
    )
    installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    sib_after = installer.read_json(sib_path)
    assert sib_after["accelerator"] == "cpu"
    assert sib_after["cuda_tag"] is None
    target_torch["ver"] = "2.11.0+cu128"
    monkeypatch.setattr(
        installer,
        "runner_accelerator_info",
        lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4070"},
    )
    installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    sib_cuda = installer.read_json(sib_path)
    assert sib_cuda["accelerator"] == "cuda"
    assert sib_cuda["cuda_tag"] == "cu128"
    assert sib_cuda["gpu_name"] == "RTX 4070"
    sib_path.unlink()
    installer._receipt_path("deformer-s").unlink()


def test_cuda_switch_rollback_preserves_venv_receipts_and_user_edits(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    target_torch = {"ver": "2.11.0"}
    monkeypatch.setattr(
        installer,
        "_resolved_versions",
        lambda uv, py, env: {"uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": target_torch["ver"]}},
    )

    # P1-04: CUDA reinstall on owned managed runner preserves user-edited name, args, and timeout_seconds.
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    cpu_sep = installer.install_managed_runner("audio-separator", accept_terms=True)
    edited = dict(stems_custom.get_runner("audio-separator"))
    edited["name"] = "my-preset"
    edited["timeout_seconds"] = 301
    edited["args"] = ["--model_filename", "my.onnx", "--output_dir", "{output_dir}", "{input}"]
    stems_custom.upsert_runner(edited)

    target_torch["ver"] = "2.11.0+cu128"
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4080"})
    cuda_sep = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert cuda_sep["runner"]["id"] == "audio-separator"
    assert cuda_sep["runner"]["name"] == "my-preset"
    assert cuda_sep["runner"]["timeout_seconds"] == 301
    assert cuda_sep["runner"]["args"] == ["--model_filename", "my.onnx", "--output_dir", "{output_dir}", "{input}"]
    assert cuda_sep["runner"]["executable"] == cpu_sep["runner"]["executable"]

    # P1-03: Failed CUDA -> CPU switch restores working CUDA venv, executable, and receipt intact.
    sep_exe = Path(cuda_sep["receipt"]["executable"])
    sep_exe.write_text("#!/bin/sh\n# cuda-marker\n", encoding="utf-8")
    real_run = installer._run_streaming

    def _fail_first_uv(argv, **kw):
        raise RuntimeError("interrupted switch")

    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_run_streaming", _fail_first_uv)
    with pytest.raises(RuntimeError, match="interrupted switch"):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    assert sep_exe.is_file() and "cuda-marker" in sep_exe.read_text(encoding="utf-8")
    assert installer._read_receipt("audio-separator")["accelerator"] == "cuda"
    monkeypatch.setattr(installer, "_run_streaming", real_run)

    # P1-03: Shared venv rollback when adding CUDA DeFormer-S fails after CPU DeFormer-M is installed.
    def _fake_dl(url, dest: Path, **kw):
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(b"ckpt")
        return dest

    def_real_sha = installer._sha256_file
    monkeypatch.setattr(installer, "_download_verified", _fake_dl)
    monkeypatch.setattr(installer.urllib.request, "urlopen", lambda *a, **kw: (_ for _ in ()).throw(AssertionError("unexpected network request")))
    monkeypatch.setattr(
        installer,
        "_sha256_file",
        lambda p, *a: installer.DEFORMER_M_SHA256 if Path(p).name == "deformer_m.pt" else installer.DEFORMER_S_SHA256 if Path(p).name == "deformer_s.pt" else def_real_sha(p, *a),
    )
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    # Fake deformer venv + receipt directly so we don't depend on tar contents.
    def_venv = installer._venvs_dir() / "deformer"
    def_bin = installer._venv_bin_dir(def_venv)
    def_bin.mkdir(parents=True, exist_ok=True)
    def_py = installer._venv_python(def_venv)
    def_exe = installer._venv_entrypoint(def_venv, "deformer-separate")
    def_py.write_text("#!/bin/sh\n# cpu-deformer-py\n", encoding="utf-8")
    def_exe.write_text("#!/bin/sh\n# cpu-deformer-exe\n", encoding="utf-8")
    def_ckpt = installer._checkpoints_dir() / "deformer_m.pt"
    def_ckpt.parent.mkdir(parents=True, exist_ok=True)
    def_ckpt.write_bytes(b"m")
    (installer._checkpoints_dir() / "DeFormer-LICENSE").write_text("CC-BY-NC-4.0\n", encoding="utf-8")
    installer.write_json(installer._receipt_path("deformer-m"), {
        "schema_version": 1, "id": "deformer-m", "registered_id": "deformer-m",
        "venv_group": "deformer", "executable": str(def_exe), "accelerator": "cpu",
        "cuda_tag": None, "gpu_name": None,
    })
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4080"})
    monkeypatch.setattr(installer, "_run_streaming", _fail_first_uv)
    with pytest.raises(RuntimeError, match="interrupted switch"):
        installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    assert def_exe.is_file() and "cpu-deformer-exe" in def_exe.read_text(encoding="utf-8")
    assert installer._read_receipt("deformer-m")["accelerator"] == "cpu"
    assert not installer._receipt_path("deformer-s").exists()

    # P2-01: Mismatched torch==2.0+cpu under CUDA target is refused and rolls back.
    monkeypatch.setattr(installer, "_run_streaming", real_run)
    monkeypatch.setattr(installer, "_detect_venv_torch_accel", lambda uv, py, env: "cpu")
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.0.0+cpu"},
    })
    with pytest.raises(ProjectError, match="CUDA"):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    assert sep_exe.is_file() and "cuda-marker" in sep_exe.read_text(encoding="utf-8")
    assert installer._read_receipt("audio-separator")["accelerator"] == "cuda"

    # P2-01 / B2: Fresh runner with mismatched torch==2.0+cpu or +cu121 under cu128 target leaves no receipt.
    monkeypatch.setattr(installer, "_detect_venv_torch_accel", lambda uv, py, env: None)
    with pytest.raises(ProjectError, match="CUDA"):
        installer.install_managed_runner("demucs-cli", accept_terms=True, accept_noncommercial=True)
    assert not installer._receipt_path("demucs-cli").exists()

    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.0.0+cu121"},
    })
    with pytest.raises(ProjectError, match="CUDA"):
        installer.install_managed_runner("demucs-cli", accept_terms=True, accept_noncommercial=True)
    assert not installer._receipt_path("demucs-cli").exists()

    # A1: Subprocess hard-exit (simulating Windows TerminateJobObject) mid-switch is recovered via .switch.json
    # while unrelated .bak- and .bak-archived folders stay untouched.
    unrel_empty = installer._venvs_dir() / ".deformer.bak-"
    unrel_arch = installer._venvs_dir() / ".deformer.bak-archived"
    unrel_empty.mkdir(parents=True, exist_ok=True)
    unrel_arch.mkdir(parents=True, exist_ok=True)
    child_code = (
        "import os, pathlib, sys; "
        f"sys.path.insert(0, {str(Path(installer.__file__).resolve().parents[1])!r}); "
        "from aftertake_engine import stems_runner_install as inst; "
        "fake_uv = pathlib.Path(sys.argv[1]); "
        "inst.ensure_uv = lambda **kw: fake_uv; "
        "inst._os.mac_build_tools_ready = lambda: True; "
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cpu', 'cuda_tag': None, 'gpu_name': None}; "
        "inst._run_streaming = lambda *a, **kw: os._exit(77); "
        "inst.install_managed_runner('audio-separator', accept_terms=True)"
    )
    fake_uv = tmp_path / "bin" / "uv"
    child_env = dict(os.environ)
    child_env["PYTHONIOENCODING"] = "utf-8"
    proc = subprocess.run(
        [sys.executable, "-c", child_code, str(fake_uv)],
        env=child_env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    assert proc.returncode == 77, proc.stderr
    assert not sep_exe.exists()
    assert installer._switch_journal_path("audio-separator").is_file()
    listed_after = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed_after["audio-separator"]["installed"] is True
    assert sep_exe.is_file() and "cuda-marker" in sep_exe.read_text(encoding="utf-8")
    assert not installer._switch_journal_path("audio-separator").exists()
    assert unrel_empty.is_dir() and unrel_arch.is_dir()

    # A2: Concurrent edit between upsert_managed_runner and receipt write error is preserved (not deleted).
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0+cu128"},
    })
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4080"})
    real_write_json = installer.write_json

    def _edit_then_fail_receipt(path, data):
        if Path(path) == installer._receipt_path("demucs-cli"):
            cur = stems_custom.get_runner("demucs-cli")
            cur["name"] = "concurrent-edit"
            cur["timeout_seconds"] = 302
            stems_custom.upsert_runner(cur)
            raise OSError("receipt write boom")
        return real_write_json(path, data)

    monkeypatch.setattr(installer, "write_json", _edit_then_fail_receipt)
    with pytest.raises(OSError, match="receipt write boom"):
        installer.install_managed_runner("demucs-cli", accept_terms=True, accept_noncommercial=True)
    preserved_entry = stems_custom.get_runner("demucs-cli")
    assert preserved_entry["name"] == "concurrent-edit" and preserved_entry["timeout_seconds"] == 302
    assert not installer._receipt_path("demucs-cli").exists()

    # A2: When prior_executable changes and receipt write fails without concurrent edits, exact previous entry is restored.
    old_exe_path = str(tmp_path / "old-sep" / "audio-separator")
    Path(old_exe_path).parent.mkdir(parents=True, exist_ok=True)
    Path(old_exe_path).write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    rec_sep = installer._read_receipt("audio-separator")
    rec_sep["executable"] = old_exe_path
    real_write_json(installer._receipt_path("audio-separator"), rec_sep)
    cur_sep = stems_custom.get_runner("audio-separator")
    cur_sep["executable"] = old_exe_path
    stems_custom.upsert_runner(cur_sep)

    def _fail_sep_receipt(path, data):
        if Path(path) == installer._receipt_path("audio-separator"):
            raise OSError("sep receipt boom")
        return real_write_json(path, data)

    monkeypatch.setattr(installer, "write_json", _fail_sep_receipt)
    with pytest.raises(OSError, match="sep receipt boom"):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    assert stems_custom.get_runner("audio-separator")["executable"] == old_exe_path
    monkeypatch.setattr(installer, "write_json", real_write_json)

    # B1: Persistent ENOSPC on real shared-venv sibling (deformer-m) rolls back primary (deformer-s)
    # receipt with zero extra writes and cleans up .pre-*.tmp backups.
    def_m_receipt_p = installer._receipt_path("deformer-m")
    def_s_receipt_p = installer._receipt_path("deformer-s")
    real_write_json(def_m_receipt_p, {
        "schema_version": 1, "id": "deformer-m", "registered_id": "deformer-m",
        "venv_group": "deformer", "executable": str(def_exe),
        "accelerator": "cpu", "cuda_tag": None, "gpu_name": None,
    })
    real_write_json(def_s_receipt_p, {
        "schema_version": 1, "id": "deformer-s", "registered_id": "deformer-s",
        "venv_group": "deformer", "executable": str(def_exe),
        "accelerator": "cpu", "cuda_tag": None, "gpu_name": None,
    })
    def_ckpt_s = installer._checkpoints_dir() / "deformer_s.pt"
    def_ckpt_s.parent.mkdir(parents=True, exist_ok=True)
    def_ckpt_s.write_bytes(b"s")
    def_py.write_text("#!/bin/sh\n# cpu-deformer-py\n", encoding="utf-8")
    def_exe.write_text("#!/bin/sh\n# cpu-deformer-exe\n", encoding="utf-8")
    monkeypatch.setattr(installer, "_detect_venv_torch_accel", lambda uv, py, env: "cpu")

    def _enospc_on_deformer_m(path, data):
        if Path(path) == def_m_receipt_p:
            raise OSError(errno.ENOSPC, "No space left on device")
        return real_write_json(path, data)

    def _fake_deformer_uv(argv, **kw):
        if len(argv) > 1 and argv[1] == "venv":
            target = Path(argv[-1])
            bdir = installer._venv_bin_dir(target)
            bdir.mkdir(parents=True, exist_ok=True)
            installer._venv_python(target).write_text("#!/bin/sh\n# cuda-deformer-py\n", encoding="utf-8")
            installer._venv_entrypoint(target, "deformer-separate").write_text("#!/bin/sh\n# cuda-deformer-exe\n", encoding="utf-8")

    monkeypatch.setattr(installer, "_run_streaming", _fake_deformer_uv)
    monkeypatch.setattr(installer, "write_json", _enospc_on_deformer_m)
    with pytest.raises(OSError):
        installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    assert installer._read_receipt("deformer-s")["accelerator"] == "cpu"
    assert installer._read_receipt("deformer-m")["accelerator"] == "cpu"
    assert def_exe.is_file() and "cpu-deformer-exe" in def_exe.read_text(encoding="utf-8")
    assert not list(installer._receipts_dir().glob("*.pre-*.tmp"))


def _make_minimal_project(tmp_path: Path) -> project.Project:
    proj_dir = tmp_path / "proj"
    proj_dir.mkdir(parents=True, exist_ok=True)
    wav = proj_dir / "song.wav"
    wav.write_bytes(b"RIFF")
    project.write_json(proj_dir / "project.json", {
        "schema_version": 1, "title": "Synth", "slug": "proj",
        "audio": "song.wav", "sample_rate": 44100, "channels": 2, "duration": 0.1,
    })
    return project.Project(proj_dir)


def _run_killpoint_child(tmp_path: Path, snippet: str) -> subprocess.CompletedProcess[str]:
    fake_uv = tmp_path / "bin" / "uv"
    child_code = (
        "import os, pathlib, sys\n"
        f"sys.path.insert(0, {str(Path(installer.__file__).resolve().parents[1])!r})\n"
        "from aftertake_engine import stems_custom, stems_runner_install as inst\n"
        "fake_uv = pathlib.Path(sys.argv[1])\n"
        "inst.ensure_uv = lambda **kw: fake_uv\n"
        "inst._os.mac_build_tools_ready = lambda: True\n"
        "def _forbid_net(*a, **kw):\n"
        "    raise AssertionError('unexpected network request')\n"
        "inst.urllib.request.urlopen = _forbid_net\n"
        "def _default_fake_run(argv, **kw):\n"
        "    if len(argv) > 1 and argv[1] == 'venv':\n"
        "        b = inst._venv_bin_dir(pathlib.Path(argv[-1])); b.mkdir(parents=True, exist_ok=True)\n"
        "        py = inst._venv_python(pathlib.Path(argv[-1])); py.write_text('#!/bin/sh\\nexit 0\\n', encoding='utf-8'); py.chmod(0o755)\n"
        "    elif argv[1:3] == ['pip', 'install']:\n"
        "        vpy = pathlib.Path(argv[argv.index('--python') + 1]); tgt = argv[-1]\n"
        "        name = 'audio-separator' if tgt.startswith('audio-separator') else ('demucs' if tgt.startswith('demucs') else 'deformer-separate')\n"
        "        ep = vpy.parent / (f'{name}.exe' if os.name == 'nt' else name); ep.write_text('#!/bin/sh\\n# NEW-OK\\n', encoding='utf-8'); ep.chmod(0o755)\n"
        "inst._run_streaming = _default_fake_run\n"
        + snippet
    )
    child_env = dict(os.environ)
    child_env["PYTHONIOENCODING"] = "utf-8"
    return subprocess.run(
        [sys.executable, "-c", child_code, str(fake_uv)],
        env=child_env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )


def test_switch_journal_c1_killpoints_recover_idempotently(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    # (a) Fresh install killed right after upsert_managed_runner (before primary receipt write).
    proc_a = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cpu', 'cuda_tag': None, 'gpu_name': None}\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0'}}\n"
        "real_upsert = stems_custom.upsert_managed_runner\n"
        "def _upsert_then_die(*a, **kw):\n"
        "    r = real_upsert(*a, **kw)\n"
        "    os._exit(77)\n"
        "stems_custom.upsert_managed_runner = _upsert_then_die\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_a.returncode == 77, proc_a.stderr
    assert stems_custom.load_runners() == [] or [r["id"] for r in stems_custom.load_runners()] == ["audio-separator"]
    assert installer._switch_journal_path("audio-separator").is_file()
    for _ in range(2):
        listed = {r["id"]: r for r in installer.list_managed_runners()}
        assert listed["audio-separator"]["installed"] is False
        assert stems_custom.load_runners() == []
        assert not installer._receipt_path("audio-separator").exists()
        assert not installer._switch_journal_path("audio-separator").exists()
        assert not list(installer._receipts_dir().glob("*.pre-*.tmp"))

    # Setup CPU audio-separator with marker for (b), (d), (e).
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    cpu_sep = installer.install_managed_runner("audio-separator", accept_terms=True)
    sep_exe = Path(cpu_sep["receipt"]["executable"])
    sep_exe.write_text("#!/bin/sh\n# CPU-OK\n", encoding="utf-8")

    # (e) Killed right after writing initial journal, BEFORE _os.rename(venv_dir, bak).
    proc_e = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._os.rename = lambda src, dst: os._exit(77)\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_e.returncode == 77, proc_e.stderr
    assert installer._switch_journal_path("audio-separator").is_file()
    for _ in range(2):
        listed = {r["id"]: r for r in installer.list_managed_runners()}
        assert listed["audio-separator"]["installed"] is True
        assert listed["audio-separator"]["accelerator"] == "cpu"
        assert "CPU-OK" in sep_exe.read_text(encoding="utf-8")
        assert not installer._switch_journal_path("audio-separator").exists()

    # (b) CPU -> CUDA switch killed right after primary CUDA receipt write (before committed=True).
    proc_b = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_b.returncode == 77, proc_b.stderr
    assert installer._read_receipt("audio-separator")["accelerator"] == "cuda"
    assert installer._switch_journal_path("audio-separator").is_file()
    for _ in range(2):
        listed = {r["id"]: r for r in installer.list_managed_runners()}
        assert listed["audio-separator"]["installed"] is True
        assert listed["audio-separator"]["accelerator"] == "cpu"
        assert installer._read_receipt("audio-separator")["accelerator"] == "cpu"
        assert "CPU-OK" in sep_exe.read_text(encoding="utf-8")
        assert not installer._switch_journal_path("audio-separator").exists()
        assert not list(installer._receipts_dir().glob("*.pre-*.tmp"))

    # (d) CPU -> CUDA switch killed right AFTER committed=True write (before cleanup).
    proc_d = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._switch_journal_path('audio-separator') and d.get('committed') is True:\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_d.returncode == 77, proc_d.stderr
    assert installer._switch_journal_path("audio-separator").is_file()
    for _ in range(2):
        listed = {r["id"]: r for r in installer.list_managed_runners()}
        assert listed["audio-separator"]["installed"] is True
        assert listed["audio-separator"]["accelerator"] == "cuda"
        assert installer._read_receipt("audio-separator")["accelerator"] == "cuda"
        assert not installer._switch_journal_path("audio-separator").exists()
        assert not list(installer._receipts_dir().glob("*.pre-*.tmp"))
        assert not list(installer._venvs_dir().glob(".audio-separator.bak-*"))

    # (c) Shared deformer switch killed right after sibling (deformer-m) receipt write (before committed=True).
    def_venv = installer._venvs_dir() / "deformer"
    def_bin = installer._venv_bin_dir(def_venv)
    def_bin.mkdir(parents=True, exist_ok=True)
    installer._venv_python(def_venv).write_text("#!/bin/sh\n# CPU-DEF-PY\n", encoding="utf-8")
    def_exe = installer._venv_entrypoint(def_venv, "deformer-separate")
    def_exe.write_text("#!/bin/sh\n# CPU-DEF-EXE\n", encoding="utf-8")
    ckpt_dir = installer._checkpoints_dir()
    ckpt_dir.mkdir(parents=True, exist_ok=True)
    (ckpt_dir / "deformer_m.pt").write_bytes(b"m")
    (ckpt_dir / "deformer_s.pt").write_bytes(b"s")
    (ckpt_dir / "DeFormer-LICENSE").write_text("CC-BY-NC-4.0\n", encoding="utf-8")
    monkeypatch.setattr(installer.urllib.request, "urlopen", lambda *a, **kw: (_ for _ in ()).throw(AssertionError("unexpected network request")))
    installer.write_json(installer._receipt_path("deformer-m"), {
        "schema_version": 1, "id": "deformer-m", "registered_id": "deformer-m",
        "venv_group": "deformer", "executable": str(def_exe),
        "accelerator": "cpu", "cuda_tag": None, "gpu_name": None,
    })
    proc_c = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "inst._sha256_file = (lambda real: (lambda p, *a: inst.DEFORMER_S_SHA256 if pathlib.Path(p).name == 'deformer_s.pt' else real(p, *a)))(inst._sha256_file)\n"
        "def _fake_run(argv, **kw):\n"
        "    if len(argv) > 1 and argv[1] == 'venv':\n"
        "        t = pathlib.Path(argv[-1]); b = inst._venv_bin_dir(t); b.mkdir(parents=True, exist_ok=True)\n"
        "        inst._venv_python(t).write_text('#!/bin/sh\\n# CUDA-DEF-PY\\n', encoding='utf-8')\n"
        "        inst._venv_entrypoint(t, 'deformer-separate').write_text('#!/bin/sh\\n# CUDA-DEF-EXE\\n', encoding='utf-8')\n"
        "inst._run_streaming = _fake_run\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('deformer-m'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('deformer-s', accept_terms=True, accept_noncommercial=True)\n",
    )
    assert proc_c.returncode == 77, proc_c.stderr
    assert installer._read_receipt("deformer-m")["accelerator"] == "cuda"
    assert installer._receipt_path("deformer-s").is_file()
    for _ in range(2):
        listed = {r["id"]: r for r in installer.list_managed_runners()}
        assert listed["deformer-m"]["installed"] is True
        assert listed["deformer-m"]["accelerator"] == "cpu"
        assert listed["deformer-s"]["installed"] is False
        assert "CPU-DEF-EXE" in def_exe.read_text(encoding="utf-8")
        assert not installer._receipt_path("deformer-s").exists()
        assert all(r["id"] != "deformer-s" for r in stems_custom.load_runners())
        assert not installer._switch_journal_path("deformer").exists()
        assert not list(installer._receipts_dir().glob("*.pre-*.tmp"))


def test_switch_journal_c2_recovery_failure_blocks_callers_and_pid_reuse(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    cpu_sep = installer.install_managed_runner("audio-separator", accept_terms=True)
    sep_exe = Path(cpu_sep["receipt"]["executable"])
    sep_exe.write_text("#!/bin/sh\n# CPU-SAFE\n", encoding="utf-8")

    # Inject PermissionError on restoring bak -> venv during a failed CUDA switch.
    real_rename = installer._os.rename
    block_restore = {"on": True}

    def _rename_fail_restore(src, dst):
        if block_restore["on"] and Path(src).name.startswith(".audio-separator.bak-"):
            raise PermissionError("sharing violation")
        return real_rename(src, dst)

    def _fail_uv(argv, **kw):
        raise RuntimeError("uv aborted")

    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4080"})
    monkeypatch.setattr(installer, "_detect_venv_torch_accel", lambda uv, py, env: "cpu")
    monkeypatch.setattr(installer, "_run_streaming", _fail_uv)
    monkeypatch.setattr(installer._os, "rename", _rename_fail_restore)
    with pytest.raises(RuntimeError, match="uv aborted"):
        installer.install_managed_runner("audio-separator", accept_terms=True)

    # Journal and backup MUST remain, and callers MUST be blocked.
    assert installer._switch_journal_path("audio-separator").is_file()
    assert list(installer._venvs_dir().glob(".audio-separator.bak-*"))
    listed_blocked = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed_blocked["audio-separator"]["installed"] is False
    assert listed_blocked["audio-separator"]["partial"] is True
    assert listed_blocked["audio-separator"]["accelerator"] is None
    with pytest.raises(ProjectError):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        installer.uninstall_managed_runner("audio-separator")
    proj = _make_minimal_project(tmp_path)
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        stems_custom.run_custom_stem_runner(proj, "audio-separator")

    # Clear PermissionError -> retry restores CPU venv, receipt, and deletes journal.
    block_restore["on"] = False
    listed_ok = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed_ok["audio-separator"]["installed"] is True
    assert listed_ok["audio-separator"]["accelerator"] == "cpu"
    assert "CPU-SAFE" in sep_exe.read_text(encoding="utf-8")
    assert not installer._switch_journal_path("audio-separator").exists()

    # PID reuse: valid uncommitted journal with live pid == os.getpid() and old backup MUST recover first,
    # never overwrite the newly completed CUDA install afterward.
    tx_id = "ab" * 16
    old_bak = installer._venvs_dir() / f".audio-separator.bak-{os.getpid()}-{tx_id}"
    old_bin = installer._venv_bin_dir(old_bak)
    old_bin.mkdir(parents=True, exist_ok=True)
    installer._venv_python(old_bak).write_text("#!/bin/sh\n# OLD-CPU-PY\n", encoding="utf-8")
    installer._venv_entrypoint(old_bak, "audio-separator").write_text("#!/bin/sh\n# OLD-CPU-EXE\n", encoding="utf-8")
    installer.write_json(installer._switch_journal_path("audio-separator"), {
        "schema_version": 3,
        "venv_group": "audio-separator",
        "tx_id": tx_id,
        "pid": os.getpid(),
        "committed": False,
        "backup_name": old_bak.name,
        "receipts": [],
        "registry_mode": "none",
        "registry": None,
    })

    def _cuda_uv(argv, **kw):
        if len(argv) > 1 and argv[1] == "venv":
            t = Path(argv[-1])
            b = installer._venv_bin_dir(t)
            b.mkdir(parents=True, exist_ok=True)
            installer._venv_python(t).write_text("#!/bin/sh\n# NEW-CUDA-PY\n", encoding="utf-8")
            installer._venv_entrypoint(t, "audio-separator").write_text("#!/bin/sh\n# NEW-CUDA-EXE\n", encoding="utf-8")

    monkeypatch.setattr(installer, "_run_streaming", _cuda_uv)
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0+cu128"},
    })
    res = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert res["receipt"]["accelerator"] == "cuda"
    assert not installer._switch_journal_path("audio-separator").exists()
    listed_final = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed_final["audio-separator"]["installed"] is True
    assert listed_final["audio-separator"]["accelerator"] == "cuda"
    assert "NEW-CUDA-EXE" in sep_exe.read_text(encoding="utf-8")


def test_switch_journal_c3_rejects_foreign_malformed_and_backup_collision(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    vdir = installer._venvs_dir()
    evil_venv = vdir / "evil-group"
    evil_venv.mkdir(parents=True, exist_ok=True)
    (evil_venv / "keep.txt").write_text("keep", encoding="utf-8")
    evil_journal = vdir / ".evil-group.switch.json"
    installer.write_json(evil_journal, {"schema_version": 1, "venv_group": "evil-group", "backup_name": ".evil-group.bak-123"})

    destructive_calls: list[str] = []
    real_rt = installer._os.remove_tree
    real_ul = installer._os.unlink
    real_rn = installer._os.rename
    real_rp = installer._os.replace
    monkeypatch.setattr(installer._os, "remove_tree", lambda p: destructive_calls.append(f"rmtree:{p}"))
    monkeypatch.setattr(installer._os, "unlink", lambda p: destructive_calls.append(f"unlink:{p}"))
    monkeypatch.setattr(installer._os, "rename", lambda a, b: destructive_calls.append(f"rename:{a}->{b}"))
    monkeypatch.setattr(installer._os, "replace", lambda a, b: destructive_calls.append(f"replace:{a}->{b}"))

    # Foreign group journal produces ZERO destructive calls and leaves evil-group intact.
    statuses = installer.recover_interrupted_runner_switches()
    assert all(v == "none" for v in statuses.values())
    assert destructive_calls == []
    assert (evil_venv / "keep.txt").is_file() and evil_journal.is_file()

    # Malformed managed journals return "blocked" with ZERO destructive calls.
    tx = "cd" * 16
    pid = os.getpid()
    bad_docs = [
        {"schema_version": 3, "venv_group": "audio-separator", "tx_id": tx, "pid": pid, "backup_name": None, "receipts": [], "registry_mode": "none", "registry": None},  # missing committed
        {"schema_version": 3, "venv_group": "audio-separator", "tx_id": tx, "pid": pid, "committed": "false", "backup_name": None, "receipts": [], "registry_mode": "none", "registry": None},  # non-bool
        {"schema_version": 1, "venv_group": "audio-separator", "tx_id": tx, "pid": pid, "committed": False, "backup_name": None, "receipts": [], "registry_mode": "none", "registry": None},  # old schema v1
        {"schema_version": 2, "venv_group": "audio-separator", "tx_id": tx, "pid": pid, "committed": False, "backup_name": None, "receipts": [], "registry_mode": "none", "registry": None},  # old schema v2
        {"schema_version": 3, "venv_group": "audio-separator", "tx_id": tx, "pid": pid, "committed": False, "backup_name": f".audio-separator.bak-{pid + 1}-{tx}", "receipts": [], "registry_mode": "none", "registry": None},  # pid mismatch
        {"schema_version": 3, "venv_group": "audio-separator", "tx_id": tx, "pid": pid, "committed": False, "backup_name": None, "receipts": [{"runner_id": "audio-separator", "existed": True, "pre_name": f".audio-separator.json.pre-{pid}-{tx}.tmp", "pre_sha256": "bad"}], "registry_mode": "none", "registry": None},  # invalid sha
        {"schema_version": 3, "venv_group": "audio-separator", "tx_id": tx, "pid": pid, "committed": False, "backup_name": None, "receipts": [{"runner_id": "deformer-m", "existed": False, "pre_name": None, "pre_sha256": None}], "registry_mode": "insert", "registry": None},  # wrong runner_id
    ]
    sep_journal = installer._switch_journal_path("audio-separator")
    for doc in bad_docs:
        sep_journal.write_text(json.dumps(doc), encoding="utf-8")
        st = installer.recover_interrupted_runner_switches()
        assert st["audio-separator"] == "blocked", doc
        assert destructive_calls == [], doc
        with pytest.raises(ProjectError):
            installer.install_managed_runner("audio-separator", accept_terms=True)
        with pytest.raises(ProjectError):
            installer.uninstall_managed_runner("audio-separator")
    sep_journal.unlink()

    # Pre-existing backup directory collision must NOT be deleted.
    monkeypatch.setattr(installer._os, "remove_tree", real_rt)
    monkeypatch.setattr(installer._os, "unlink", real_ul)
    monkeypatch.setattr(installer._os, "rename", real_rn)
    monkeypatch.setattr(installer._os, "replace", real_rp)
    sep_venv = vdir / "audio-separator"
    sep_venv.mkdir(parents=True, exist_ok=True)
    fixed_bytes = b"\xef" * 16
    coll_bak = vdir / f".audio-separator.bak-{os.getpid()}-{fixed_bytes.hex()}"
    coll_bak.mkdir(parents=True, exist_ok=True)
    (coll_bak / "precious.txt").write_text("do-not-delete", encoding="utf-8")
    rmtree_calls: list[Path] = []
    monkeypatch.setattr(installer._os, "remove_tree", lambda p: rmtree_calls.append(Path(p)))
    monkeypatch.setattr(installer.os, "urandom", lambda n: fixed_bytes if n == 16 else os.urandom(n))
    with pytest.raises(ProjectError):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    assert rmtree_calls == []
    assert (coll_bak / "precious.txt").is_file()


def test_switch_journal_d1_persistent_enospc_registry_no_duplicate(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    stems_custom.upsert_runner({
        "id": "user-other", "name": "Other", "executable": "ffmpeg",
        "args": ["-i", "{input}", "{output_dir}/a.wav"],
        "sample_locked": "auto", "timeout_seconds": 300,
    })
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    real_inst_wj = installer.write_json
    real_cust_wj = stems_custom.write_json
    enospc = {"on": False}

    def _inst_wj(p, d):
        if enospc["on"] and Path(p) == installer._receipt_path("audio-separator"):
            raise OSError(errno.ENOSPC, "No space left on device")
        return real_inst_wj(p, d)

    def _cust_wj(p, d):
        if enospc["on"]:
            raise OSError(errno.ENOSPC, "No space left on device")
        return real_cust_wj(p, d)

    def _inst_wj_trigger(p, d):
        if Path(p) == installer._receipt_path("audio-separator") and not enospc["triggered"]:
            enospc["triggered"] = True
            enospc["on"] = True
            raise OSError(errno.ENOSPC, "No space left on device")
        return _inst_wj(p, d)

    enospc["triggered"] = False
    monkeypatch.setattr(installer, "write_json", _inst_wj_trigger)
    monkeypatch.setattr(stems_custom, "write_json", _cust_wj)
    with pytest.raises(OSError):
        installer.install_managed_runner("audio-separator", accept_terms=True)

    # Journal stays uncommitted while ENOSPC persists; retry MUST stay blocked (no managed-audio-separator).
    assert installer._switch_journal_path("audio-separator").is_file()
    with pytest.raises(ProjectError):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    assert all(r["id"] != "managed-audio-separator" for r in stems_custom.load_runners())

    # Clear ENOSPC -> retry rolls back orphan registration, preserves user-other, installs under audio-separator.
    enospc["on"] = False
    monkeypatch.setattr(installer, "write_json", real_inst_wj)
    monkeypatch.setattr(stems_custom, "write_json", real_cust_wj)
    res = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert res["runner"]["id"] == "audio-separator"
    ids = sorted(r["id"] for r in stems_custom.load_runners())
    assert ids == ["audio-separator", "user-other"]
    assert not installer._switch_journal_path("audio-separator").exists()


def test_parse_torch_accel_d2_strict_local_tag(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    for bad in ("2.0+cu128test", "2.0+cu128.post1", "2.0+cu128+extra", "+cu128", "", "   ", None):
        assert installer._parse_torch_accel(bad) is None, bad
    assert installer._parse_torch_accel("2.11.0+cu128") == "cuda:cu128"
    assert installer._parse_torch_accel("2.11.0+CU128") == "cuda:cu128"
    assert installer._parse_torch_accel("2.0.0+cu121") == "cuda:cu121"
    assert installer._parse_torch_accel("2.0.0+cu1280") == "cuda:cu1280"
    assert installer._parse_torch_accel("2.11.0+cpu") == "cpu"
    assert installer._parse_torch_accel("2.11.0") == "cpu"

    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4080"})
    for bad_ver in ("2.0+cu128test", "2.0+cu128.post1", "2.0+cu128+extra", "+cu128", "2.0+cu121", "2.0+cu1280", "2.0+cpu"):
        monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env, v=bad_ver: {
            "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": v},
        })
        with pytest.raises(ProjectError, match="CUDA"):
            installer.install_managed_runner("audio-separator", accept_terms=True)
        assert not installer._receipt_path("audio-separator").exists()

    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    for bad_cpu_ver in ("2.0+cu128test", "2.11.0+cu128"):
        monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env, v=bad_cpu_ver: {
            "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": v},
        })
        with pytest.raises(ProjectError, match="CUDA"):
            installer.install_managed_runner("audio-separator", accept_terms=True)
        assert not installer._receipt_path("audio-separator").exists()


def test_switch_journal_e1_unlink_false_stays_blocked(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    real_unlink = installer._os.unlink

    # Fresh install killed right after primary receipt write; Windows unlink returning False MUST keep journal blocked.
    proc = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cpu', 'cuda_tag': None, 'gpu_name': None}\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc.returncode == 77, proc.stderr
    rec_p = installer._receipt_path("audio-separator")
    jp = installer._switch_journal_path("audio-separator")
    blocked_target = {"path": rec_p}

    def _unlink_false_on_target(p, **kw):
        if Path(p) == blocked_target["path"]:
            return False
        return real_unlink(p, **kw)

    monkeypatch.setattr(installer._os, "unlink", _unlink_false_on_target)
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert jp.is_file() and rec_p.is_file()
    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["audio-separator"]["installed"] is False
    assert listed["audio-separator"]["partial"] is True

    # Also test False return on journal unlink during uncommitted rollback.
    blocked_target["path"] = jp
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert jp.is_file()
    assert not rec_p.exists()

    # Clear False return -> 1st retry recovers, 2nd retry is "none" and stays consistent.
    blocked_target["path"] = None
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert not jp.exists() and not rec_p.exists() and stems_custom.load_runners() == []
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"

    # Committed=True: False return on pre_p and journal_p MUST stay blocked until cleared.
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    installer.install_managed_runner("audio-separator", accept_terms=True)
    proc_c = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._switch_journal_path('audio-separator') and d.get('committed') is True:\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_c.returncode == 77, proc_c.stderr
    pre_p = next(installer._receipts_dir().glob(".audio-separator.json.pre-*.tmp"))
    blocked_target["path"] = pre_p
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert pre_p.is_file() and jp.is_file()
    blocked_target["path"] = jp
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert jp.is_file()
    blocked_target["path"] = None
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"
    assert not jp.exists() and not pre_p.exists()
    assert installer._read_receipt("audio-separator")["accelerator"] == "cuda"


def test_switch_journal_e2_lock_error_fails_closed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    cpu_sep = installer.install_managed_runner("audio-separator", accept_terms=True)
    sep_exe = Path(cpu_sep["receipt"]["executable"])
    sep_exe.write_text("#!/bin/sh\n# CPU-LOCK\n", encoding="utf-8")

    proc = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc.returncode == 77, proc.stderr

    real_lock = installer.file_lock
    monkeypatch.setattr(installer, "file_lock", lambda p: (_ for _ in ()).throw(PermissionError("lock denied")))
    resolve_called = {"hit": False}
    monkeypatch.setattr(stems_custom, "resolve_executable", lambda exe: resolve_called.__setitem__("hit", True))

    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["audio-separator"]["installed"] is False
    assert listed["audio-separator"]["partial"] is True
    assert listed["audio-separator"]["accelerator"] is None
    proj = _make_minimal_project(tmp_path)
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        stems_custom.run_custom_stem_runner(proj, "audio-separator")
    assert resolve_called["hit"] is False

    # Clear lock error -> normal CPU recovery succeeds.
    monkeypatch.setattr(installer, "file_lock", real_lock)
    listed_ok = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed_ok["audio-separator"]["installed"] is True
    assert listed_ok["audio-separator"]["accelerator"] == "cpu"
    assert "CPU-LOCK" in sep_exe.read_text(encoding="utf-8")


def test_switch_journal_e3_strict_keys_ownership_and_committed_sha(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    installer.install_managed_runner("audio-separator", accept_terms=True)
    old_exe = tmp_path / "old-sep" / "audio-separator"
    old_exe.parent.mkdir(parents=True, exist_ok=True)
    old_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    rec = installer._read_receipt("audio-separator")
    rec["executable"] = str(old_exe)
    installer.write_json(installer._receipt_path("audio-separator"), rec)
    edited = dict(stems_custom.get_runner("audio-separator"))
    edited["name"] = "my-preset"
    edited["executable"] = str(old_exe)
    stems_custom.upsert_runner(edited)

    proc = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc.returncode == 77, proc.stderr
    jp = installer._switch_journal_path("audio-separator")
    orig_doc = json.loads(jp.read_text(encoding="utf-8"))
    assert orig_doc["registry"]["previous"] is not None

    # 1. Missing registry.previous key MUST be blocked with zero mutation.
    doc_no_prev = json.loads(json.dumps(orig_doc))
    del doc_no_prev["registry"]["previous"]
    jp.write_text(json.dumps(doc_no_prev), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert stems_custom.get_runner("audio-separator")["name"] == "my-preset"
    assert jp.is_file()

    # 2. Missing backup_name key MUST be blocked with zero mutation.
    doc_no_bak = json.loads(json.dumps(orig_doc))
    del doc_no_bak["backup_name"]
    jp.write_text(json.dumps(doc_no_bak), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert list(installer._venvs_dir().glob(".audio-separator.bak-*"))
    assert jp.is_file()

    # 3. Unrelated manual runner in registry.expected MUST be blocked with zero mutation.
    manual_entry = {
        "id": "audio-separator", "name": "Manual", "executable": "/usr/local/bin/manual-sep",
        "args": ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
        "sample_locked": "auto", "terms_url": installer._spec("audio-separator")["terms_url"],
        "commercial_cleared": False, "timeout_seconds": int(installer._spec("audio-separator").get("default_timeout_seconds", stems_custom.DEFAULT_TIMEOUT)),
    }
    doc_bad_owner = json.loads(json.dumps(orig_doc))
    doc_bad_owner["registry_mode"] = "insert"
    doc_bad_owner["registry"] = {"expected": manual_entry, "previous": None}
    jp.write_text(json.dumps(doc_bad_owner), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert stems_custom.get_runner("audio-separator")["name"] == "my-preset"
    assert jp.is_file()

    # 4. Under committed=True, corrupted pre_p MUST NOT be deleted.
    pre_p = next(installer._receipts_dir().glob(".audio-separator.json.pre-*.tmp"))
    orig_pre_bytes = pre_p.read_bytes()
    pre_p.write_bytes(b"corrupted-pre-backup")
    doc_committed = json.loads(json.dumps(orig_doc))
    doc_committed["committed"] = True
    doc_committed["registry_mode"] = "none"
    doc_committed["registry"] = None
    jp.write_text(json.dumps(doc_committed), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert pre_p.is_file() and pre_p.read_bytes() == b"corrupted-pre-backup"
    assert jp.is_file()

    # Restore valid pre_p + orig_doc -> full recovery succeeds.
    pre_p.write_bytes(orig_pre_bytes)
    jp.write_text(json.dumps(orig_doc), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert stems_custom.get_runner("audio-separator")["executable"] == str(old_exe)
    assert not jp.exists()


def test_switch_journal_f1_post_commit_cleanup_failure_reports_pending(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    installer.install_managed_runner("audio-separator", accept_terms=True)

    real_rt = installer._os.remove_tree
    block = {"on": True}

    def _fail_bak_cleanup(p):
        if block["on"] and Path(p).name.startswith(".audio-separator.bak-"):
            raise PermissionError("folder held")
        return real_rt(p)

    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4080"})
    monkeypatch.setattr(installer, "_detect_venv_torch_accel", lambda uv, py, env: "cpu")
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0+cu128"},
    })
    monkeypatch.setattr(installer._os, "remove_tree", _fail_bak_cleanup)

    with pytest.raises(ProjectError, match="정리가 끝나지 않았어요|cleaning up"):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    jp = installer._switch_journal_path("audio-separator")
    assert jp.is_file() and json.loads(jp.read_text(encoding="utf-8"))["committed"] is True
    assert installer._read_receipt("audio-separator")["accelerator"] == "cuda"

    block["on"] = False
    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["audio-separator"]["installed"] is True
    assert listed["audio-separator"]["accelerator"] == "cuda"
    assert not jp.exists()


def test_switch_journal_f2_manual_same_id_allowed_managed_blocked(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    manual_dir = tmp_path / "manual-bin"
    manual_dir.mkdir(parents=True, exist_ok=True)
    manual_exe = manual_dir / "my-manual-sep"
    manual_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    manual_exe.chmod(0o755)
    stems_custom.upsert_runner({
        "id": "audio-separator", "name": "Manual Sep", "executable": str(manual_exe),
        "args": ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
        "sample_locked": "auto", "timeout_seconds": 300,
    })

    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    res = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert res["runner"]["id"] == "managed-audio-separator"

    # Put a bare-command runner pointing into _venvs/audio-separator via PATH.
    venv_bin = installer._venv_bin_dir(installer._venvs_dir() / "audio-separator")
    managed_exe = Path(res["receipt"]["executable"])
    managed_exe.chmod(0o755)
    stems_custom.upsert_runner({
        "id": "bare-managed", "name": "Bare Managed", "executable": "audio-separator",
        "args": ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
        "sample_locked": "auto", "timeout_seconds": 300,
    })
    stems_custom.upsert_runner({
        "id": "bare-manual", "name": "Bare Manual", "executable": "my-manual-sep",
        "args": ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
        "sample_locked": "auto", "timeout_seconds": 300,
    })
    blocked = {"audio-separator": "blocked"}

    # Manual same-ID (abs + bare PATH outside _venvs/) are allowed past switch block check.
    installer.assert_runner_not_blocked_by_switch(blocked, "audio-separator", executable=str(manual_exe))
    installer.assert_runner_not_blocked_by_switch(blocked, "bare-manual", executable="my-manual-sep", resolved_executable=str(manual_exe))

    # Managed ID and bare command resolving into _venvs/audio-separator are blocked.
    with pytest.raises(ProjectError):
        installer.assert_runner_not_blocked_by_switch(blocked, "managed-audio-separator", executable=str(managed_exe))
    with pytest.raises(ProjectError):
        installer.assert_runner_not_blocked_by_switch(blocked, "bare-managed", executable="audio-separator", resolved_executable=str(managed_exe))

    # Also verify through run_custom_stem_runner with malformed journal (real blocked state).
    installer._switch_journal_path("audio-separator").write_text("{bad", encoding="utf-8")
    monkeypatch.setenv("PATH", f"{venv_bin}{os.pathsep}{manual_dir}{os.pathsep}{os.environ.get('PATH', '')}")
    proj = _make_minimal_project(tmp_path)
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        stems_custom.run_custom_stem_runner(proj, "managed-audio-separator")
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        stems_custom.run_custom_stem_runner(proj, "bare-managed")
    # Manual same-ID reaches resolve_executable (past the switch-block gate).
    hit = {"exe": None}
    monkeypatch.setattr(stems_custom, "resolve_executable", lambda e: (_ for _ in ()).throw(RuntimeError(f"reached:{e}")))
    with pytest.raises(RuntimeError, match="reached:") as exc_info:
        stems_custom.run_custom_stem_runner(proj, "audio-separator")
    hit["exe"] = str(exc_info.value)
    assert str(manual_exe) in hit["exe"]


def test_switch_journal_f3_overflow_timeout_isolated_and_rejected(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    for bad_t in (1e400, float("nan"), 300.5, 10**400):
        with pytest.raises(ProjectError):
            stems_custom.validate_runner({
                "id": "t-bad", "name": "Bad", "executable": "ffmpeg",
                "args": ["-i", "{input}", "{output_dir}/a.wav"],
                "timeout_seconds": bad_t,
            })

    vdir = installer._venvs_dir()
    vdir.mkdir(parents=True, exist_ok=True)
    tx = "12" * 16
    pid = os.getpid()
    bad_json = (
        '{"schema_version":3,"venv_group":"audio-separator","tx_id":"' + tx + '",'
        f'"pid":{pid},"committed":false,"backup_name":null,'
        '"receipts":[{"runner_id":"audio-separator","existed":false,"pre_name":null,"pre_sha256":null}],'
        '"registry_mode":"insert",'
        '"registry":{"expected":{"id":"audio-separator","name":"X","executable":"/tmp/x",'
        '"args":["{input}","{output_dir}"],"sample_locked":"auto","terms_url":null,'
        '"commercial_cleared":false,"timeout_seconds":1e400},"previous":null}}'
    )
    installer._switch_journal_path("audio-separator").write_text(bad_json, encoding="utf-8")
    listed = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed["audio-separator"]["installed"] is False
    assert listed["audio-separator"]["partial"] is True
    assert "demucs-cli" in listed


def test_switch_journal_g1_lstat_permission_error_fails_closed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Direct _os.probe_path classification check (no symlink privilege required).
    plain_file = tmp_path / "f.txt"
    plain_file.write_text("ok", encoding="utf-8")
    plain_dir = tmp_path / "d"
    plain_dir.mkdir()
    assert installer._os.probe_path(tmp_path / "does-not-exist") == "missing"
    assert installer._os.probe_path(plain_file) == "file"
    assert installer._os.probe_path(plain_dir) == "dir"

    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    real_lstat = os.lstat
    real_stat = os.stat
    deny: dict[str, Path | None] = {"path": None}

    def _lstat(p, *a, **kw):
        if deny["path"] is not None and isinstance(p, (str, os.PathLike)) and Path(p) == deny["path"]:
            raise PermissionError(errno.EACCES, "denied", str(p))
        return real_lstat(p, *a, **kw)

    def _stat(p, *a, **kw):
        if deny["path"] is not None and isinstance(p, (str, os.PathLike)) and Path(p) == deny["path"]:
            raise PermissionError(errno.EACCES, "denied", str(p))
        return real_stat(p, *a, **kw)

    monkeypatch.setattr(installer._os.os, "lstat", _lstat)
    monkeypatch.setattr(os, "stat", _stat)
    assert installer._os.probe_path(plain_file) == "file"
    deny["path"] = plain_file
    assert installer._os.probe_path(plain_file) == "error"
    deny["path"] = None

    # (b) Newly created receipt (existed=False) denied during rollback MUST stay blocked.
    proc_b = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cpu', 'cuda_tag': None, 'gpu_name': None}\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_b.returncode == 77, proc_b.stderr
    rec_p = installer._receipt_path("audio-separator")
    jp = installer._switch_journal_path("audio-separator")
    deny["path"] = rec_p
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert jp.is_file() and stat.S_ISREG(real_stat(rec_p).st_mode)
    deny["path"] = None
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert not jp.exists() and not rec_p.exists() and stems_custom.load_runners() == []
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"

    # Setup CPU audio-separator for (a) journal denied and (c) backup folder denied.
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    cpu_sep = installer.install_managed_runner("audio-separator", accept_terms=True)
    sep_exe = Path(cpu_sep["receipt"]["executable"])
    sep_exe.write_text("#!/bin/sh\n# CPU-G1\n", encoding="utf-8")

    # (a) journal_p denied: MUST NOT report none/installed CUDA or allow execution.
    proc_a = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_a.returncode == 77, proc_a.stderr
    resolve_hit = {"called": False}
    monkeypatch.setattr(stems_custom, "resolve_executable", lambda e: resolve_hit.__setitem__("called", True))
    proj = _make_minimal_project(tmp_path)
    deny["path"] = jp
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    listed_a = {r["id"]: r for r in installer.list_managed_runners()}
    assert listed_a["audio-separator"]["installed"] is False
    assert listed_a["audio-separator"]["partial"] is True
    assert listed_a["audio-separator"]["accelerator"] is None
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        stems_custom.run_custom_stem_runner(proj, "audio-separator")
    assert resolve_hit["called"] is False
    deny["path"] = None
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"
    assert "CPU-G1" in sep_exe.read_text(encoding="utf-8")

    # (c) bak folder denied: MUST NOT delete journal or claim recovered.
    proc_c = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_c.returncode == 77, proc_c.stderr
    bak_p = next(installer._venvs_dir().glob(".audio-separator.bak-*"))
    deny["path"] = bak_p
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert jp.is_file() and stat.S_ISDIR(real_stat(bak_p).st_mode)
    deny["path"] = None
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"
    assert "CPU-G1" in sep_exe.read_text(encoding="utf-8")
    assert not jp.exists()


def test_switch_journal_g2_rejects_impossible_registry_transitions(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)

    # Fresh install with existed=False and registry=None MUST be blocked with zero mutation.
    proc_fresh = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cpu', 'cuda_tag': None, 'gpu_name': None}\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_fresh.returncode == 77, proc_fresh.stderr
    jp = installer._switch_journal_path("audio-separator")
    rec_p = installer._receipt_path("audio-separator")
    fresh_doc = json.loads(jp.read_text(encoding="utf-8"))
    fresh_no_reg = json.loads(json.dumps(fresh_doc))
    fresh_no_reg["registry"] = None
    jp.write_text(json.dumps(fresh_no_reg), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert jp.is_file() and rec_p.is_file()
    assert len(stems_custom.load_runners()) == 1
    jp.write_text(json.dumps(fresh_doc), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert stems_custom.load_runners() == []

    # Path-migration journal with user-edited name and args.
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    installer.install_managed_runner("audio-separator", accept_terms=True)
    old_exe = tmp_path / "old-sep" / "audio-separator"
    old_exe.parent.mkdir(parents=True, exist_ok=True)
    old_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    rec = installer._read_receipt("audio-separator")
    rec["executable"] = str(old_exe)
    installer.write_json(rec_p, rec)
    edited = dict(stems_custom.get_runner("audio-separator"))
    edited["name"] = "my-preset"
    edited["args"] = ["--my-option", "--output_dir", "{output_dir}", "{input}"]
    edited["executable"] = str(old_exe)
    stems_custom.upsert_runner(edited)

    proc_mig = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_mig.returncode == 77, proc_mig.stderr
    mig_doc = json.loads(jp.read_text(encoding="utf-8"))

    # (a) registry.previous set to explicit None MUST be blocked (never deletes existing entry).
    doc_null_prev = json.loads(json.dumps(mig_doc))
    doc_null_prev["registry"]["previous"] = None
    jp.write_text(json.dumps(doc_null_prev), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert stems_custom.get_runner("audio-separator")["name"] == "my-preset"
    assert stems_custom.get_runner("audio-separator")["args"] == ["--my-option", "--output_dir", "{output_dir}", "{input}"]

    # (b) registry.previous.args tampered to --stale-option MUST be blocked (never overwrites with stale args).
    doc_stale_args = json.loads(json.dumps(mig_doc))
    doc_stale_args["registry"]["previous"]["args"] = ["--stale-option", "{output_dir}", "{input}"]
    jp.write_text(json.dumps(doc_stale_args), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert stems_custom.get_runner("audio-separator")["args"] == ["--my-option", "--output_dir", "{output_dir}", "{input}"]

    # Original valid journal recovers cleanly twice and preserves user edits.
    jp.write_text(json.dumps(mig_doc), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"
    restored = stems_custom.get_runner("audio-separator")
    assert restored["name"] == "my-preset"
    assert restored["args"] == ["--my-option", "--output_dir", "{output_dir}", "{input}"]
    assert restored["executable"] == str(old_exe)


def test_switch_journal_g3_foreign_receipt_does_not_corrupt_other_runner(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    demucs = installer.install_managed_runner("demucs-cli", accept_terms=True, accept_noncommercial=True)
    demucs_exe = demucs["receipt"]["executable"]
    # Copy demucs-cli receipt into audio-separator's receipt slot.
    sep_rec_p = installer._receipt_path("audio-separator")
    sep_rec_p.write_bytes(installer._receipt_path("demucs-cli").read_bytes())

    proc = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cpu', 'cuda_tag': None, 'gpu_name': None}\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc.returncode == 77, proc.stderr
    assert stems_custom.get_runner("demucs-cli")["executable"] == demucs_exe
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"
    assert stems_custom.get_runner("demucs-cli")["executable"] == demucs_exe
    assert all(r["id"] != "audio-separator" for r in stems_custom.load_runners())

    res = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert res["runner"]["id"] == "audio-separator"
    assert stems_custom.get_runner("demucs-cli")["executable"] == demucs_exe


def test_switch_journal_h1_single_which_resolution_prevents_toctou(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    res = installer.install_managed_runner("audio-separator", accept_terms=True)
    managed_exe = Path(res["receipt"]["executable"])
    managed_exe.chmod(0o755)
    venv_bin = installer._venv_bin_dir(installer._venvs_dir() / "audio-separator")

    ext_dir = tmp_path / "ext-bin"
    ext_dir.mkdir(parents=True, exist_ok=True)
    ext_exe = ext_dir / managed_exe.name
    ext_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    ext_exe.chmod(0o755)
    stems_custom.upsert_runner({
        "id": "bare-cmd", "name": "Bare Cmd", "executable": "audio-separator",
        "args": ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
        "sample_locked": "auto", "timeout_seconds": 300,
    })
    installer._switch_journal_path("audio-separator").write_text("{bad", encoding="utf-8")
    monkeypatch.setenv("PATH", f"{ext_dir}{os.pathsep}{venv_bin}{os.pathsep}{os.environ.get('PATH', '')}")

    real_which = stems_custom.shutil.which
    calls: list[str] = []

    def _toctou_which(name, *a, **kw):
        calls.append(name)
        found = real_which(name, *a, **kw)
        if len(calls) == 1 and ext_exe.exists():
            ext_exe.rename(ext_dir / (managed_exe.name + ".moved"))
        return found

    seen: dict[str, Path] = {}

    def _capture_prep(exe, *a, **kw):
        seen["exe"] = Path(exe)
        raise RuntimeError(f"prep:{exe}")

    monkeypatch.setattr(stems_custom.shutil, "which", _toctou_which)
    monkeypatch.setattr(stems_custom, "_prepare_runner_argv_and_env", _capture_prep)
    proj = _make_minimal_project(tmp_path)
    with pytest.raises(RuntimeError, match="prep:"):
        stems_custom.run_custom_stem_runner(proj, "bare-cmd")
    assert len(calls) == 1
    assert os.path.normcase(str(seen["exe"])) == os.path.normcase(str(ext_exe.resolve(strict=False)))

    # Now with ext_exe moved away, the single lookup resolves inside _venvs/audio-separator and is blocked.
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        stems_custom.run_custom_stem_runner(proj, "bare-cmd")


def test_switch_journal_h2_symlinked_receipt_does_not_block_unrelated_manual_runner(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    installer.install_managed_runner("audio-separator", accept_terms=True)
    rec_p = installer._receipt_path("audio-separator")
    real_is_link = installer._os.is_link
    real_probe = installer._os.probe_path
    monkeypatch.setattr(installer._os, "is_link", lambda p: True if Path(p) == rec_p else real_is_link(p))
    monkeypatch.setattr(installer._os, "probe_path", lambda p: "link" if Path(p) == rec_p else real_probe(p))
    installer._switch_journal_path("audio-separator").write_text("{bad", encoding="utf-8")

    ext_exe = tmp_path / "manual-bin" / "other-sep"
    ext_exe.parent.mkdir(parents=True, exist_ok=True)
    ext_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    ext_exe.chmod(0o755)
    stems_custom.upsert_runner({
        "id": "manual-elsewhere", "name": "Other", "executable": str(ext_exe),
        "args": ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
        "sample_locked": "auto", "timeout_seconds": 300,
    })
    proj = _make_minimal_project(tmp_path)
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        stems_custom.run_custom_stem_runner(proj, "audio-separator")

    monkeypatch.setattr(stems_custom, "resolve_executable", lambda e: (_ for _ in ()).throw(RuntimeError(f"reached:{e}")))
    with pytest.raises(RuntimeError, match="reached:") as exc_info:
        stems_custom.run_custom_stem_runner(proj, "manual-elsewhere")
    assert str(ext_exe) in str(exc_info.value)


def test_probe_path_classifies_symlink_and_windows_junction(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from types import SimpleNamespace

    target = tmp_path / "junction-dir"
    target.mkdir()
    real_lstat = installer._os.os.lstat
    fake_junction = SimpleNamespace(st_mode=stat.S_IFDIR | 0o755, st_file_attributes=0x410, st_reparse_tag=0xA0000003)
    monkeypatch.setattr(
        installer._os.os,
        "lstat",
        lambda p, *a, **kw: fake_junction if isinstance(p, (str, os.PathLike)) and Path(p) == target else real_lstat(p, *a, **kw),
    )
    assert installer._os.probe_path(target) == "link"


def test_probe_path_real_symlink(tmp_path: Path) -> None:
    from oshelp import symlink as make_symlink

    plain = tmp_path / "plain.txt"
    plain.write_text("ok", encoding="utf-8")
    link_p = tmp_path / "real.link"
    make_symlink(link_p, plain)
    assert installer._os.probe_path(link_p) == "link"


def test_switch_journal_h2_real_symlinked_receipt(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from oshelp import symlink as make_symlink

    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    installer.install_managed_runner("audio-separator", accept_terms=True)
    dummy = tmp_path / "dummy.json"
    dummy.write_text("{}", encoding="utf-8")
    rec_p = installer._receipt_path("audio-separator")
    rec_p.unlink()
    make_symlink(rec_p, dummy)
    installer._switch_journal_path("audio-separator").write_text("{bad", encoding="utf-8")

    ext_exe = tmp_path / "manual-bin" / "other-sep"
    ext_exe.parent.mkdir(parents=True, exist_ok=True)
    ext_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    ext_exe.chmod(0o755)
    stems_custom.upsert_runner({
        "id": "manual-elsewhere", "name": "Other", "executable": str(ext_exe),
        "args": ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
        "sample_locked": "auto", "timeout_seconds": 300,
    })
    proj = _make_minimal_project(tmp_path)
    with pytest.raises(ProjectError, match="복구가 끝나지 않았어요"):
        stems_custom.run_custom_stem_runner(proj, "audio-separator")
    monkeypatch.setattr(stems_custom, "resolve_executable", lambda e: (_ for _ in ()).throw(RuntimeError(f"reached:{e}")))
    with pytest.raises(RuntimeError, match="reached:") as exc_info:
        stems_custom.run_custom_stem_runner(proj, "manual-elsewhere")
    assert str(ext_exe) in str(exc_info.value)


def test_switch_journal_i1_registry_lstat_error_preserves_manual_and_blocks_rollback(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    stems_custom.upsert_runner({
        "id": "my-other", "name": "Other", "executable": "ffmpeg",
        "args": ["-i", "{input}", "{output_dir}/a.wav"],
        "sample_locked": "auto", "timeout_seconds": 300,
    })
    reg_p = stems_custom.runners_path()
    real_lstat = os.lstat
    real_stat = os.stat
    deny = {"on": False}

    def _lstat(p, *a, **kw):
        if deny["on"] and isinstance(p, (str, os.PathLike)) and Path(p) == reg_p:
            raise PermissionError(errno.EACCES, "denied", str(p))
        return real_lstat(p, *a, **kw)

    def _stat(p, *a, **kw):
        if deny["on"] and isinstance(p, (str, os.PathLike)) and Path(p) == reg_p:
            raise PermissionError(errno.EACCES, "denied", str(p))
        return real_stat(p, *a, **kw)

    monkeypatch.setattr(installer._os.os, "lstat", _lstat)
    monkeypatch.setattr(os, "stat", _stat)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })

    # Installing while stem_runners.json stat/lstat fails MUST raise and preserve my-other.
    deny["on"] = True
    with pytest.raises(ProjectError):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    deny["on"] = False
    assert [r["id"] for r in stems_custom.load_runners()] == ["my-other"]

    # Fresh install killed after primary receipt write; rollback under stat/lstat error MUST stay blocked.
    proc = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cpu', 'cuda_tag': None, 'gpu_name': None}\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc.returncode == 77, proc.stderr
    jp = installer._switch_journal_path("audio-separator")
    deny["on"] = True
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert jp.is_file()
    deny["on"] = False
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"
    assert [r["id"] for r in stems_custom.load_runners()] == ["my-other"]

    res = installer.install_managed_runner("audio-separator", accept_terms=True)
    assert res["runner"]["id"] == "audio-separator"
    assert sorted(r["id"] for r in stems_custom.load_runners()) == ["audio-separator", "my-other"]


def test_switch_journal_i2_venv_lstat_error_never_runs_uv_clear_without_backup(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    cpu_sep = installer.install_managed_runner("audio-separator", accept_terms=True)
    sep_exe = Path(cpu_sep["receipt"]["executable"])
    sep_exe.write_text("#!/bin/sh\n# CPU-I2\n", encoding="utf-8")
    venv_dir = installer._venvs_dir() / "audio-separator"

    real_lstat = os.lstat
    real_stat = os.stat
    deny = {"on": False}
    uv_calls: list[list[str]] = []

    def _lstat(p, *a, **kw):
        if deny["on"] and isinstance(p, (str, os.PathLike)) and Path(p) == venv_dir:
            raise PermissionError(errno.EACCES, "denied", str(p))
        return real_lstat(p, *a, **kw)

    def _stat(p, *a, **kw):
        if deny["on"] and isinstance(p, (str, os.PathLike)) and Path(p) == venv_dir:
            raise PermissionError(errno.EACCES, "denied", str(p))
        return real_stat(p, *a, **kw)

    def _flip_on_log(msg: str) -> None:
        if "audio-separator" in msg and "가상환경" in msg:
            deny["on"] = True

    monkeypatch.setattr(installer._os.os, "lstat", _lstat)
    monkeypatch.setattr(os, "stat", _stat)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4080"})
    monkeypatch.setattr(installer, "_detect_venv_torch_accel", lambda uv, py, env: "cpu")
    monkeypatch.setattr(installer, "_run_streaming", lambda argv, **kw: uv_calls.append(list(argv)))

    with pytest.raises(ProjectError):
        installer.install_managed_runner("audio-separator", accept_terms=True, log=_flip_on_log)
    deny["on"] = False
    assert uv_calls == []
    assert "CPU-I2" in sep_exe.read_text(encoding="utf-8")


def test_switch_journal_i3_path_migration_corruption_and_valid_reregister(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    installer.install_managed_runner("audio-separator", accept_terms=True)

    # Keep DEFAULT name and args; change ONLY executable to old_exe.
    old_exe = tmp_path / "old-sep" / "audio-separator"
    old_exe.parent.mkdir(parents=True, exist_ok=True)
    old_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    rec_p = installer._receipt_path("audio-separator")
    rec = installer._read_receipt("audio-separator")
    rec["executable"] = str(old_exe)
    installer.write_json(rec_p, rec)
    cur = dict(stems_custom.get_runner("audio-separator"))
    cur["executable"] = str(old_exe)
    stems_custom.upsert_runner(cur)

    proc = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc.returncode == 77, proc.stderr
    jp = installer._switch_journal_path("audio-separator")
    orig_doc = json.loads(jp.read_text(encoding="utf-8"))
    assert orig_doc["schema_version"] == 3
    assert orig_doc["registry_mode"] == "update"
    assert orig_doc["registry"]["previous"] is not None

    # (a) registry.previous set to None while keeping update mode MUST be blocked.
    bad_a = json.loads(json.dumps(orig_doc))
    bad_a["registry"]["previous"] = None
    jp.write_text(json.dumps(bad_a), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert len(stems_custom.load_runners()) == 1

    # (b) registry set to None under BOTH update and none modes MUST be blocked.
    bad_b1 = json.loads(json.dumps(orig_doc))
    bad_b1["registry"] = None
    jp.write_text(json.dumps(bad_b1), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    bad_b2 = json.loads(json.dumps(orig_doc))
    bad_b2["registry_mode"] = "none"
    bad_b2["registry"] = None
    jp.write_text(json.dumps(bad_b2), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "blocked"
    assert len(stems_custom.load_runners()) == 1 and jp.is_file()

    # Valid original journal recovers cleanly twice and restores old_exe.
    jp.write_text(json.dumps(orig_doc), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"
    assert stems_custom.get_runner("audio-separator")["executable"] == str(old_exe)

    # (c) Prior receipt exists (old_exe), user deleted registry entry -> re-register uses mode="insert".
    stems_custom.remove_runner("audio-separator")
    proc_c = _run_killpoint_child(
        tmp_path,
        "inst.runner_accelerator_info = lambda: {'accelerator': 'cuda', 'cuda_tag': 'cu128', 'gpu_name': 'RTX 4080'}\n"
        "inst._detect_venv_torch_accel = lambda uv, py, env: 'cpu'\n"
        "inst._resolved_versions = lambda uv, py, env: {'uv_version': '0.12.1', 'python_version': '3.12.13', 'packages': {'torch': '2.11.0+cu128'}}\n"
        "real_wj = inst.write_json\n"
        "def _wj(p, d):\n"
        "    real_wj(p, d)\n"
        "    if pathlib.Path(p) == inst._receipt_path('audio-separator'):\n"
        "        os._exit(77)\n"
        "inst.write_json = _wj\n"
        "inst.install_managed_runner('audio-separator', accept_terms=True)\n",
    )
    assert proc_c.returncode == 77, proc_c.stderr
    ins_doc = json.loads(jp.read_text(encoding="utf-8"))
    assert ins_doc["registry_mode"] == "insert" and ins_doc["registry"]["previous"] is None
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "recovered"
    assert installer.recover_interrupted_runner_switches()["audio-separator"] == "none"
    assert stems_custom.load_runners() == []
    assert installer._read_receipt("audio-separator")["executable"] == str(old_exe)


def test_switch_journal_j1_receipt_probe_error_aborts_install_and_rolls_back_sibling(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_pypi_env(tmp_path, monkeypatch)
    monkeypatch.setattr(installer.urllib.request, "urlopen", lambda *a, **kw: (_ for _ in ()).throw(AssertionError("unexpected network request")))
    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0"},
    })
    installer.install_managed_runner("audio-separator", accept_terms=True)
    sep_rec_p = installer._receipt_path("audio-separator")

    real_lstat = os.lstat
    real_stat = os.stat
    deny: dict[str, Path | None] = {"path": sep_rec_p}

    def _lstat(p, *a, **kw):
        if deny["path"] is not None and isinstance(p, (str, os.PathLike)) and Path(p) == deny["path"]:
            raise PermissionError(errno.EACCES, "denied", str(p))
        return real_lstat(p, *a, **kw)

    def _stat(p, *a, **kw):
        if deny["path"] is not None and isinstance(p, (str, os.PathLike)) and Path(p) == deny["path"]:
            raise PermissionError(errno.EACCES, "denied", str(p))
        return real_stat(p, *a, **kw)

    monkeypatch.setattr(installer._os.os, "lstat", _lstat)
    monkeypatch.setattr(os, "stat", _stat)
    # (a) Primary receipt probe error MUST abort instead of adding managed-audio-separator.
    with pytest.raises(ProjectError):
        installer.install_managed_runner("audio-separator", accept_terms=True)
    deny["path"] = None
    assert [r["id"] for r in stems_custom.load_runners()] == ["audio-separator"]

    # (b) Shared CPU deformer switch to CUDA with probe error on sibling deformer-m.json (at sibling-scan
    # stage after venv rebuild) MUST raise and roll back deformer venv to CPU (no M=CPU / S=CUDA split).
    def_venv = installer._venvs_dir() / "deformer"
    installer._venv_bin_dir(def_venv).mkdir(parents=True, exist_ok=True)
    def_exe = installer._venv_entrypoint(def_venv, "deformer-separate")
    installer._venv_python(def_venv).write_text("#!/bin/sh\n# CPU-DEF\n", encoding="utf-8")
    def_exe.write_text("#!/bin/sh\n# CPU-DEF-EXE\n", encoding="utf-8")
    ckpt_dir = installer._checkpoints_dir()
    ckpt_dir.mkdir(parents=True, exist_ok=True)
    (ckpt_dir / "deformer_m.pt").write_bytes(b"m")
    (ckpt_dir / "deformer_s.pt").write_bytes(b"s")
    (ckpt_dir / "DeFormer-LICENSE").write_text("CC-BY-NC-4.0\n", encoding="utf-8")
    real_sha = installer._sha256_file
    monkeypatch.setattr(
        installer,
        "_sha256_file",
        lambda p, *a: installer.DEFORMER_M_SHA256 if Path(p).name == "deformer_m.pt" else installer.DEFORMER_S_SHA256 if Path(p).name == "deformer_s.pt" else real_sha(p, *a),
    )
    def_m_p = installer._receipt_path("deformer-m")
    installer.write_json(def_m_p, {
        "schema_version": 1, "id": "deformer-m", "registered_id": "deformer-m",
        "venv_group": "deformer", "executable": str(def_exe),
        "accelerator": "cpu", "cuda_tag": None, "gpu_name": None,
    })

    def _cuda_def_uv(argv, **kw):
        if len(argv) > 1 and argv[1] == "venv":
            t = Path(argv[-1])
            installer._venv_bin_dir(t).mkdir(parents=True, exist_ok=True)
            installer._venv_python(t).write_text("#!/bin/sh\n# CUDA-DEF\n", encoding="utf-8")
            installer._venv_entrypoint(t, "deformer-separate").write_text("#!/bin/sh\n# CUDA-DEF-EXE\n", encoding="utf-8")
            # Fail sibling read right after venv rebuild so rollback path is also exercised.
            deny["path"] = def_m_p

    monkeypatch.setattr(installer, "runner_accelerator_info", lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX 4080"})
    monkeypatch.setattr(installer, "_detect_venv_torch_accel", lambda uv, py, env: "cpu")
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {
        "uv_version": "0.12.1", "python_version": "3.12.13", "packages": {"torch": "2.11.0+cu128"},
    })
    monkeypatch.setattr(installer, "_run_streaming", _cuda_def_uv)
    with pytest.raises(ProjectError):
        installer.install_managed_runner("deformer-s", accept_terms=True, accept_noncommercial=True)
    deny["path"] = None
    assert "CPU-DEF-EXE" in def_exe.read_text(encoding="utf-8")
    assert installer._read_receipt("deformer-m")["accelerator"] == "cpu"
    assert not installer._receipt_path("deformer-s").exists()
    assert not installer._switch_journal_path("deformer").exists()


# -- Meta Stem Fission: two runners, one environment, one folder of checkpoints --------------------------
SF_SMALL, SF_LARGE = "stem-fission-small", "stem-fission-large-vocals"


def _fake_stem_fission(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """Fake uv and downloads, with the pins pointed at what the fakes hand out: (uv calls, downloads, file bytes)."""
    calls: list[list[str]] = []
    downloads: list[str] = []
    notices = {"LICENSE": b"MIT (Meta)\n", "LICENSE_PupuM2D": b"MIT (PupuM2D)\n"}
    blobs: dict[str, bytes] = {}
    fake_uv = tmp_path / "bin" / "uv"
    fake_uv.parent.mkdir(parents=True, exist_ok=True)
    fake_uv.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    fake_uv.chmod(0o755)
    monkeypatch.setattr(installer, "ensure_uv", lambda **kw: fake_uv)
    monkeypatch.setattr(installer, "runner_accelerator_info",
                        lambda: {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {"packages": {"torch": "2.16.0"}})

    specs = []
    for spec in installer.MANAGED_RUNNERS:
        if spec["kind"] == "stem-fission":
            rows = []
            for name, _, _ in spec["checkpoints"]:
                blobs[name] = b"weights of " + name.encode()
                rows.append((name, len(blobs[name]), hashlib.sha256(blobs[name]).hexdigest()))
            spec = {**spec, "checkpoints": tuple(rows)}
        specs.append(spec)
    monkeypatch.setattr(installer, "MANAGED_RUNNERS", tuple(specs))
    monkeypatch.setattr(installer, "_RUNNERS_BY_ID", {s["id"]: s for s in specs})
    monkeypatch.setattr(installer, "_STEM_FISSION_LICENSES", tuple(
        (name, hashlib.sha256(data).hexdigest()) for name, data in notices.items()))

    def _download(url: str, dest: Path, *, expected_sha256: str | None = None, **kw) -> Path:
        downloads.append(url)
        if dest.name.endswith(".tar.gz"):
            assert url == installer.STEM_FISSION_ARCHIVE_URL
            assert expected_sha256 == installer.STEM_FISSION_ARCHIVE_SHA256
            _make_tar(dest, [("stem-fission-x/pyproject.toml", "[project]\nname='stem-fission'\n", "file"),
                             *((f"stem-fission-x/{n}", d, "file") for n, d in notices.items())])
        else:
            assert hashlib.sha256(blobs[dest.name]).hexdigest() == expected_sha256
            dest.write_bytes(blobs[dest.name])
        return dest

    def _run(argv: list[str], **kw) -> None:
        calls.append(list(argv))
        if argv[1] == "venv":
            bin_dir = installer._venv_bin_dir(Path(argv[-1]))
            bin_dir.mkdir(parents=True, exist_ok=True)
            installer._venv_python(Path(argv[-1])).write_text("python", encoding="utf-8")
        elif argv[-1].endswith(".whl"):
            assert Path(argv[-1]).is_file()
            venv_py = Path(argv[argv.index("--python") + 1])
            installer._venv_entrypoint(venv_py.parent.parent, "aftertake-stem-fission").write_text("x", encoding="utf-8")

    monkeypatch.setattr(installer, "_download_verified", _download)
    monkeypatch.setattr(installer, "_run_streaming", _run)
    return SimpleNamespace(calls=calls, downloads=downloads, blobs=blobs, notices=notices)


def _listed(rid: str) -> dict:
    return next(r for r in installer.list_managed_runners() if r["id"] == rid)


def test_stem_fission_specs_are_pinned_and_unverified() -> None:
    from aftertake_engine import models

    small, large = installer._RUNNERS_BY_ID[SF_SMALL], installer._RUNNERS_BY_ID[SF_LARGE]
    assert small["checkpoints"] == (
        ("stem-fission-v1-Small-encoder-da2aaa09.pt", 1612655987,
         "da2aaa09c546e89a4cb7329797e0dc8c7430befb42652e62fe184f6b71b3ceee"),
        ("stem-fission-v1-Small-separator-967e9642.pt", 161745483,
         "967e9642af28005e741453542be00846cccb0dbd58bff67c0164514f60ebcef3"))
    assert large["checkpoints"] == (
        ("stem-fission-v1-Large-encoder-8045edcd.pt", 3358700595,
         "8045edcdb23bb2c459b9a8ffc6d4654a3938d0bc255d7e64f1b551ba56318269"),
        ("stem-fission-v1-Large-vocals-9b7b98a7.pt", 259305076,
         "9b7b98a72ad7f755ece33f4487fbeaedb1675a5706ea5548097a0d4332ce6331"))
    assert (small["default_timeout_seconds"], large["default_timeout_seconds"]) == (3600, 7200)
    for spec in (small, large):
        assert spec["sample_locked"] == "require" and spec["non_commercial_only"] is False
        assert models.classify_license(spec) == "unverified"
        # and by its words alone, in every language the app shows them in, without the tier written beside them
        names = [spec["name"], *messages.TABLE[spec["name"]].values()]
        weights = [spec["weights_license"], *messages.TABLE[spec["weights_license"]].values()]
        for name, weights_license in zip(names, weights, strict=True):
            bare = {"provider": "external", "tool": name, "weights_license": weights_license,
                    "runner_id": spec["id"], "terms_url": spec["terms_url"]}
            assert models.classify_license(bare) == "unverified"
            assert models.classify_license({**bare, "runner_id": f"managed-{spec['id']}"}) == "unverified"
            assert models.classify_license(name) == models.classify_license(weights_license) == "unverified"
            assert stems._normalize_import_source(bare)["license_tier"] == "unverified"
        for text in (spec["name"], spec["stems_label"], spec["summary"], spec["weights_license"]):
            assert set(messages.TABLE[text]) == {"en", "ja", "zh-Hans"}


def test_stem_fission_install_steps_receipt_and_registration(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from aftertake_engine import models

    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    fake = _fake_stem_fission(tmp_path, monkeypatch)
    res = installer.install_managed_runner(SF_SMALL, accept_terms=True)          # no non-commercial consent asked

    pips = [c for c in fake.calls if c[1:3] == ["pip", "install"]]
    assert len(pips) == 3
    deps, source, wheel = pips
    assert deps[-4:] == ["torch>=2.11", "torchaudio>=2.11", "soundfile", "numpy"] and "--no-deps" not in deps
    assert "--no-deps" in source and Path(source[-1]).name == "stem-fission-x"
    assert "--no-deps" in wheel and Path(wheel[-1]).name == "aftertake_stem_fission-1.0.0-py3-none-any.whl"
    for call in pips:
        assert call[call.index("--exclude-newer") + 1] == installer.PYPI_EXCLUDE_NEWER
    assert not any("torchcodec" in arg for call in fake.calls for arg in call)
    base = f"https://huggingface.co/facebook/stem-fission/resolve/{installer.STEM_FISSION_HF_REV}/"
    names = [n for n, _, _ in installer._RUNNERS_BY_ID[SF_SMALL]["checkpoints"]]
    assert fake.downloads == [installer.STEM_FISSION_ARCHIVE_URL, *(base + n for n in names)]

    weights = runner_root / "checkpoints" / "stem-fission"
    assert {p.name for p in weights.iterdir()} == {*names, "LICENSE", "LICENSE_PupuM2D"}
    assert {n: (weights / n).read_bytes() for n in fake.notices} == fake.notices

    receipt = res["receipt"]
    assert receipt["source_commit"] == installer.STEM_FISSION_COMMIT
    assert receipt["hf_revision"] == installer.STEM_FISSION_HF_REV
    assert receipt["checkpoint_path"] == str(weights)
    assert receipt["checkpoints"] == [
        {"filename": n, "bytes": len(fake.blobs[n]), "sha256": hashlib.sha256(fake.blobs[n]).hexdigest()} for n in names]
    saved = stems_custom.get_runner(SF_SMALL)
    assert saved["args"] == [
        "--weights-dir", str(weights), "--model", "v1-Small", "--mode", "four", "--quality", "medium",
        "--channels", "{channels}", "--sample-rate", "{sample_rate}", "--device", "auto",
        "{input}", "--output-dir", "{output_dir}"]
    assert saved["sample_locked"] == "require" and saved["timeout_seconds"] == 3600
    assert saved["commercial_cleared"] is False
    assert models.classify_license({"provider": "external", "tool": saved["name"], "runner_id": saved["id"],
                                    "terms_url": saved["terms_url"]}) == "unverified"
    assert installer.managed_tier_for_executable(saved["executable"]) == "unverified"
    assert stems_custom._inferred_restricted_tier(Path(saved["executable"]), saved["args"]) is None
    row = _listed(SF_SMALL)
    assert row["installed"] and row["registered"] and not row["partial"]
    assert row["checkpoint_path"] == str(weights) and row["checkpoints"] == [str(weights / n) for n in names]
    assert row["installed_bytes"] >= sum(len(fake.blobs[n]) for n in names)
    assert row["default_args"] == saved["args"]


def test_stem_fission_runners_share_the_environment_not_the_weights(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    fake = _fake_stem_fission(tmp_path, monkeypatch)
    installer.install_managed_runner(SF_SMALL, accept_terms=True)
    assert _listed(SF_LARGE)["installed"] is False and _listed(SF_LARGE)["partial"] is False
    installer.install_managed_runner(SF_LARGE, accept_terms=True)
    assert sum(c[1] == "venv" for c in fake.calls) == 1                          # one environment for both
    large = stems_custom.get_runner(SF_LARGE)
    assert large["timeout_seconds"] == 7200
    assert large["args"][2:8] == ["--model", "v1-Large", "--mode", "pair", "--quality", "medium"]

    venv = runner_root / "_venvs" / "stem-fission"
    weights = runner_root / "checkpoints" / "stem-fission"
    small_names = {n for n, _, _ in installer._RUNNERS_BY_ID[SF_SMALL]["checkpoints"]}
    large_names = {n for n, _, _ in installer._RUNNERS_BY_ID[SF_LARGE]["checkpoints"]}
    out = installer.uninstall_managed_runner(SF_SMALL)
    assert out["removed_checkpoint"] and not out["removed_venv"] and out["removed_registration"]
    assert {p.name for p in weights.iterdir()} == {*large_names, "LICENSE", "LICENSE_PupuM2D"}
    assert venv.is_dir() and _listed(SF_LARGE)["installed"]
    assert _listed(SF_SMALL)["partial"] is False
    assert [r["id"] for r in stems_custom.load_runners()] == [SF_LARGE]

    installer.install_managed_runner(SF_SMALL, accept_terms=True)
    assert {p.name for p in weights.iterdir()} == {*small_names, *large_names, "LICENSE", "LICENSE_PupuM2D"}
    installer.uninstall_managed_runner(SF_LARGE)
    assert installer.uninstall_managed_runner(SF_SMALL)["removed_venv"] is True
    assert not venv.exists() and not weights.exists() and stems_custom.load_runners() == []


def test_stem_fission_keeps_a_checkpoint_an_installed_sibling_also_needs(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    _fake_stem_fission(tmp_path, monkeypatch)
    specs = installer._RUNNERS_BY_ID
    shared = specs[SF_SMALL]["checkpoints"][0]
    both = {**specs, SF_LARGE: {**specs[SF_LARGE], "checkpoints": (shared, specs[SF_LARGE]["checkpoints"][1])}}
    monkeypatch.setattr(installer, "_RUNNERS_BY_ID", both)
    monkeypatch.setattr(installer, "MANAGED_RUNNERS", tuple(both.values()))
    installer.install_managed_runner(SF_SMALL, accept_terms=True)
    installer.install_managed_runner(SF_LARGE, accept_terms=True)
    weights = runner_root / "checkpoints" / "stem-fission"
    installer.uninstall_managed_runner(SF_SMALL)
    assert (weights / shared[0]).is_file() and _listed(SF_LARGE)["installed"]
    installer.uninstall_managed_runner(SF_LARGE)
    assert not weights.exists()


@pytest.mark.parametrize("sibling", ["dangling link", "unreadable"])
def test_stem_fission_uninstall_survives_a_sibling_receipt_it_cannot_read(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, sibling: str
) -> None:
    """The sibling may still need what the two share, and its receipt is met after this runner's own registration
    and receipt are gone: it is kept for, never followed, and never stops the uninstall half-way."""
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    _fake_stem_fission(tmp_path, monkeypatch)
    specs = installer._RUNNERS_BY_ID
    shared = ("shared.pt", *specs[SF_SMALL]["checkpoints"][0][1:])
    own = specs[SF_SMALL]["checkpoints"]
    installer.install_managed_runner(SF_SMALL, accept_terms=True)
    weights = runner_root / "checkpoints" / "stem-fission"
    (weights / shared[0]).write_bytes(b"shared")
    both = {**specs, SF_SMALL: {**specs[SF_SMALL], "checkpoints": (*own, shared)},
            SF_LARGE: {**specs[SF_LARGE], "checkpoints": (*specs[SF_LARGE]["checkpoints"], shared)}}
    monkeypatch.setattr(installer, "_RUNNERS_BY_ID", both)
    monkeypatch.setattr(installer, "MANAGED_RUNNERS", tuple(both.values()))
    receipts = runner_root / "receipts"
    linked = receipts / f"{SF_LARGE}.json"
    if sibling == "dangling link":
        symlink(linked, tmp_path / "nowhere.json")
    else:
        linked.write_text("{not json", encoding="utf-8")

    out = installer.uninstall_managed_runner(SF_SMALL)
    assert out["removed_checkpoint"] and out["removed_registration"] and not out["removed_venv"]
    assert out["kept_venv_unreadable_receipt"] is True
    assert not (receipts / f"{SF_SMALL}.json").exists() and stems_custom.load_runners() == []
    assert (runner_root / "_venvs" / "stem-fission").is_dir()
    assert {p.name for p in weights.iterdir()} == {shared[0], "LICENSE", "LICENSE_PupuM2D"}
    assert installer._os.probe_path(linked) == ("link" if sibling == "dangling link" else "file")


def test_stem_fission_partial_installs_are_listed_repaired_and_cleaned(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    fake = _fake_stem_fission(tmp_path, monkeypatch)
    weights = runner_root / "checkpoints" / "stem-fission"
    weights.mkdir(parents=True)
    (first, _, _), (second, _, _) = installer._RUNNERS_BY_ID[SF_LARGE]["checkpoints"]
    stale = weights / f".{second}.999999.tmp"                                    # a download that stopped half-way
    stale.write_bytes(b"half")
    assert _listed(SF_LARGE)["partial"] is True and _listed(SF_SMALL)["partial"] is False
    out = installer.uninstall_managed_runner(SF_LARGE)
    assert out["removed_tmp"] == 1 and not weights.exists() and _listed(SF_LARGE)["partial"] is False

    installer.install_managed_runner(SF_LARGE, accept_terms=True)
    (weights / second).unlink()                                                  # the second file went missing
    row = _listed(SF_LARGE)
    assert row["partial"] and not row["installed"] and row["checkpoints"] == [] and row["installed_bytes"] == 0
    fake.downloads.clear()
    installer.install_managed_runner(SF_LARGE, accept_terms=True)
    assert [u.rsplit("/", 1)[1] for u in fake.downloads[1:]] == [second]         # the intact one is kept
    assert _listed(SF_LARGE)["installed"]

    (weights / second).write_bytes(b"short")                                     # cut off: seen without hashing
    assert _listed(SF_LARGE)["partial"] is True
    (weights / first).write_bytes(b"x" * len(fake.blobs[first]))                 # right size, wrong bytes
    fake.downloads.clear()
    installer.install_managed_runner(SF_LARGE, accept_terms=True)
    assert [u.rsplit("/", 1)[1] for u in fake.downloads[1:]] == [first, second]
    assert {n: (weights / n).read_bytes() for n in (first, second)} == {n: fake.blobs[n] for n in (first, second)}


def test_stem_fission_refuses_changed_licence_notices(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner_root, cfg = _setup_isolated_env(tmp_path, monkeypatch)
    fake = _fake_stem_fission(tmp_path, monkeypatch)
    for name in ("LICENSE", "LICENSE_PupuM2D"):
        good = fake.notices[name]
        fake.notices[name] = good + b"changed"
        with pytest.raises(ProjectError, match=name):
            installer.install_managed_runner(SF_SMALL, accept_terms=True)
        fake.notices[name] = good
    assert not cfg.exists() and _listed(SF_SMALL)["installed"] is False
    assert not any(c[-1].endswith(".whl") for c in fake.calls)


def test_stem_fission_refuses_a_linked_weights_folder(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner_root, _ = _setup_isolated_env(tmp_path, monkeypatch)
    _fake_stem_fission(tmp_path, monkeypatch)
    elsewhere = tmp_path / "mine"
    elsewhere.mkdir()
    names = [n for n, _, _ in installer._RUNNERS_BY_ID[SF_SMALL]["checkpoints"]]
    for name in names:
        (elsewhere / name).write_bytes(b"mine")
    (runner_root / "checkpoints").mkdir(parents=True)
    symlink(runner_root / "checkpoints" / "stem-fission", elsewhere)
    with pytest.raises(ProjectError):
        installer.install_managed_runner(SF_SMALL, accept_terms=True)
    with pytest.raises(ProjectError):
        installer.uninstall_managed_runner(SF_SMALL)
    assert _listed(SF_SMALL)["installed"] is False
    assert sorted(p.name for p in elsewhere.iterdir()) == sorted(names)          # nothing of the user's was touched


@pytest.mark.parametrize("rid", [SF_SMALL, SF_LARGE])
def test_stem_fission_switch_journal_insert_is_validated_and_rolled_back(
    rid: str, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A crash right after the receipt was written: the next start takes the registration and receipt back."""
    _setup_isolated_env(tmp_path, monkeypatch)
    _fake_stem_fission(tmp_path, monkeypatch)
    receipt_p = installer._receipt_path(rid)
    real_write = installer.write_json

    class Crash(BaseException):
        pass

    def _write(path, data):
        real_write(path, data)
        if Path(path) == receipt_p:
            raise Crash

    with monkeypatch.context() as crash:
        crash.setattr(installer, "write_json", _write)
        crash.setattr(installer, "_recover_interrupted_switch_locked", lambda group: "none")   # a dead process
        with pytest.raises(Crash):
            installer.install_managed_runner(rid, accept_terms=True)
    journal = installer._switch_journal_path("stem-fission")
    doc = json.loads(journal.read_text(encoding="utf-8"))
    assert doc["registry_mode"] == "insert" and doc["registry"]["expected"]["id"] == rid
    assert receipt_p.is_file() and [r["id"] for r in stems_custom.load_runners()] == [rid]

    sibling = installer._RUNNERS_BY_ID[SF_LARGE if rid == SF_SMALL else SF_SMALL]
    for change in ({"args": [a.replace("medium", "highest") for a in doc["registry"]["expected"]["args"]]},
                   {"args": installer._default_args(sibling, installer._checkpoint_arg(sibling))},
                   {"timeout_seconds": 1800}, {"sample_locked": "off"}, {"commercial_cleared": True}):
        bad = json.loads(json.dumps(doc))
        bad["registry"]["expected"].update(change)
        journal.write_text(json.dumps(bad), encoding="utf-8")
        assert installer.recover_interrupted_runner_switches()["stem-fission"] == "blocked", change
        assert receipt_p.is_file() and len(stems_custom.load_runners()) == 1
        assert _listed(rid)["partial"] is True

    journal.write_text(json.dumps(doc), encoding="utf-8")
    assert installer.recover_interrupted_runner_switches()["stem-fission"] == "recovered"
    assert not journal.exists() and not receipt_p.exists() and stems_custom.load_runners() == []
    installer.install_managed_runner(rid, accept_terms=True)
    assert _listed(rid)["installed"] and not journal.exists()


def test_stem_fission_cuda_flags_and_sizes(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _setup_isolated_env(tmp_path, monkeypatch)
    fake = _fake_stem_fission(tmp_path, monkeypatch)
    assert (_listed(SF_SMALL)["approx_size_mb"], _listed(SF_LARGE)["approx_size_mb"]) == (2900, 4800)
    monkeypatch.setattr(installer, "runner_accelerator_info",
                        lambda: {"accelerator": "cuda", "cuda_tag": "cu128", "gpu_name": "RTX"})
    monkeypatch.setattr(installer, "_resolved_versions", lambda uv, py, env: {"packages": {"torch": "2.11.0+cu128"}})
    assert (_listed(SF_SMALL)["approx_size_mb"], _listed(SF_LARGE)["approx_size_mb"]) == (5600, 7500)
    res = installer.install_managed_runner(SF_LARGE, accept_terms=True)
    deps = next(c for c in fake.calls if c[1:3] == ["pip", "install"])
    assert deps[deps.index("--torch-backend") + 1] == "cu128" and "torch=false" in deps
    assert not any("torchcodec" in arg for call in fake.calls for arg in call)
    assert res["receipt"]["accelerator"] == "cuda"
