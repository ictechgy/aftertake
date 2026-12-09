"""채보: the notes of chord instruments (piano, guitar, strings, synth) and of a hummed tune, with Spotify's Basic
Pitch (Bittner et al., ICASSP 2022) run straight from its ONNX export `nmp.onnx` (models "basic-pitch-onnx",
Apache-2.0, Copyright 2022 Spotify AB) on onnxruntime and NumPy. The PyPI `basic-pitch` package is not used (it
does not install on macOS Python 3.12); its windowing, output unwrapping, frame times and note creation are
ported here from basic_pitch/inference.py and basic_pitch/note_creation.py (Apache-2.0).

- `transcribe_audio`: notes [{s, e, pitch, vel, cents}] of any audio, polyphonic.
- `transcribe_stems`: notes of a project's instrument stems, kept as song-clock `midi/<part>.mid` (manifest
  source "basic-pitch") and merged into melody.json; the other tracks (the vocal above all) stay as they are.
- `hum_to_beat`: a hummed or sung tune -> tempo, key and one chord per bar, in the form `beat.create_beat` takes
  (`beat_args`), so a hum becomes a beat sketch to build a song on.
"""
from __future__ import annotations

from pathlib import Path

import numpy as np

from . import melody
from .project import Project, ProjectError, decode, now_iso, read_json, safe_project_path, write_json

BP_SR = 22050                    # Basic Pitch listens at 22.05 kHz ...
BP_HOP = 256                     # ... and makes a frame every 256 samples
BP_WINDOW = 2 * BP_SR - BP_HOP   # 43844 samples (about 2 s) per model call
BP_FPS = BP_SR // BP_HOP         # 86: upstream's ANNOTATIONS_FPS (an integer there too)
BP_FRAMES = BP_FPS * 2           # 172 output frames per window
BP_OVERLAP_FRAMES = 30           # frames shared by neighbouring windows (half dropped at each side)
BP_OVERLAP = BP_OVERLAP_FRAMES * BP_HOP
BP_STRIDE = BP_WINDOW - BP_OVERLAP
BP_NOTES = 88                    # note and onset bins: MIDI 21 (A0) .. 108 (C8)
BP_CONTOUR_BINS = 264            # contour bins: a third of a semitone each from A0
MIDI_LO, MIDI_HI = 21, 108
ENERGY_TOL = 11                  # frames under the frame threshold before a note ends

STEM_PARTS = ("keyboard", "guitar", "strings", "synth", "other", "bass")   # transcribe_stems' default
SKIP_PARTS = ("vocals",)         # the vocal's notes come from its own pitch line (or the user's MIDI)
GM_PROGRAM = {"keyboard": 0, "guitar": 25, "strings": 48, "synth": 81, "other": 0, "bass": 33}
TRACK_NAME = {"keyboard": "Keyboard", "guitar": "Guitar", "strings": "Strings", "synth": "Synth",
              "other": "Other", "bass": "Bass"}

HUM_SR = 44100
TEMPO_SEARCH = (60.0, 180.0)     # bpm searched for a hum
DEFAULT_TEMPO = 90.0             # too few notes to hear a beat
MAX_BARS = 64
SECTION_BARS = 8                 # a beat section holds at most 8 chords
# Krumhansl-Kessler key profiles (C major / C minor)
KK_MAJOR = np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88])
KK_MINOR = np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17])
# the chords a songwriter reaches for first, per scale step (the app's BeatDocument.diatonic)
DIATONIC = {
    "major": [(0, ("maj7", "maj9", "")), (2, ("m7", "m9", "m")), (4, ("m7", "m")), (5, ("maj7", "maj9", "")),
              (7, ("7", "13", "")), (9, ("m7", "m9", "m")), (11, ("m7b5", "dim"))],
    "minor": [(0, ("m7", "m9", "m")), (2, ("m7b5", "dim")), (3, ("maj7", "maj9", "")), (5, ("m7", "m9", "m")),
              (7, ("7", "m7", "m")), (8, ("maj7", "maj9", "")), (10, ("7", "13", ""))],
}
PROGRESSION_SLACK = 0.1          # per bar: a known progression wins if it fits nearly as well as bar-by-bar picks
BEAT_WEIGHT = (2.0, 1.0, 1.5, 1.0)   # beats of a 4/4 bar: the downbeat, then beat 3, count most for the chord
EXTENSION_WEIGHT = 0.4           # a 7th/9th/13th in the melody supports its chord less than a triad tone


# --- Basic Pitch ------------------------------------------------------------------------------------------------

def _open_session(allow_download: bool):
    return melody.ort_session("basic-pitch-onnx", allow_download=allow_download, what="Basic Pitch 채보")


def basic_pitch_ready(allow_download: bool = False) -> bool:
    """Whether Basic Pitch can run here without asking: onnxruntime installed and the model cached (or allowed
    to be fetched)."""
    if not melody.onnxruntime_importable():
        return False
    if allow_download:
        return True
    from . import models
    try:
        return bool(models.model_status("basic-pitch-onnx")["cached"])
    except ProjectError:
        return False


def _windows(y: np.ndarray):
    """Upstream's windows: half an overlap of silence first, then BP_WINDOW samples every BP_STRIDE."""
    padded = np.concatenate([np.zeros(BP_OVERLAP // 2, np.float32), np.asarray(y, np.float32)])
    for i in range(0, len(padded), BP_STRIDE):
        w = padded[i:i + BP_WINDOW]
        if len(w) < BP_WINDOW:
            w = np.pad(w, (0, BP_WINDOW - len(w)))
        yield w


def _feed(inp, w: np.ndarray) -> np.ndarray:
    shape = list(getattr(inp, "shape", None) or [])
    return w[None, :] if len(shape) == 2 else w[None, :, None]


def _split_outputs(session, outs) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """(note, onset, contour) of one call, told apart by their bins (contour 264) and, for note/onset, by
    their names (upstream reads StatefulPartitionedCall:1 as note and :2 as onset), else their order."""
    try:
        names = [str(o.name) for o in session.get_outputs()]
    except Exception:  # noqa: BLE001 - a session without output metadata
        names = []
    names += [""] * (len(outs) - len(names))
    contour, pitched = None, []
    for nm, a in zip(names, outs):
        a = np.asarray(a)
        if a.shape[-1] == BP_CONTOUR_BINS:
            contour = a
        elif a.shape[-1] == BP_NOTES:
            pitched.append((nm.lower(), a))
    if contour is None or len(pitched) != 2:
        raise ProjectError(f"Basic Pitch 출력 모양을 알 수 없어요: {[np.shape(o) for o in outs]}")
    by: dict[str, np.ndarray] = {}
    for nm, a in pitched:
        if nm.endswith(":2") or "onset" in nm:
            by.setdefault("onset", a)
        elif nm.endswith(":1") or "note" in nm or "frame" in nm:
            by.setdefault("note", a)
    if len(by) != 2:
        by = {"note": pitched[0][1], "onset": pitched[1][1]}
    return by["note"], by["onset"], contour


def _unwrap(chunks: list[np.ndarray], n_samples: int) -> np.ndarray:
    """Windows' outputs as one (frames, bins) matrix: half the overlap dropped at each window's ends, cut to
    the audio's own length (upstream's unwrap_output)."""
    a = np.concatenate([np.asarray(c).reshape(-1, c.shape[-2], c.shape[-1]) for c in chunks], axis=0)
    half = BP_OVERLAP_FRAMES // 2
    if half > 0:
        a = a[:, half:-half, :]
    a = a.reshape(-1, a.shape[-1])
    return a[:int(np.floor(n_samples * (BP_FPS / BP_SR)))]


def _frame_times(n: int) -> np.ndarray:
    """Seconds of each unwrapped frame (upstream's model_frames_to_time, with its per-window correction)."""
    k = np.arange(n)
    offset = (BP_HOP / BP_SR) * (BP_FRAMES - BP_WINDOW / BP_HOP) + 0.0018
    return k * BP_HOP / BP_SR - offset * np.floor(k / BP_FRAMES)


def infer(audio22k: np.ndarray, session) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """(note, onset, contour) activations per frame of 22.05 kHz mono audio."""
    inp = session.get_inputs()[0]
    notes, onsets, contours = [], [], []
    for w in _windows(audio22k):
        outs = session.run(None, {inp.name: _feed(inp, w)})
        nt, on, ct = _split_outputs(session, outs)
        notes.append(nt)
        onsets.append(on)
        contours.append(ct)
    n = len(audio22k)
    return _unwrap(notes, n), _unwrap(onsets, n), _unwrap(contours, n)


def _inferred_onsets(onsets: np.ndarray, frames: np.ndarray, n_diff: int = 2) -> np.ndarray:
    """Predicted onsets, raised where the note activation jumps up (upstream's get_infered_onsets)."""
    diffs = []
    for n in range(1, n_diff + 1):
        app = np.concatenate([np.zeros((n, frames.shape[1])), frames])
        diffs.append(app[n:, :] - app[:-n, :])
    fd = np.min(diffs, axis=0)
    fd[fd < 0] = 0
    fd[:n_diff, :] = 0
    top = np.max(fd) if fd.size else 0.0
    if top <= 0:
        return onsets
    fd = np.max(onsets) * fd / top
    return np.maximum(onsets, fd)


def note_events(frames: np.ndarray, onsets: np.ndarray, onset_thresh: float, frame_thresh: float,
                min_frames: int, *, infer_onsets: bool = True, melodia_trick: bool = True,
                energy_tol: int = ENERGY_TOL) -> list[tuple[int, int, int, float]]:
    """(start frame, end frame, MIDI pitch, amplitude) notes: from each onset peak while the note activation
    holds, then (the melodia trick) from the strongest activation left, both ways (upstream's
    output_to_notes_polyphonic)."""
    frames = np.asarray(frames, dtype=np.float64)
    onsets = np.asarray(onsets, dtype=np.float64)
    n_frames = frames.shape[0]
    if n_frames == 0:
        return []
    top = frames.shape[1] - 1
    if infer_onsets:
        onsets = _inferred_onsets(onsets, frames)
    peaks = np.zeros(onsets.shape, dtype=bool)
    if n_frames > 2:
        peaks[1:-1] = (onsets[1:-1] > onsets[:-2]) & (onsets[1:-1] > onsets[2:])
    t_idx, f_idx = np.nonzero(peaks & (onsets >= onset_thresh))
    remaining = frames.copy()
    events = []
    for start, f in zip(t_idx[::-1], f_idx[::-1]):            # backwards in time
        if start >= n_frames - 1:
            continue
        i, k = start + 1, 0
        while i < n_frames - 1 and k < energy_tol:
            k = k + 1 if remaining[i, f] < frame_thresh else 0
            i += 1
        i -= k
        if i - start <= min_frames:
            continue
        remaining[start:i, max(0, f - 1):min(top, f + 1) + 1] = 0
        events.append((int(start), int(i), int(f) + MIDI_LO, float(np.mean(frames[start:i, f]))))
    if melodia_trick:
        while remaining.size and np.max(remaining) > frame_thresh:
            mid, f = np.unravel_index(np.argmax(remaining), remaining.shape)
            remaining[mid, f] = 0
            band = slice(max(0, f - 1), min(top, f + 1) + 1)
            i, k = mid + 1, 0
            while i < n_frames - 1 and k < energy_tol:
                k = k + 1 if remaining[i, f] < frame_thresh else 0
                remaining[i, band] = 0
                i += 1
            end = i - 1 - k
            i, k = mid - 1, 0
            while i > 0 and k < energy_tol:
                k = k + 1 if remaining[i, f] < frame_thresh else 0
                remaining[i, band] = 0
                i -= 1
            start = i + 1 + k
            if end - start <= min_frames:
                continue
            events.append((int(start), int(end), int(f) + MIDI_LO, float(np.mean(frames[start:end, f]))))
    return events


def _cents(contour: np.ndarray, s: int, e: int, pitch: int, tol: int = 25) -> int:
    """How far the note sat from its pitch: the mean of upstream's pitch bends (contour peak near the note,
    weighted by a Gaussian around it, in thirds of a semitone) in cents, within ±50."""
    if e <= s or contour.size == 0:
        return 0
    n_bins = contour.shape[1]
    gauss = np.exp(-0.5 * ((np.arange(2 * tol + 1) - tol) / 5.0) ** 2)
    fidx = int(round(3 * (pitch - MIDI_LO)))
    lo, hi = max(fidx - tol, 0), min(n_bins, fidx + tol + 1)
    if hi <= lo:
        return 0
    g = gauss[max(0, tol - fidx):max(0, tol - fidx) + (hi - lo)]
    sub = contour[s:e, lo:hi] * g
    bends = np.argmax(sub, axis=1) - (fidx - lo)
    return int(np.clip(round(float(np.mean(bends)) * 100 / 3), -50, 50))


def _merge(notes: list[dict]) -> list[dict]:
    """One note where the same pitch was found twice over overlapping frames; then in time order."""
    out: list[dict] = []
    for n in sorted(notes, key=lambda n: (n["pitch"], n["s"], n["e"])):
        prev = out[-1] if out else None
        if prev and prev["pitch"] == n["pitch"] and n["s"] < prev["e"] - 1e-6:
            if n["e"] - n["s"] > prev["e"] - prev["s"]:
                prev["cents"] = n["cents"]
            prev["e"] = max(prev["e"], n["e"])
            prev["vel"] = max(prev["vel"], n["vel"])
            continue
        out.append(dict(n))
    out.sort(key=lambda n: (n["s"], n["pitch"]))
    return out


def transcribe_audio(audio: np.ndarray, sr: int, *, allow_download: bool = True, onset_thresh: float = 0.5,
                     frame_thresh: float = 0.3, min_note_len: float = 0.06, _session=None) -> list[dict]:
    """Notes of any audio with Basic Pitch: [{s, e (seconds), pitch (MIDI 21..108), vel (1..127), cents}] in
    time order. `min_note_len` in seconds; the thresholds are upstream's (onset 0.5, frame 0.3)."""
    x = np.asarray(audio, dtype=np.float64)
    mono = x.mean(axis=1) if x.ndim == 2 else x.reshape(-1)
    y = melody.resample(mono, sr, BP_SR).astype(np.float32)
    session = _session if _session is not None else _open_session(allow_download)
    note, onset, contour = infer(y, session)
    min_frames = int(round(min_note_len * BP_SR / BP_HOP))
    events = note_events(note, onset, onset_thresh, frame_thresh, min_frames)
    times = _frame_times(len(note) + 1)
    out = []
    for s, e, pitch, amp in events:
        p = int(np.clip(pitch, MIDI_LO, MIDI_HI))
        ts, te = max(0.0, float(times[s])), float(times[min(e, len(times) - 1)])
        if te <= ts:
            continue
        out.append({"s": round(ts, 3), "e": round(te, 3), "pitch": p,
                    "vel": int(np.clip(round(127 * amp), 1, 127)), "cents": _cents(contour, s, e, pitch)})
    return _merge(out)


# --- stems -> midi/<part>.mid + melody.json ---------------------------------------------------------------------

def write_notes_midi(notes: list[dict], path: Path, *, program: int = 0, name: str = "") -> Path:
    """Notes (song seconds) as a one-track SMF at 120 bpm, 480 ticks a beat (about 1 ms a tick)."""
    import mido

    from .midi import _save_mid_atomic
    tps = 960                                            # ticks per second at 120 bpm, 480 per beat
    mid = mido.MidiFile(type=1, ticks_per_beat=480)
    head = mido.MidiTrack()
    head.append(mido.MetaMessage("set_tempo", tempo=500000, time=0))
    head.append(mido.MetaMessage("end_of_track", time=0))
    mid.tracks.append(head)
    tr = mido.MidiTrack()
    if name:
        tr.append(mido.MetaMessage("track_name", name=name, time=0))
    tr.append(mido.Message("program_change", channel=0, program=int(program) & 0x7F, time=0))
    ev = []
    for n in notes:
        s = max(0, int(round(float(n["s"]) * tps)))
        e = max(s + 1, int(round(float(n["e"]) * tps)))
        p = int(np.clip(int(n["pitch"]), 0, 127))
        v = int(np.clip(int(n.get("vel", 100)), 1, 127))
        ev.append((s, 1, mido.Message("note_on", channel=0, note=p, velocity=v)))
        ev.append((e, 0, mido.Message("note_off", channel=0, note=p, velocity=0)))
    last = 0
    for tick, _, msg in sorted(ev, key=lambda x: (x[0], x[1])):      # an end before a start on the same tick
        msg.time = tick - last
        last = tick
        tr.append(msg)
    tr.append(mido.MetaMessage("end_of_track", time=0))
    mid.tracks.append(tr)
    return _save_mid_atomic(mid, Path(path))


def _transcribe_stem_batch(project: Project, parts: list[str], *, allow_download: bool,
                           overwrite_midi: bool, _session, log) -> tuple[list[tuple[str, dict, list[dict]]], dict]:
    stems = read_json(project.root / "stems.json") or {}
    present = {p["part"]: p for p in stems.get("parts", []) if p.get("file")}
    todo = []
    for part in parts:
        if part in SKIP_PARTS or part in melody.NO_NOTES:
            log(f"  {melody._PART_NAMES.get(part, part)}: Basic Pitch로 채보하지 않아요")
            continue
        if part not in present:
            continue
        if (project.root / melody.MIDI_DIR / f"{part}.mid").exists() and not overwrite_midi:
            continue
        todo.append(part)
    if not todo:
        return [], stems
    session = _session if _session is not None else _open_session(allow_download)
    results: list[tuple[str, dict, list[dict]]] = []
    for part in todo:
        x = decode(project.root / present[part]["file"], BP_SR, 1)[:, 0]
        ns = transcribe_audio(x, BP_SR, allow_download=allow_download, _session=session)
        results.append((part, present[part], ns))
    return results, stems


def _publish_stem_midi(project: Project, results: list[tuple[str, dict, list[dict]]], stems: dict,
                       *, merge_melody: bool, log) -> tuple[list[str], dict | None]:
    if not results:
        path = project.root / "melody.json"
        old = read_json(path, None) if merge_melody else None
        return [], (old if isinstance(old, dict) and isinstance(old.get("tracks"), list) else None)
    with project.lock():
        safe_project_path(project.root, melody.MIDI_DIR)
        manifest = melody._read_midi_manifest(project)
        cur_stems = read_json(project.root / "stems.json") or stems
        done: list[str] = []
        for part, entry, ns in results:
            dest = safe_project_path(project.root, f"{melody.MIDI_DIR}/{part}.mid", allowed_subdirs=(melody.MIDI_DIR,))
            write_notes_midi(ns, dest, program=GM_PROGRAM.get(part, 0), name=TRACK_NAME.get(part, part))
            manifest["files"][f"{part}.mid"] = {"clock": "song", "source": "basic-pitch",
                                                "stem_at": cur_stems.get("at"), "pieces": []}
            done.append(part)
            log(f"  {entry.get('name', part)}: Basic Pitch 채보 음표 {len(ns)}개")
        melody._write_midi_manifest(project, manifest)
        if not merge_melody:
            return done, None
        path = project.root / "melody.json"
        old = read_json(path, None)
        data = old if isinstance(old, dict) and isinstance(old.get("tracks"), list) else None
        names = {p["part"]: p.get("name") or melody._PART_NAMES.get(p["part"], p["part"]) for p in cur_stems.get("parts", [])}
        sr = int(project.meta["sample_rate"])
        fresh = []
        for part in done:
            mid_p = safe_project_path(project.root, f"{melody.MIDI_DIR}/{part}.mid", allowed_subdirs=(melody.MIDI_DIR,))
            ns_mid = melody.midi_notes(mid_p, [], sr)
            if ns_mid:
                fresh.append({"part": part, "name": names.get(part, part), "source": "basic-pitch", "notes": ns_mid})
        data = data or {"schema_version": 1, "hop": melody.HOP, "tracks": []}
        tracks = [t for t in data["tracks"] if t.get("part") not in done] + fresh
        order = {p["part"]: i for i, p in enumerate(cur_stems.get("parts", []))}
        tracks.sort(key=lambda t: order.get(t.get("part"), len(order)))
        if not tracks:
            if path.exists():
                path.unlink()
            return done, None
        data.update({"schema_version": data.get("schema_version", 1), "at": now_iso(),
                     "hop": data.get("hop", melody.HOP), "tracks": tracks})
        write_json(path, data)
        return done, data


def write_stem_midi(project: Project, parts: list[str], *, allow_download: bool = True,
                    overwrite_midi: bool = False, _session=None, log=print) -> list[str]:
    """Transcribe the named stem parts that have no `midi/<part>.mid` (or all of them, `overwrite_midi`) into
    song-clock MIDI files (manifest source "basic-pitch"). The vocal and the drum-like parts are skipped.
    Returns the parts written."""
    results, stems = _transcribe_stem_batch(
        project, parts, allow_download=allow_download, overwrite_midi=overwrite_midi, _session=_session, log=log
    )
    done, _ = _publish_stem_midi(project, results, stems, merge_melody=False, log=log)
    return done


def transcribe_stems(project: Project, parts: list[str] | None = None, *, allow_download: bool = True,
                     overwrite_midi: bool = False, _session=None, log=print) -> dict | None:
    """Notes of the project's instrument stems (default STEM_PARTS; never the vocal) with Basic Pitch, kept as
    `midi/<part>.mid` and merged into melody.json: the transcribed parts' tracks (source "basic-pitch") are
    replaced or added in stem order; every other track stays as it is. Returns melody.json's data (None when
    it has no track)."""
    want = list(parts) if parts is not None else list(STEM_PARTS)
    results, stems = _transcribe_stem_batch(
        project, want, allow_download=allow_download, overwrite_midi=overwrite_midi, _session=_session, log=log
    )
    _, data = _publish_stem_midi(project, results, stems, merge_melody=True, log=log)
    return data


# --- hum -> beat ------------------------------------------------------------------------------------------------

def _weight(n: dict) -> float:
    v = n.get("vel")
    return float(n["e"] - n["s"]) * (float(v) / 127.0 if isinstance(v, (int, float)) and v > 0 else 1.0)


def estimate_tempo(notes: list[dict], lo: float = TEMPO_SEARCH[0], hi: float = TEMPO_SEARCH[1]) -> float:
    """Beats per minute from the note starts: the autocorrelation of their pulse train (and of twice the beat),
    over lo..hi bpm, with a mild preference for 110 bpm (between half and double time)."""
    onsets = sorted(float(n["s"]) for n in notes)
    starts: list[float] = []
    for t in onsets:                                     # the notes of one chord start once
        if not starts or t - starts[-1] > 0.05:
            starts.append(t)
    if len(starts) < 3:
        return DEFAULT_TEMPO
    fps = 100
    n = int((starts[-1] - starts[0]) * fps) + 1 + int(2.5 * fps)
    env = np.zeros(n)
    for t in starts:
        env[int(round((t - starts[0]) * fps))] += 1.0
    k = np.arange(-6, 7)
    env = np.convolve(env, np.exp(-0.5 * (k / 2.0) ** 2), mode="same")
    spec = np.fft.rfft(env, 2 * n)
    ac = np.fft.irfft(np.abs(spec) ** 2, 2 * n)[:n]
    ac = ac / np.maximum(n - np.arange(n), 1)           # as many pairs at every lag
    bpms = np.arange(lo, hi + 0.25, 0.5)
    lags = np.arange(n)

    def at(lag):
        return np.interp(lag, lags, ac, right=0.0)

    score = (at(60 * fps / bpms) + 0.5 * at(120 * fps / bpms)) * np.exp(-0.5 * (np.log2(bpms / 110.0) / 0.8) ** 2)
    if not np.any(score > 0):
        return DEFAULT_TEMPO
    return float(round(bpms[int(np.argmax(score))]))


def _pc_hist(notes: list[dict]) -> np.ndarray:
    h = np.zeros(12)
    for n in notes:
        h[int(n["pitch"]) % 12] += _weight(n)
    return h


def estimate_key(notes: list[dict]) -> dict:
    """{root 0..11, mode major|minor}: the Krumhansl-Kessler profile that best correlates with the notes'
    duration-weighted pitch classes."""
    h = _pc_hist(notes)
    if h.sum() <= 0 or np.ptp(h) == 0:
        return {"root": 0, "mode": "major"}
    best = (-np.inf, 0, "major")
    for mode, prof in (("major", KK_MAJOR), ("minor", KK_MINOR)):
        for r in range(12):
            c = float(np.corrcoef(h, np.roll(prof, r))[0, 1])
            if np.isfinite(c) and c > best[0] + 1e-12:
                best = (c, r, mode)
    return {"root": best[1], "mode": best[2]}


def _chord_pcs(root: int, quality: str) -> set[int]:
    from .midi import _CHORD_INTERVALS
    return {(root + i) % 12 for i in _CHORD_INTERVALS[quality]}


def _chord_fit(root: int, quality: str, w: np.ndarray) -> float:
    """How well a chord carries a bar's pitch classes `w` (summing to 1): its triad tones in, its colour tones
    (7th, 9th, 13th) in at EXTENSION_WEIGHT, the root counted a little more, tones outside it against, and a
    small cost per colour tone (so a 9th chord does not win only by holding every note of the bar)."""
    from .midi import _CHORD_INTERVALS
    core = {(root + i) % 12 for i in _CHORD_INTERVALS[quality] if i % 12 in (0, 3, 4, 6, 7)}
    ext = _chord_pcs(root, quality) - core
    inside = float(sum(w[p] for p in core))
    colour = float(sum(w[p] for p in ext))
    return (inside + EXTENSION_WEIGHT * colour + 0.3 * float(w[root % 12])
            - 0.7 * (1.0 - inside - colour) - 0.03 * len(ext))


def _bar_chroma(notes: list[dict], t0: float, bar: float, n_bars: int) -> np.ndarray:
    """Pitch-class weight per bar: each note's time in each beat of the bar, the beats weighted BEAT_WEIGHT
    (a note on the downbeat says more about the chord than a passing one)."""
    W = np.zeros((n_bars, 12))
    beat = bar / len(BEAT_WEIGHT)
    for n in notes:
        wt = _weight(n) / max(float(n["e"] - n["s"]), 1e-9)
        for b in range(max(0, int((n["s"] - t0) // bar)), min(n_bars, int((n["e"] - t0) // bar) + 1)):
            for j, bw in enumerate(BEAT_WEIGHT):
                a = t0 + b * bar + j * beat
                ov = min(a + beat, n["e"]) - max(a, n["s"])
                if ov > 0:
                    W[b, int(n["pitch"]) % 12] += ov * wt * bw
    return W


def choose_chords(notes: list[dict], key: dict, t0: float, bar: float, n_bars: int) -> list[tuple[int, str]]:
    """(root, quality) per bar: the best-fitting diatonic chord of each bar (a bar without notes keeps the last
    chord), unless one of beat.PROGRESSIONS in the key's mode, looped from its best starting chord, fits nearly
    as well over the hummed bars (PROGRESSION_SLACK a bar)."""
    from .beat import MOODS, PROGRESSIONS
    root, mode = int(key["root"]) % 12, key["mode"]
    W = _bar_chroma(notes, t0, bar, n_bars)
    tot = W.sum(axis=1)
    sung = tot > 0
    Wn = W / np.maximum(tot, 1e-12)[:, None]
    cands = [((root + step) % 12, q) for step, qs in DIATONIC[mode] for q in qs]
    tonic = (root, "m" if mode == "minor" else "")
    picks: list[tuple[int, str]] = []
    greedy = 0.0
    for b in range(n_bars):
        if not sung[b]:
            picks.append(picks[-1] if picks else tonic)
            continue
        fits = [(_chord_fit(r, q, Wn[b]), -i, (r, q)) for i, (r, q) in enumerate(cands)]
        f, _, c = max(fits)
        picks.append(c)
        greedy += f
    want_minor = mode == "minor"
    best = None
    for mood, (is_minor, prog_id) in MOODS.items():
        if is_minor != want_minor:
            continue
        prog = [((root + off) % 12, q) for off, q in PROGRESSIONS[prog_id]]
        for rot in range(len(prog)):
            seq = [prog[(b + rot) % len(prog)] for b in range(n_bars)]
            total = sum(_chord_fit(r, q, Wn[b]) for b, (r, q) in enumerate(seq) if sung[b])
            if best is None or total > best[0] + 1e-12:
                best = (total, seq)
    if best is not None and best[0] >= greedy - PROGRESSION_SLACK * int(sung.sum()):
        return best[1]
    return picks


def hum_to_beat(audio_path: str | Path, title: str | None = None, *, tempo: float | None = None,
                allow_download: bool = False, _session=None) -> dict:
    """A beat sketch from a hummed or sung tune: its notes (Basic Pitch when it can run, else the pitch line:
    SwiftF0 when installed, else YIN), tempo (or `tempo`), key, and one chord per bar from the bar's notes.
    Returns {title, tempo, key, bars, chords, notes, sections, start (where bar 1 starts in the file),
    algorithm, beat_args}: `beat.create_beat(**result["beat_args"])` makes the beat project."""
    from .beat import TEMPO_RANGE, _format_chord, _prefers_flats
    path = Path(audio_path).expanduser()
    if not path.is_file():
        raise ProjectError(f"허밍 파일을 찾지 못했어요: {path}")
    if tempo is not None:
        if type(tempo) not in (int, float) or not TEMPO_RANGE[0] <= float(tempo) <= TEMPO_RANGE[1]:
            raise ProjectError(f"tempo는 {TEMPO_RANGE[0]:.0f}–{TEMPO_RANGE[1]:.0f} 사이 숫자로 주세요")
    x = decode(path, HUM_SR, 1)[:, 0]
    if len(x) < HUM_SR // 2:
        raise ProjectError("허밍이 너무 짧아요 (0.5초 이상)")
    if _session is not None or basic_pitch_ready(allow_download):
        notes = transcribe_audio(x, HUM_SR, allow_download=allow_download, _session=_session)
        algorithm = "basic-pitch"
    else:
        tr = melody.track(x, HUM_SR, "vocals", backend="auto")
        notes, algorithm = tr["notes"], tr["algorithm"]
    if not notes:
        raise ProjectError("허밍에서 음을 찾지 못했어요. 조용한 곳에서 또렷하게 다시 녹음해 보세요")
    bpm = float(tempo) if tempo is not None else estimate_tempo(notes)
    key = estimate_key(notes)
    bar = 4 * 60.0 / bpm
    t0 = min(float(n["s"]) for n in notes)
    end = max(float(n["e"]) for n in notes)
    n_bars = int(max(1, min(MAX_BARS, int(np.ceil((end - t0) / bar - 0.15)))))
    flats = _prefers_flats(key["root"], key["mode"])
    chords = [_format_chord(r, q, flats) for r, q in choose_chords(notes, key, t0, bar, n_bars)]
    many = n_bars > SECTION_BARS
    sections = [{"name": f"허밍 {i + 1}" if many else "허밍", "bars": len(chords[a:a + SECTION_BARS]),
                 "chords": chords[a:a + SECTION_BARS], "energy": "normal"}
                for i, a in enumerate(range(0, n_bars, SECTION_BARS))]
    name = (title or f"{path.stem} 허밍").strip() or "허밍 비트"
    tempo_out = round(bpm, 1)
    return {"title": name, "tempo": tempo_out, "key": dict(key), "bars": n_bars, "chords": chords,
            "notes": notes, "sections": sections, "start": round(t0, 3), "algorithm": algorithm,
            "beat_args": {"title": name, "tempo": tempo_out, "key": dict(key),
                          "sections": [dict(s, chords=list(s["chords"])) for s in sections]}}
