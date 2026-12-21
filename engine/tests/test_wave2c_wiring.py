"""Wave 2C integration & wiring tests: model registry/URL downloads, stem_at staleness, translations, CLI, MCP."""
from __future__ import annotations

import ast
import asyncio
import hashlib
import io
import json
import string
from pathlib import Path

import numpy as np
import pytest
from mcp.server.mcpserver.exceptions import ToolError

from aftertake_engine import beat as B
from aftertake_engine import cli, melody, messages, models, stems_local
from aftertake_engine import mcp_server as M
from aftertake_engine.project import Project, ProjectError, encode, read_json, write_json
from oshelp import symlink

SR = 48000


def _song(tmp_path: Path, name: str = "song", sec: float = 4.0) -> Project:
    root = tmp_path / name
    t = np.arange(int(sec * SR)) / SR
    x = 0.1 * np.sin(2 * np.pi * 220 * t)
    encode(np.stack([x, x], axis=1).astype(np.float32), root / "audio.wav", SR)
    write_json(root / "project.json", {
        "schema_version": 1, "title": "Test Song", "slug": name, "audio": "audio.wav",
        "sample_rate": SR, "channels": 2, "duration": sec,
        "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""},
    })
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    write_json(root / "lyrics.json", {"lines": []})
    return Project(root)


def test_models_registry_has_pinned_revisions_and_shas():
    for mid, spec in models.MODELS.items():
        assert spec["revision"] and spec["revision"] != "main", mid
        assert isinstance(spec["sha256"], str) and len(spec["sha256"]) == 64, mid
        assert spec["code_license"] and spec["weights_license"]
    assert models.MODELS["htdemucs"]["commercial_safe"] is False
    assert models.MODELS["htdemucs"]["license_tier"] == "author_restricted"
    assert models.MODELS["htdemucs_6s"]["commercial_safe"] is False
    assert models.MODELS["htdemucs_6s"]["license_tier"] == "author_restricted"
    assert models.MODELS["kim-melband-roformer"]["commercial_safe"] is False
    assert models.MODELS["kim-melband-roformer"]["license_tier"] == "dataset_notice"
    assert models.MODELS["kim-melband-roformer-onnx"]["commercial_safe"] is False
    assert models.MODELS["kim-melband-roformer-onnx"]["license_tier"] == "dataset_notice"
    assert models.MODELS["scnet-large-onnx"]["license_tier"] == "dataset_notice"
    assert models.MODELS["scnet-onnx"]["commercial_safe"] is False
    assert models.MODELS["scnet-onnx"]["license_tier"] == "dataset_notice"
    assert models.MODELS["subroformer"]["commercial_safe"] is False
    assert models.MODELS["subroformer"]["license_tier"] == "dataset_notice"
    assert models.MODELS["basic-pitch-onnx"]["commercial_safe"] is True
    assert models.MODELS["basic-pitch-onnx"]["license_tier"] == "cleared"


def test_models_direct_url_download_verifies_sha_and_persists_manifest(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "models"))
    payload = b"synthetic-nmp-onnx"
    digest = hashlib.sha256(payload).hexdigest()
    monkeypatch.setitem(models.MODELS["basic-pitch-onnx"], "sha256", digest)

    class _Resp(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *args):
            self.close()

    monkeypatch.setattr(models.urllib.request, "urlopen", lambda req, timeout=60: _Resp(payload))
    path = models.resolve_model("basic-pitch-onnx", allow_download=True)
    assert path.is_file() and path.read_bytes() == payload
    st = models.model_status("basic-pitch-onnx")
    assert st["cached"] is True and st["sha256"] == digest

    monkeypatch.setitem(models.MODELS["basic-pitch-onnx"], "sha256", "0" * 64)
    with pytest.raises(ProjectError, match="체크섬"):
        models.resolve_model("basic-pitch-onnx", allow_download=False)


def test_melody_build_ignores_stale_stem_clock_midi_after_new_stems(tmp_path):
    p = _song(tmp_path, sec=2.0)
    t = np.arange(2 * SR) / SR
    voc = (0.2 * np.sin(2 * np.pi * 220 * t)).astype(np.float32)
    encode(np.stack([voc, voc], axis=1), p.root / "stems/vocals.wav", SR)
    write_json(p.root / "stems.json", {
        "schema_version": 1, "at": "2026-12-06T02:00:00Z", "source": {},
        "parts": [{"part": "vocals", "name": "보컬", "file": "stems/vocals.wav", "fix": True}],
    })
    from aftertake_engine import transcribe
    transcribe.write_notes_midi([{"s": 0.2, "e": 1.0, "pitch": 72, "vel": 100}], p.root / "midi/vocals.mid")
    write_json(p.root / "midi/manifest.json", {
        "schema_version": 1,
        "files": {"vocals.mid": {"clock": "stem", "source": "suno", "stem_at": "2026-12-06T01:00:00Z", "pieces": []}},
    })
    built = melody.build(p, log=lambda *_: None)
    assert built is not None
    vtrack = next(tr for tr in built["tracks"] if tr["part"] == "vocals")
    # Stale stem-clock Suno MIDI (A4 -> pitch 72) is skipped; measured vocal A3 (pitch 57) is kept instead.
    assert vtrack["source"] == "pitch"
    assert all(n["pitch"] == 57 for n in vtrack["notes"])

    # Song-clock MIDI (e.g. Basic Pitch keyboard.mid) stays usable across stem rebuilds.
    transcribe.write_notes_midi([{"s": 0.2, "e": 1.0, "pitch": 60, "vel": 90}], p.root / "midi/keyboard.mid")
    write_json(p.root / "stems.json", {
        "schema_version": 1, "at": "2026-12-06T02:00:00Z", "source": {},
        "parts": [
            {"part": "vocals", "name": "보컬", "file": "stems/vocals.wav", "fix": True},
            {"part": "keyboard", "name": "건반", "file": "stems/vocals.wav", "fix": True},
        ],
    })
    write_json(p.root / "midi/manifest.json", {
        "schema_version": 1,
        "files": {
            "vocals.mid": {"clock": "stem", "source": "suno", "stem_at": "2026-12-06T01:00:00Z", "pieces": []},
            "keyboard.mid": {"clock": "song", "source": "basic-pitch", "stem_at": "2026-12-06T01:00:00Z", "pieces": []},
        },
    })
    built2 = melody.build(p, log=lambda *_: None)
    ktrack = next(tr for tr in built2["tracks"] if tr["part"] == "keyboard")
    assert ktrack["source"] == "basic-pitch" and ktrack["notes"][0]["pitch"] == 60


def test_messages_table_covers_all_tr_calls_and_placeholders():
    root = Path(messages.__file__).resolve().parent
    keys: set[str] = set()
    for p in root.glob("*.py"):
        tree = ast.parse(p.read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, ast.Call):
                fn = node.func
                name = fn.id if isinstance(fn, ast.Name) else (fn.attr if isinstance(fn, ast.Attribute) else None)
                if name in ("tr", "t") and node.args and isinstance(node.args[0], ast.Constant):
                    if isinstance(node.args[0].value, str):
                        keys.add(node.args[0].value)
    keys.update({
        "음정 이동(cents)은 -200~200 사이의 숫자여야 합니다: {value}",
        "박자 이동(shift_ms)은 -120~120 사이의 숫자여야 합니다: {value}",
        "시맨틱 검색을 쓰려면 [ml-onnx] 선택 패키지가 필요합니다: uv sync --extra ml-onnx",
        stems_local.EXTRA,
        stems_local.ONNX_EXTRA,
    })
    missing = sorted(k for k in keys if k not in messages.TABLE)
    assert missing == []

    fmt = string.Formatter()
    fields = lambda s: {fname for _, fname, _, _ in fmt.parse(s) if fname is not None}
    for ko, translations in messages.TABLE.items():
        want = fields(ko)
        for lang_code in messages.LANGS:
            assert lang_code in translations, (ko, lang_code)
            assert fields(translations[lang_code]) == want, (ko, lang_code, translations[lang_code])


def test_mcp_profiles_instructions_and_new_tools(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    assert len(M.mcp.instructions) <= 3200
    assert "Rules first" in M.mcp.instructions[:200]

    expected_new = {
        "separate_local_stems", "transcribe_local", "transcribe_to_beat",
        "analyze_beats", "verify_beat_alignment", "search_audio", "export_beat_midi",
    }
    full_names = {t.name for t in asyncio.run(M.build_server("full").list_tools())}
    core_names = {t.name for t in asyncio.run(M.build_server("core").list_tools())}
    beat_names = {t.name for t in asyncio.run(M.build_server("beat").list_tools())}
    studio_names = {t.name for t in asyncio.run(M.build_server("studio").list_tools())}

    assert expected_new <= full_names
    assert "retime_lyrics" in full_names
    assert "create_beat" in beat_names and "export_beat_midi" in beat_names and "add_candidate" not in beat_names
    assert "add_candidate" in core_names and "separate_local_stems" not in core_names
    assert "separate_local_stems" in studio_names and "transcribe_local" in studio_names

    with pytest.raises(ProjectError, match="MCP 프로파일"):
        M.build_server("unknown")

    song = _song(tmp_path, "mysong", sec=8.0)
    beat_info = M.create_beat("프로파일 비트", tempo=120.0, keys_sound="piano", bass_sound="finger-bass")
    bdoc = read_json(Path(beat_info["folder"]) / "beat.json")
    assert bdoc["keys"]["sound"] == "piano" and bdoc["bass"]["sound"] == "finger-bass"

    mid = M.export_beat_midi(beat_info["slug"])
    assert Path(mid["file"]).is_file() and mid["tempo"] == 120.0

    tempo_res = M.analyze_beats("mysong")
    assert "bpm" in tempo_res and (song.root / "tempo.json").is_file()
    align = M.verify_beat_alignment("mysong", beat_info["slug"])
    assert align["beat_bpm"] == 120.0

    assert M.get_project("mysong")["tempo"]["bpm"] == tempo_res["bpm"]

    dest = tmp_path / "exports"
    dest.mkdir()
    with pytest.raises(ToolError, match="export_dir"):
        M.make_master("mysong", export_daw="reaper")
    exported = M.make_master("mysong", export_dir=str(dest), export_daw="reaper")
    assert any(f.endswith(".rpp") for f in exported["files"])


def test_cli_new_subcommands_and_flags(tmp_path, monkeypatch, capsys):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "models"))
    song = _song(tmp_path, "clisong", sec=4.0)
    b = B.create_beat("CLI 비트", tempo=100.0)

    assert cli.main(["models"]) == 0
    listed = json.loads(capsys.readouterr().out)
    assert len(listed) == len(models.MODELS)

    assert cli.main(["beat-midi", b["slug"]]) == 0
    bm_out = json.loads(capsys.readouterr().out)
    assert Path(bm_out["file"]).is_file()

    assert cli.main(["beats", "clisong", "--verify-beat", b["slug"]]) == 0
    beats_out = json.loads(capsys.readouterr().out)
    assert "alignment" in beats_out and beats_out["alignment"]["beat_bpm"] == 100.0

    dest = tmp_path / "cli_export"
    dest.mkdir()
    assert cli.main(["export", "clisong", str(dest), "--daw", "reaper"]) == 0
    out_text = capsys.readouterr().out
    assert "내보냄:" in out_text
    assert any(dest.rglob("*.rpp"))


def test_mcp_wave4_security_consent_and_extra_files(tmp_path, monkeypatch):
    import inspect

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "models"))
    song = _song(tmp_path, "sec", sec=4.0)
    b = B.create_beat("보안 비트", tempo=120.0)
    beat_dir = Path(b["folder"])

    # 1. MCP defaults allow_download=False for separate_local_stems & transcribe_local
    assert inspect.signature(M.separate_local_stems).parameters["allow_download"].default is False
    assert inspect.signature(M.transcribe_local).parameters["allow_download"].default is False

    # 2. MCP export_beat_midi is confined to <project>/bases/*.mid and blocks escapes/symlinks
    outside = tmp_path / "evil.mid"
    for bad in (str(outside), "../escape.mid", "bases/notmidi.txt"):
        with pytest.raises(ToolError):
            M.export_beat_midi(b["slug"], out_path=bad)
    (beat_dir / "bases").mkdir(parents=True, exist_ok=True)
    link = beat_dir / "bases" / "link.mid"
    symlink(link, outside)
    with pytest.raises(ToolError):
        M.export_beat_midi(b["slug"], out_path="link.mid")
    good = M.export_beat_midi(b["slug"], out_path="custom.mid")
    assert Path(good["file"]).resolve() == (beat_dir / "bases" / "custom.mid").resolve()

    # 3. MCP requires persisted user consent for dataset_notice (Kim) and author_restricted (Demucs)
    # even when the caller passes accept_research_weights=True
    with pytest.raises(ToolError, match="동의해야 MCP"):
        M.separate_local_stems("sec", mode="vocals", accept_research_weights=True)
    monkeypatch.setenv("AFTERTAKE_STEM_BACKEND", "mlx")
    with pytest.raises(ToolError, match="동의해야 MCP"):
        M.separate_local_stems("sec", mode="4stems", accept_research_weights=True)
    assert not models.has_consent("htdemucs")
    models.record_consent("htdemucs")
    assert models.has_consent("htdemucs")
    models.check_commercial_gate("htdemucs", accept_non_commercial_notice=True, require_stored_consent=True)
    assert models.model_status("htdemucs")["consented"] is True

    # 4. Models with missing extra_files report cached=False and fail resolve_model(..., allow_download=False)
    kim_payload = b"weights-without-config"
    monkeypatch.setitem(models.MODELS["kim-melband-roformer"], "sha256", hashlib.sha256(kim_payload).hexdigest())
    kim_weights = models.cache_root() / "kim-melband-roformer" / "model.safetensors"
    kim_weights.parent.mkdir(parents=True, exist_ok=True)
    kim_weights.write_bytes(kim_payload)
    assert models.model_status("kim-melband-roformer")["cached"] is False
    with pytest.raises(ProjectError, match="상업 사용 주의"):
        models.resolve_model("kim-melband-roformer", allow_download=False)
    with pytest.raises(ProjectError, match="모델 부속 파일"):
        models.resolve_model("kim-melband-roformer", allow_download=False, accept_non_commercial_notice=True)
    assert song.root.is_dir()


def test_mcp_seen_receipt_written_on_get_requests(tmp_path, monkeypatch):
    state_file = tmp_path / "state" / "mcp_seen.json"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    monkeypatch.setenv("AFTERTAKE_MCP_STATE", str(state_file))
    song = _song(tmp_path, "reqsong", sec=4.0)
    write_json(song.root / "marks.json", {
        "schema_version": 1,
        "marks": [{
            "id": "m1", "start": 1.0, "end": 1.5, "kind": "noise", "note": "noise",
            "amount": "normal", "keep": ["melody", "timing"], "status": "open",
            "chosen_candidate_id": None, "requested": "2026-12-08T10:00:00.000+09:00",
            "created": "2026-12-08T10:00:00.000+09:00", "updated": "2026-12-08T10:00:00.000+09:00",
        }],
    })

    M.get_marks("reqsong")
    s1 = read_json(state_file)
    assert s1["last_tool"] == "get_marks" and s1["profile"] == "full" and s1["last_seen"]

    reqs = M.get_requests()
    assert len(reqs) == 1 and reqs[0]["project"] == "reqsong"
    s2 = read_json(state_file)
    assert s2["last_tool"] == "get_requests"
    assert "reqsong" in s2["project_requests_seen"]


def test_mcp_project_and_export_confinement(tmp_path, monkeypatch):
    projects = tmp_path / "AfterTake" / "Projects"
    exports = tmp_path / "AfterTake" / "Exports"
    outside = tmp_path / "outside"
    projects.mkdir(parents=True)
    exports.mkdir(parents=True)
    outside.mkdir(parents=True)
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))

    song = _song(projects, "inside", sec=4.0)
    beat = B.create_beat("Inside Beat", tempo=120.0)
    ext_song = _song(outside, "extsong", sec=4.0)

    # Opening by slug or canonical path strictly inside projects_root works
    assert M.get_project("inside")["slug"] == "inside"
    assert M.get_project(str(song.root))["slug"] == "inside"
    assert M.get_beat(beat["slug"])["kind"] == "beat"

    # External path, projects_root itself, or symlink inside projects_root are refused
    with pytest.raises(ToolError):
        M.get_project(str(ext_song.root))
    with pytest.raises(ToolError):
        M.get_project(str(projects))
    with pytest.raises(ToolError):
        M.get_beat(str(ext_song.root))
    with pytest.raises(ToolError):
        M.import_midi_to_beat("nonexistent.mid", project=str(ext_song.root))

    sym_ext = projects / "sym-ext"
    symlink(sym_ext, ext_song.root)
    sym_in = projects / "sym-in"
    symlink(sym_in, song.root)
    listed_slugs = {item["slug"] for item in M.list_projects()}
    assert "inside" in listed_slugs
    assert "sym-ext" not in listed_slugs and "sym-in" not in listed_slugs
    for bad in ("sym-ext", str(sym_ext), "sym-in", str(sym_in)):
        with pytest.raises(ToolError):
            M.get_project(bad)

    # make_master(export_dir=...) confines writes to projects_root, sibling Exports, or AFTERTAKE_MCP_EXPORT_DIRS
    with pytest.raises(ToolError, match="허용된 내보내기 폴더"):
        M.make_master("inside", export_dir=str(outside))
    sym_export = projects / "sym-export"
    symlink(sym_export, outside)
    with pytest.raises(ToolError, match="심볼릭 링크"):
        M.make_master("inside", export_dir=str(sym_export))

    ok_exp = M.make_master("inside", export_dir=str(exports))
    assert Path(ok_exp["export_folder"]).resolve().is_relative_to(exports.resolve())

    monkeypatch.setenv("AFTERTAKE_MCP_EXPORT_DIRS", str(outside))
    ok_custom = M.make_master("inside", export_dir=str(outside))
    assert Path(ok_custom["export_folder"]).resolve().is_relative_to(outside.resolve())


def test_models_require_valid_sha256_and_isolate_hf_downloads(tmp_path, monkeypatch):
    import re
    import sys
    import types

    hex64 = re.compile(r"^[0-9a-f]{64}$")
    for mid, spec in models.MODELS.items():
        assert hex64.match(str(spec.get("sha256") or "")), f"{mid} missing valid sha256"
        assert str(spec.get("revision") or "").strip(), f"{mid} missing revision"
        for ef in spec.get("extra_files") or ():
            sha = (spec.get("extra_sha256") or {}).get(ef) or (spec.get("extra_sha256") or {}).get(Path(ef).name)
            assert hex64.match(str(sha or "")), f"{mid}/{ef} missing valid extra_sha256"

    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "models"))
    target = models.cache_root() / "basic-pitch-onnx" / "nmp.onnx"
    target.parent.mkdir(parents=True)
    target.write_bytes(b"cached")
    for bad_sha in (None, "", "not-hex", "abc123"):
        monkeypatch.setitem(models.MODELS["basic-pitch-onnx"], "sha256", bad_sha)
        with pytest.raises(ProjectError, match="체크섬"):
            models.resolve_model("basic-pitch-onnx", allow_download=False)
        with pytest.raises(ProjectError, match="체크섬"):
            models._download_url("https://example.invalid/m.onnx", target, expected_sha=bad_sha, name="test")

    # Missing extra_sha256 fails closed even on download/cache check
    monkeypatch.setitem(models.MODELS["kim-melband-roformer"], "extra_sha256", {})
    with pytest.raises(ProjectError, match="체크섬"):
        models._verify_or_fetch_extras(
            "org/repo",
            "abc",
            models.cache_root() / "kim-melband-roformer" / "model.safetensors",
            ["config.json"],
            {},
            models.MODELS["kim-melband-roformer"],
            allow_download=False,
            model_id="kim-melband-roformer",
        )

    # Non-URL HF Hub downloads use an isolated cache_dir, never shared _hf.
    payload_main = b"isolated-rmvpe-weights"
    monkeypatch.setitem(models.MODELS["rmvpe-onnx"], "sha256", hashlib.sha256(payload_main).hexdigest())
    seen_cache_dirs: list[Path] = []

    def fake_hf_hub_download(*, repo_id, filename, revision, cache_dir):
        cd = Path(cache_dir)
        seen_cache_dirs.append(cd)
        out = cd / filename
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(payload_main)
        return str(out)

    fake_hf = types.ModuleType("huggingface_hub")
    fake_hf.hf_hub_download = fake_hf_hub_download
    monkeypatch.setitem(sys.modules, "huggingface_hub", fake_hf)

    resolved = models.resolve_model("rmvpe-onnx", allow_download=True)
    assert resolved.read_bytes() == payload_main
    assert len(seen_cache_dirs) == 1
    if sys.platform == "win32":
        assert seen_cache_dirs[0].name.startswith("athf")
    else:
        assert seen_cache_dirs[0].parent == models.cache_root() / "_hf_tmp"
    assert not seen_cache_dirs[0].exists()
    assert not (models.cache_root() / "_hf").exists()
