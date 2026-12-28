"""코덱 미리듣기 (codec preview): the 완성본 through the lossy codecs streaming services use, decoded back on the
song's clock, so the app can switch between it and each version at the same spot (like iZotope RX Streaming
Preview or Apple's AURoundTripAAC). Each version also says how high its decoded peaks go: lossy coding moves
the waveform, so a master under its true-peak ceiling can still pass full scale after decoding.

Files (engine-written): `codec.json` and `codec-<preset>-<id>.f32`, the decode as raw interleaved 32-bit float
at the project's rate and channels (the app maps it as it is, so a preview costs its audio once on disk, not
again as a cache; a sample over full scale stays as the decoder made it). Made from the 완성본 file as written;
a new 완성본 removes it (master.build), since a preview of an older master would not line up with the new one.
"""
from __future__ import annotations

import math
import os
import re
import subprocess
import tempfile
import uuid
from functools import lru_cache
from pathlib import Path

import numpy as np

from . import _os
from .candidates import MAX_LAG
from .limiter import true_peak_4x_moments
from .master import _building, measure
from .messages import t as tr
from .project import Project, ProjectError, decode, ffmpeg, now_iso, read_json, write_json

SCHEMA_VERSION = 1
RECIPE = 3             # bump when a preset or the way it is made changes: older previews are then out of date
#                        (3: mono uses afconvert 32-bit float upmix + CoreAudio --src-complexity bats SRC)
# what the services stream (2026-11): Apple Music AAC 256 from Apple's encoder at the master's rate; YouTube
# Opus (YouTube Music's normal is 128; MVs are about 130 kbps VBR); Spotify's apps Ogg Vorbis at 44.1 kHz,
# normal 96 kbps (high 160 and lossless are cleaner)
PRESETS = (
    {"id": "apple", "service": "Apple Music", "codec": "AAC", "kbps": 256, "ext": "m4a"},
    {"id": "youtube", "service": "YouTube", "codec": "Opus", "kbps": 128, "ext": "opus"},
    {"id": "spotify", "service": "Spotify", "codec": "Vorbis", "kbps": 96, "ext": "ogg", "rate": 44100},
)
MAX_RATE = 48000       # the AAC and Vorbis encoders here refuse 96 kHz: a higher-rate song is encoded at this
OVER_GAP = 0.1         # s: samples over full scale this close together are one place
MAX_PLACES = 20
SHORT_OK = 0.05        # s: this much of the 완성본 missing from a decode is padded (codec framing); more fails
SURE = 0.1             # how much better the correlation must be at a found lag than at 0 to move the decode
TIE = 0.005            # lags matching within this share of the best are a tie (a repeating note, a period apart)
WINDOWS = 3            # loudest stretches the alignment check sums (different notes: a period's echo won't agree)
TIES = 64              # more tied peaks than this is a flat match (no evidence at all): not scored one by one
DEAD = 0.0002          # s: a peak this near 0 is the container's timing (a codec's phase moves a low tone's peak
#                        a sample or two: not a delay, and chasing it would only blur 차이 듣기, Grok)
AFCONVERT = _os.AFCONVERT        # macOS only; None elsewhere, where ffmpeg's own AAC stands in for Apple's


@lru_cache(maxsize=1)
def encoders() -> frozenset[str]:
    """The audio encoders the engine's ffmpeg has, and "afconvert" when macOS's own encoder tool is there."""
    r = _os.run([ffmpeg(), "-hide_banner", "-encoders"], capture_output=True, text=True)
    out = {parts[1] for line in r.stdout.splitlines()
           if len(parts := line.split()) >= 2 and len(parts[0]) == 6 and parts[0].startswith("A")}
    if AFCONVERT and os.access(AFCONVERT, os.X_OK):
        out.add("afconvert")
    return frozenset(out)


def recipes(preset: dict, sr: int, ch: int) -> list[tuple[str, int, list[str]]]:
    """The ways this machine can make a preset, best first: (encoder, encode rate, command with IN and OUT
    placeholders). They are tried in turn until one makes a decodable file (afconvert refuses some rates).
    AAC: Apple's own afconvert with Apple Digital Masters' settings (256 kbps constrained VBR, best quality; it
    reads the 24-bit master as it is), ffmpeg's AudioToolbox AAC (fallback), ffmpeg's AAC.
    For mono tracks (`ch == 1`), `_make` prepares an equal-power (`-3.01 dB` L/R) 32-bit float stereo WAV so
    `afconvert` runs at full float precision rather than falling back to ffmpeg `aac_at` (`s16`/`u8` only).
    When resampling (`rate != sr`), `--src-complexity bats` (CoreAudio Mastering SRC) is requested explicitly."""
    have, kbps = encoders(), preset["kbps"]
    rate = min(preset.get("rate", sr), MAX_RATE)
    ff = [ffmpeg(), "-v", "error", "-y", "-i", "IN", "-ac", "2", "-ar", str(rate)]
    out: list[tuple[str, int, list[str]]] = []
    if preset["codec"] == "AAC":
        if "afconvert" in have and AFCONVERT and ch in (1, 2):
            fmt = "aac" if rate == sr else f"aac@{rate}"
            cmd = [AFCONVERT, "IN", "-d", fmt, "-f", "m4af", "-b", str(kbps * 1000), "-q", "127", "-s", "2"]
            if rate != sr:
                cmd += ["-r", "127", "--src-complexity", "bats"]
            cmd.append("OUT")
            out.append(("afconvert", rate, cmd))
        if "aac_at" in have:
            out.append(("aac_at", rate, [*ff, "-c:a", "aac_at", "-aac_at_mode", "cvbr", "-b:a", f"{kbps}k", "OUT"]))
        if "aac" in have:
            out.append(("aac", rate, [*ff, "-c:a", "aac", "-b:a", f"{kbps}k", "OUT"]))
    elif preset["codec"] == "Opus" and "libopus" in have:
        out.append(("libopus", 48000, [*ff[:-1], "48000", "-c:a", "libopus", "-b:a", f"{kbps}k", "-vbr", "on",
                                       "OUT"]))                       # Opus is a 48 kHz codec
    elif preset["codec"] == "Vorbis" and "libvorbis" in have:
        out.append(("libvorbis", rate, [*ff, "-c:a", "libvorbis", "-b:a", f"{kbps}k", "OUT"]))
    return out


def probe(path: Path) -> dict:
    """The encoded stream's own rate and channel count, as ffmpeg reads them (what was really encoded)."""
    r = _os.run([ffmpeg(), "-hide_banner", "-i", str(path)], capture_output=True, text=True)
    m = re.search(r"Audio: [^,]+, (\d+) Hz, ([^,\n]+)", r.stderr)
    if not m:
        return {"rate": None, "channels": None}
    layout = m.group(2).strip()
    chans = {"mono": 1, "stereo": 2}.get(layout)
    if chans is None and (n := re.match(r"(\d+) channels", layout)):
        chans = int(n.group(1))
    return {"rate": int(m.group(1)), "channels": chans}


def overs(y: np.ndarray, sr: int) -> dict:
    """Samples past full scale (a decoder writing 16-bit clips them) and where: places are [start, end) seconds
    to the sample (6 decimals), samples within OVER_GAP merged; `count` places in all, the first MAX_PLACES
    listed."""
    over = np.abs(y) > 1.0
    hot = np.flatnonzero(over.any(axis=1))
    spans: list[list[int]] = []
    gap = int(OVER_GAP * sr)
    for i in hot:
        if spans and i - spans[-1][1] <= gap:
            spans[-1][1] = int(i)
        else:
            spans.append([int(i), int(i)])
    return {"samples": int(over.sum()), "count": len(spans),
            "places": [[round(a / sr, 6), round((b + 1) / sr, 6)] for a, b in spans[:MAX_PLACES]]}


def _loudest(x: np.ndarray, sr: int, win: int, margin: int, k: int = WINDOWS) -> list[int]:
    """Starts of the k loudest `win`-sample stretches that don't overlap, all channels (a quiet intro says
    nothing about timing), keeping `margin` clear at both ends."""
    if len(x) < win + 2 * margin + sr // 4:
        return [margin]
    e = (x.astype(np.float64) ** 2).sum(axis=1)
    level = sorted(((float(np.mean(e[i:i + win:4])), i) for i in range(margin, len(x) - win - margin, sr // 4)),
                   reverse=True)
    out: list[int] = []
    for _, i in level:
        if all(abs(i - j) >= win for j in out):
            out.append(i)
            if len(out) == k:
                break
    return out


def _corr(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.sum(a * b) / (np.sqrt(np.sum(a * a) * np.sum(b * b)) + 1e-12))


def offset(x: np.ndarray, y: np.ndarray, sr: int) -> tuple[int, int | None]:
    """(lag seen, lag to apply) of a decode against the 완성본, positive = late; lag to apply None: it can't be
    told. The containers carry the codec's delay (MP4 edit list, Opus pre-skip, Vorbis granules) and ffmpeg
    applies it, so the decode should already line up; cross-correlation only checks that, channel by channel
    (left and right out of phase cancel in a mix), on the three loudest stretches both have.

    A held, repeating sound matches a period away as well as in place, and no rescoring tells which period is
    meant (edges, hits and high harmonics each fooled one: Grok, Codex). So when several peaks match about as
    well as the best: 0 among them keeps the container's timing; otherwise the decode is out by an amount that
    can't be told, and it is not moved (None). A single clear peak is applied only when it correlates clearly
    better than 0."""
    max_lag = int(MAX_LAG * sr)
    both = min(len(x), len(y))
    win = min(4 * sr, both - 2 * max_lag)
    if win < sr // 20:
        return 0, 0
    pairs = []
    for at in _loudest(x[:both], sr, win, max_lag):
        a = x[at:at + win].astype(np.float64)
        seg = y[at - max_lag:at + win + max_lag].astype(np.float64)
        if len(seg) == win + 2 * max_lag:
            pairs.append((a, seg))
    if not pairs or sum(float(np.sum(a * a)) for a, _ in pairs) < 1e-12:
        return 0, 0                                  # silence says nothing about timing
    # corr[k]: y[at - max_lag + k:] against x[at:], summed over the channels and the stretches
    corr = sum(np.correlate(seg[:, c], a[:, c], mode="valid") for a, seg in pairs for c in range(a.shape[1]))
    # a note held through every stretch matches a period away as well as in place: of the peaks about as good
    # as the best, the one nearest the container's 0 (peaks, so the answer is a peak's own lag, not a point
    # on the slope of a broad one)
    best = float(corr.max())
    inner = np.flatnonzero((corr[1:-1] >= corr[:-2]) & (corr[1:-1] >= corr[2:])) + 1
    peaks = np.concatenate([[0] if corr[0] >= corr[1] else [], inner, [len(corr) - 1] if corr[-1] >= corr[-2] else []])
    peaks = peaks[corr[peaks.astype(int)] >= best - TIE * abs(best)].astype(int)
    lags = peaks - max_lag
    lag = int(lags[np.argmin(np.abs(lags))])
    dead = round(DEAD * sr)
    if abs(lag) <= dead:
        if 1 < len(peaks) <= TIES:
            # 0 ties with peaks a period away: a decode late by whole periods of a held note looks lined up.
            # A hit or a breath in those stretches tells: the normalized match of the second differences.
            # Followed only when one candidate clearly wins; a tie keeps the container's timing (Grok)
            d2 = [(np.diff(a, 2, axis=0), np.diff(seg, 2, axis=0)) for a, seg in pairs]
            groups = [[int(k) for k in peaks if abs(k - max_lag) <= dead]] + [[int(k)] for k in peaks
                                                                             if abs(k - max_lag) > dead]
            score = [max(_corr(np.concatenate([da for da, _ in d2]),
                               np.concatenate([ds[k:k + len(da)] for da, ds in d2])) for k in g) for g in groups]
            best_i = int(np.argmax(score))
            rest = [sc for i, sc in enumerate(score) if i != best_i]
            if best_i != 0 and all(score[best_i] - sc > TIE * abs(score[best_i]) for sc in rest):
                k = max(groups[best_i], key=lambda kk: corr[kk])
                return k - max_lag, k - max_lag
        return lag, 0
    if len(peaks) > 1:
        return lag, None                             # tied a period apart, 0 not among them: can't be told
    k = lag + max_lag
    a_all = np.concatenate([a for a, _ in pairs])
    c_at = _corr(a_all, np.concatenate([seg[k:k + win] for _, seg in pairs]))
    c_0 = _corr(a_all, np.concatenate([seg[max_lag:max_lag + win] for _, seg in pairs]))
    return lag, (lag if c_at - c_0 > SURE else 0)


def _peak(value) -> float | None:
    return float(value) if type(value) in (int, float) and math.isfinite(value) else None


def _peak_advice(preview: dict, master: dict) -> dict:
    settings = (master.get("inputs") or {}).get("settings") or {}
    ceiling = _peak(settings.get("ceiling", -1.0))
    if ceiling is None:
        ceiling = -1.0
    versions, peaks = [], []
    clipped = False
    for v in preview.get("versions", []):
        tp = _peak(v.get("tp"))
        versions.append({**v, "peak_margin": round(ceiling - tp, 2) if tp is not None else None})
        peaks.extend(p for p in (tp, _peak(v.get("peak_db"))) if p is not None)
        clipped |= (v.get("overs") or {}).get("samples", 0) > 0
    worst = max(peaks, default=None)
    suggested = None
    if worst is not None and (clipped or worst > ceiling):
        master_tp = _peak(preview.get("master_tp"))
        if master_tp is None:
            raw = ceiling - max(0.3, worst - ceiling + 0.1)
        else:
            raw = min(ceiling, master_tp + ceiling - worst - 0.1)
        suggested = round(min(0.0, max(-6.0, raw)), 1)
        if suggested >= ceiling:
            suggested = max(-6.0, (math.floor(ceiling * 10) - 1) / 10)
    return {**preview, "versions": versions, "suggested_ceiling": suggested}


def _status(root: Path, master_file: str | None, master: dict, *, refresh: bool = False) -> dict | None:
    path = root / "codec.json"
    c = read_json(path)
    if not c or not all((root / v["file"]).exists() for v in c.get("versions", [])):
        return None
    out_of_date = c.get("master_file") != master_file or c.get("recipe") != RECIPE
    if master.get("file") and master["file"] == c.get("master_file"):
        enriched = _peak_advice(c, master)
        if refresh and not out_of_date and enriched != c:
            write_json(path, enriched)
        c = enriched
    return {**c, "out_of_date": out_of_date}


def status(project: Project, master_file: str | None = None) -> dict | None:
    """codec.json plus `out_of_date` (made from another 완성본 file than `master_file`, by default the one in
    master.json now, or by an older recipe), or None when there is none or its audio is gone."""
    master = read_json(project.root / "master.json") or {}
    return _status(project.root, master.get("file") if master_file is None else master_file, master)


def clear(project: Project, keep: set[str] | None = None) -> None:
    """Remove the preview: codec.json, then every codec-* audio file and any half-written one (so a run that
    stopped midway leaves nothing behind). For master.build, when a new 완성본 replaces the old. With `keep`
    (the files a new preview just wrote), only the other audio goes and codec.json stays."""
    if keep is None:
        try:
            (project.root / "codec.json").unlink(missing_ok=True)
        except OSError:          # it won't go: keep the audio it names (it reads as another 완성본's anyway)
            try:
                data = read_json(project.root / "codec.json")
            except (OSError, ValueError, ProjectError):
                data = None
            versions = data.get("versions") if isinstance(data, dict) else None
            keep = (
                {v["file"] for v in versions if isinstance(v, dict) and isinstance(v.get("file"), str)}
                if isinstance(versions, list)
                else set()
            )
    gone = [f for f in project.root.glob("codec-*") if f.suffix in (".f32", ".wav") and f.name not in (keep or ())]
    for f in gone + list(project.root.glob(".codec-*.tmp")):
        try:
            f.unlink(missing_ok=True)
        except OSError:          # a file that won't go (locked, read-only) is left: the job itself is done
            pass


def build(project: Project) -> dict:
    """Encode the 완성본 with each preset, decode it back on the song's clock, measure it, and write the
    codec-<preset>-<id>.f32 files, then codec.json; the previous preview's audio goes after. Under the 완성본
    lock for the whole job, so a new 완성본 can neither replace the file midway nor be followed by this
    writing a preview of the old one. When no preset could be made, the preview there is left alone."""
    with _building(project):
        return _build(project)


def ensure(project: Project, rebuild: bool = False) -> dict:
    """The preview of the 완성본 there now, made when missing, out of date or `rebuild`: the check, the build
    and the answer under one lock, so two callers don't both encode and the answer is about that 완성본."""
    with _building(project):
        m = read_json(project.root / "master.json")
        if not m or not (project.root / m.get("file", "")).exists():
            raise ProjectError(tr("완성본을 먼저 만들어 주세요."))
        st = _status(project.root, m["file"], m, refresh=not rebuild)
        if rebuild or st is None or st["out_of_date"]:
            _build(project)
            st = _status(project.root, m["file"], m)
        return st


def _write_f32(y: np.ndarray, path: Path) -> None:
    tmp = path.with_name(f".{path.name}.tmp")
    try:
        np.ascontiguousarray(y, dtype="<f4").tofile(tmp)
        _os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)        # a full disk or an interrupt leaves no partial file
        raise


def read_f32(path: Path, channels: int) -> np.ndarray:
    """A codec-*.f32 file as (frames, channels) float32."""
    return np.fromfile(path, dtype="<f4").reshape(-1, channels)


def _make(p: dict, src: Path, tmp: Path, sr: int, ch: int, x: np.ndarray) -> tuple[dict | None, list[dict]]:
    """One preset, trying its encoders in turn: (the decode lined up with the 완성본 and what it took, or None,
    and the encoders that failed and why)."""
    n = len(x)
    tried: list[dict] = []
    af_src = src
    if ch == 1 and any(name == "afconvert" for name, _, _ in recipes(p, sr, ch)):
        af_src = tmp / f"{p['id']}-stereo-src.wav"
        if not af_src.exists():
            from .project import encode

            encode(np.repeat(x * np.float32(2 ** -0.5), 2, axis=1), af_src, sr, float32=True)
    for name, rate, cmd in recipes(p, sr, ch):
        in_path = af_src if name == "afconvert" else src
        enc = tmp / f"{p['id']}-{name}.{p['ext']}"
        try:
            r = _os.run([str(in_path) if a == "IN" else str(enc) if a == "OUT" else a for a in cmd],
                               capture_output=True)
        except OSError as e:                         # the program would not start: the next one
            tried.append({"encoder": name, "why": "failed", "detail": str(e)[-300:]})
            continue
        if r.returncode != 0 or not enc.exists():
            tried.append({"encoder": name, "why": "failed",
                          "detail": (r.stderr or r.stdout).decode("utf-8", "replace").strip()[-300:]})
            continue
        try:
            y = decode(enc, sr, ch)                # ffmpeg applies the gapless info (priming, padding)
        except subprocess.CalledProcessError as e:
            tried.append({"encoder": name, "why": "failed",
                          "detail": (e.stderr or b"").decode("utf-8", "replace").strip()[-300:]})
            continue
        seen, lag = offset(x, y, sr)
        if lag is None:                              # out by some periods of a held sound: no way to line it up
            tried.append({"encoder": name, "why": "misaligned", "detail": f"about {seen} samples, or a period off"})
            continue
        if lag > 0:
            y = y[lag:]
        # what of the 완성본 the decode does not cover (a start it lost, an end short of it) is filled with
        # silence only up to codec framing: more would hide missing audio behind zeros
        missing = max(0, -lag) + max(0, n - (len(y) + max(0, -lag)))
        if missing > int(SHORT_OK * sr):
            tried.append({"encoder": name, "why": "short", "detail": f"{missing} samples missing"})
            continue
        if lag < 0:
            y = np.concatenate([np.zeros((-lag, ch), np.float32), y])
        tail = len(y) - n                           # the encoder's end padding (or framing short of it)
        y = y[:n] if tail >= 0 else np.concatenate([y, np.zeros((-tail, ch), np.float32)])
        return {"y": y, "encoder": name, "rate": rate, "stream": probe(enc), "delay_measured": int(seen),
                "delay_applied": int(lag), "tail_trimmed": int(tail), "size_bytes": enc.stat().st_size}, tried
    return None, tried


def _build(project: Project) -> dict:
    m = read_json(project.root / "master.json")
    if not m or not (project.root / m.get("file", "")).exists():
        raise ProjectError(tr("완성본을 먼저 만들어 주세요."))
    src = project.root / m["file"]
    sr, ch = int(m["sample_rate"]), int(m["channels"])
    x = decode(src, sr, ch)
    n = len(x)
    tag = uuid.uuid4().hex[:8]
    versions: list[dict] = []
    skipped: list[dict] = []
    after = (m.get("loudness") or {}).get("after") or {}
    settings = (m.get("inputs") or {}).get("settings") or {}
    ceiling = _peak(settings.get("ceiling", -1.0))
    if ceiling is None:
        ceiling = -1.0
    prev_summary = m.get("previous_codec_summary") if isinstance(m.get("previous_codec_summary"), dict) else None
    out = {"schema_version": SCHEMA_VERSION, "recipe": RECIPE, "created": now_iso(), "master_file": m["file"],
           "master_tp": after.get("tp"), "sample_rate": sr, "channels": ch, "frames": n,
           "format": "f32le", "versions": versions, "skipped": skipped,
           **({"previous_summary": prev_summary} if prev_summary is not None else {})}
    try:
        _encode_all(project, src, sr, ch, x, tag, versions, skipped, ceiling=ceiling)
        if versions:
            out = _peak_advice(out, m)
            write_json(project.root / "codec.json", out)
    except BaseException:
        # this run's audio goes, unless the codec.json now there names it (an interrupt just after the rename)
        try:
            named = {v.get("file") for v in (read_json(project.root / "codec.json") or {}).get("versions", [])}
        except (OSError, ValueError):                # unreadable: nothing of ours was published
            named = set()
        for v in versions:
            if v["file"] not in named:
                (project.root / v["file"]).unlink(missing_ok=True)
        raise
    if not versions:
        # nothing made (every encoder missing or failing): keep whatever preview is there
        clear(project, keep={v["file"] for v in (read_json(project.root / "codec.json") or {}).get("versions", [])})
        raise ProjectError(tr("코덱 미리듣기를 만들지 못했어요: {why}", why=_reasons(skipped)))
    clear(project, keep={v["file"] for v in versions})     # the previous preview's audio
    return out


def _reasons(skipped: list[dict]) -> str:
    """The services left out, grouped by why, in the app's language."""
    words = {"encoder": "이 컴퓨터에 인코더가 없음 ({names})", "short": "소리가 짧게 돌아옴 ({names})",
             "misaligned": "시간을 맞출 수 없음 ({names})"}
    service = {p["id"]: p["service"] for p in PRESETS}
    groups: dict[str, list[str]] = {}
    for k in skipped:
        groups.setdefault(k["why"] if k["why"] in words else "failed", []).append(service.get(k["preset"], k["preset"]))
    words["failed"] = "압축 실패 ({names})"
    return ", ".join(tr(words[w], names=", ".join(n)) for w, n in groups.items())


def _encode_all(project: Project, src: Path, sr: int, ch: int, x: np.ndarray, tag: str, versions: list,
                skipped: list, *, ceiling: float = -1.0) -> None:
    """Every preset into versions (audio written) or skipped. `versions` grows as files are written, so a
    failure partway still names what to remove."""
    n = len(x)
    with tempfile.TemporaryDirectory(prefix="aftertake-codec-", ignore_cleanup_errors=True) as tmp:
        for p in PRESETS:
            made, tried = _make(p, src, Path(tmp), sr, ch, x)
            if made is None:
                whys = {t["why"] for t in tried}
                why = "encoder" if not tried else (whys.pop() if len(whys) == 1 else "failed")
                skipped.append({"preset": p["id"], "why": why, **({"tried": tried} if tried else {})})
                continue
            y = made.pop("y")
            rel = f"codec-{p['id']}-{tag}.f32"
            version = {"preset": p["id"], "service": p["service"], "codec": p["codec"], "kbps": p["kbps"], **made,
                       "file": rel, **({"tried": tried} if tried else {})}
            versions.append(version)                 # named before it exists: a stop right after still cleans it
            _write_f32(y, project.root / rel)
            lev = measure(y, sr)
            peak = float(np.abs(y).max()) if n else 0.0
            _, peak_time_s, tp_peaks = true_peak_4x_moments(y, sr, ceiling, max_count=3)
            version.update({"peak_db": round(20 * np.log10(peak), 2) if peak > 0 else None,
                            "tp": lev["tp"], "i": lev["i"], "overs": overs(y, sr),
                            **({"peak_time_s": peak_time_s} if peak_time_s is not None else {}),
                            **({"tp_peaks": tp_peaks} if tp_peaks else {})})
