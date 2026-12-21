"""Isolated model downloads with the actual SubRoformer repository layout and synthetic bytes."""
import hashlib
import json
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace

import pytest

from aftertake_engine import _os, models
from aftertake_engine.project import ProjectError


@pytest.mark.parametrize("failure", [None, "download", "checksum", "license"])
def test_windows_subroformer_staging_and_cleanup(tmp_path, monkeypatch, failure):
    root = tmp_path / ("한글 사용자 " + "a" * 64) / ("모델 " + "b" * 70)
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(root))
    monkeypatch.setattr(_os, "IS_WINDOWS", True)
    spec = models.get_spec("subroformer")
    weights, license_text = b"synthetic weights", b"synthetic license"
    spec["sha256"] = hashlib.sha256(weights).hexdigest()
    spec["extra_sha256"] = {"LICENSE": hashlib.sha256(license_text).hexdigest()}
    monkeypatch.setitem(models.MODELS, "subroformer", spec)
    stages = []

    def download(*, repo_id, filename, revision, cache_dir):
        stage = Path(cache_dir)
        stages.append(stage)
        assert stage.is_dir() and stage.name.startswith("athf")
        assert _os.plain_path(stage.parent) == Path(tempfile.gettempdir())
        repo = "models--" + repo_id.replace("/", "--")
        snapshot = stage / repo / "snapshots" / revision / filename
        snapshot.parent.mkdir(parents=True, exist_ok=True)
        snapshot.write_bytes(license_text if filename == "LICENSE" else weights)
        if failure == "download" or (failure == "license" and filename == "LICENSE"):
            raise OSError("interrupted transfer")
        if failure == "checksum":
            snapshot.write_bytes(b"truncated")
        return str(snapshot)

    monkeypatch.setitem(sys.modules, "huggingface_hub", SimpleNamespace(hf_hub_download=download))
    expected = root / "subroformer" / Path(spec["filename"]).name
    assert len(str(expected)) >= 260
    if failure:
        with pytest.raises(ProjectError) as exc:
            models.resolve_model("subroformer", accept_non_commercial_notice=True)
        assert ("SHA-256" if failure == "checksum" else "interrupted transfer") in str(exc.value)
        assert not models.model_status("subroformer")["cached"]
        assert not models._local_candidate("subroformer", spec).exists()
    else:
        path = models.resolve_model("subroformer", accept_non_commercial_notice=True)
        assert _os.plain_path(path) == expected
        if sys.platform == "win32":
            assert str(path).startswith("\\\\?\\")
        assert path.read_bytes() == weights
        assert (path.parent / "LICENSE").read_bytes() == license_text
        manifest = json.loads(models.manifest_path().read_text(encoding="utf-8"))
        assert manifest["models"]["subroformer"]["file"] == str(expected)
        assert models.model_status("subroformer")["file"] == str(expected)
        assert models.resolve_model("subroformer", accept_non_commercial_notice=True, allow_download=False) == path
    assert len(stages) == (1 if failure in ("download", "checksum") else 2)
    assert len(set(stages)) == 1 and not stages[0].exists()
    assert not (models.cache_root() / "_hf_tmp").exists()


def test_windows_staging_falls_back_only_when_temp_creation_fails(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "모델"))
    monkeypatch.setattr(_os, "IS_WINDOWS", True)
    monkeypatch.setattr(tempfile, "gettempdir", lambda: str(tmp_path / "missing"))
    with pytest.raises(OSError, match="during download"):
        with models._isolated_hf_dir() as stage:
            assert _os.plain_path(stage.parent) == tmp_path / "모델" / "_hf_tmp"
            (stage / "partial").write_bytes(b"temporary")
            raise OSError("during download")
    assert not stage.exists()
