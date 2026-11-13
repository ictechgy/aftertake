"""멜로디 보기: the notes of a part that sings or plays one note at a time (the vocal, the bass), measured from
its stem, for a piano-roll view. View only: nothing here changes the sound.

Pitch is found with YIN (de Cheveigné & Kawahara 2002) on each 10 ms frame of the aligned stem. A frame is
voiced when the stem is loud enough there and the pitch is clear. Voiced frames are cut into notes where the
pitch moves to another semitone and stays, or where the sound dips between syllables. Chords (piano, guitar)
are not notes one at a time and are not transcribed.

melody.json (engine-owned) holds, per part, the notes {s, e, pitch (MIDI number), cents (how far the sung
pitch sat from it)} and the contour: the measured pitch every `hop` seconds (MIDI, fractional; null where
there is no clear pitch), so the view can draw the slides and vibrato between and inside notes.
"""
from __future__ import annotations

import numpy as np

from .project import Project, decode, now_iso, read_json, write_json

HOP = 0.01                 # seconds between pitch frames
# per part: lowest and highest pitch searched (Hz), and the analysis window (s; at least two low periods)
RANGES = {"vocals": (70.0, 1100.0, 0.03), "bass": (30.0, 400.0, 0.06)}
TRACKED = ("vocals", "bass")
CLEAR = 0.2                # YIN aperiodicity: a frame clearer than this has a pitch
QUIET_DB = 35.0            # a frame this far under the part's loud level is silence
SMOOTH = 5                 # frames in the median filter over the contour
MOVE = 0.6                 # semitones from the current note before the pitch counts as moved
HOLD = 4                   # frames the moved pitch must stay before a new note starts
DIP_DB = 6.0               # a loudness dip this deep inside a run splits it (one syllable to the next)
MIN_NOTE = 0.08            # seconds: shorter notes are slides, not notes


def yin(x: np.ndarray, sr: int, fmin: float, fmax: float, window: float, hop: float = HOP):
    """Pitch (Hz, 0 where unclear), aperiodicity (0 = clean tone) and level (dB) per frame. Frame k is centred
    at k*hop seconds."""
    w = int(window * sr)
    tmin, tmax = max(2, int(sr / fmax)), int(sr / fmin) + 1
    h = int(round(hop * sr))
    size = w + tmax
    # frame k analyses x[k*h - w/2 : k*h + w/2] (and looks up to tmax beyond it for the lag)
    pad = np.pad(x.astype(np.float64), (w // 2, size))
    n = int(len(x) / h) + 1
    nfft = 1 << int(np.ceil(np.log2(2 * size)))
    f0 = np.zeros(n)
    ap = np.ones(n)
    lvl = np.full(n, -120.0)
    taus = np.arange(tmax + 1)
    for a in range(0, n, 256):
        b = min(n, a + 256)
        idx = np.arange(size)[None, :] + h * np.arange(a, b)[:, None]
        fr = pad[idx]
        fr = fr - fr.mean(axis=1, keepdims=True)
        # d(tau) = sum_j (x_j - x_{j+tau})^2 over j < w, via one FFT cross-correlation per frame
        head = np.zeros_like(fr)
        head[:, :w] = fr[:, :w]
        F = np.fft.rfft(fr, nfft)
        Fh = np.fft.rfft(head, nfft)
        r = np.fft.irfft(np.conj(Fh) * F, nfft)[:, :tmax + 1]
        sq = np.concatenate([np.zeros((len(fr), 1)), np.cumsum(fr * fr, axis=1)], axis=1)
        e0 = sq[:, w][:, None]
        et = sq[:, taus + w] - sq[:, taus]
        d = e0 + et - 2 * r
        d[:, 0] = 0
        cum = np.cumsum(d[:, 1:], axis=1) / np.arange(1, tmax + 1)
        cmnd = np.ones_like(d)
        cmnd[:, 1:] = d[:, 1:] / np.maximum(cum, 1e-12)
        lvl[a:b] = 10 * np.log10(e0[:, 0] / w + 1e-12)
        for i in range(len(fr)):
            c = cmnd[i]
            below = np.nonzero(c[tmin:] < CLEAR)[0]
            if len(below):
                t = tmin + below[0]
                while t + 1 <= tmax and c[t + 1] < c[t]:
                    t += 1
            else:
                t = tmin + int(np.argmin(c[tmin:]))
            ap[a + i] = c[t]
            if 0 < t < tmax:                      # parabolic interpolation of the dip
                y0, y1, y2 = c[t - 1], c[t], c[t + 1]
                den = y0 - 2 * y1 + y2
                t = t + (0.5 * (y0 - y2) / den if abs(den) > 1e-12 else 0.0)
            f0[a + i] = sr / t if t > 0 else 0.0
    return f0, ap, lvl


def _median(v: np.ndarray, k: int) -> np.ndarray:
    """Median filter that ignores NaN (unvoiced) frames and keeps them NaN."""
    out = v.copy()
    half = k // 2
    pad = np.pad(v, half, constant_values=np.nan)
    win = np.lib.stride_tricks.sliding_window_view(pad, k)
    ok = ~np.isnan(v)
    with np.errstate(all="ignore"):
        import warnings
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", RuntimeWarning)
            out[ok] = np.nanmedian(win[ok], axis=1)
    return out


def contour(x: np.ndarray, sr: int, part: str) -> np.ndarray:
    """MIDI pitch per HOP frame, NaN where there is no clear pitch."""
    fmin, fmax, window = RANGES.get(part, RANGES["vocals"])
    f0, ap, lvl = yin(x, sr, fmin, fmax, window)
    loud = np.percentile(lvl, 95)
    voiced = (ap < CLEAR) & (lvl > loud - QUIET_DB) & (f0 > 0)
    m = np.full(len(f0), np.nan)
    m[voiced] = 69 + 12 * np.log2(f0[voiced] / 440.0)
    # a lone frame an octave off its neighbours is a YIN octave slip, not a leap
    sm = _median(m, SMOOTH)
    slip = np.abs(m - sm) > 9
    m[slip] = m[slip] - 12 * np.round((m[slip] - sm[slip]) / 12)
    m = _median(m, SMOOTH)
    # isolated voiced frames (shorter than MIN_NOTE) are breaths and consonants
    _drop_short(m, int(MIN_NOTE / HOP))
    return m


def _runs(mask: np.ndarray) -> list[tuple[int, int]]:
    d = np.diff(np.concatenate([[0], mask.astype(int), [0]]))
    return list(zip(np.nonzero(d == 1)[0], np.nonzero(d == -1)[0]))


def _drop_short(m: np.ndarray, k: int) -> None:
    for a, b in _runs(~np.isnan(m)):
        if b - a < k:
            m[a:b] = np.nan


def notes(m: np.ndarray, lvl: np.ndarray | None = None) -> list[dict]:
    """Cut a contour into notes: a new note where the pitch settles a semitone away, or where the sound dips
    between syllables (when `lvl`, dB per frame, is given)."""
    out: list[dict] = []
    min_frames = int(round(MIN_NOTE / HOP))
    for a, b in _runs(~np.isnan(m)):
        cuts = [a]
        ref = np.median(m[a:min(b, a + HOLD)])
        k = a + 1
        while k < b:
            if abs(m[k] - ref) > MOVE and k + HOLD <= b and np.all(np.abs(m[k:k + HOLD] - ref) > MOVE) \
                    and np.ptp(m[k:k + HOLD]) < 2 * MOVE:
                cuts.append(k)
                ref = np.median(m[k:k + HOLD])
                k += HOLD
                continue
            if lvl is not None and 2 < k - cuts[-1] and k + 3 < b:
                before, after = lvl[cuts[-1]:k].max(), lvl[k:min(b, k + 30)].max()
                if lvl[k] < min(before, after) - DIP_DB and lvl[k] <= lvl[k - 1] and lvl[k] <= lvl[k + 1]:
                    cuts.append(k)
                    ref = np.median(m[k:min(b, k + HOLD)])
            # follow slow drift inside a held note
            ref = 0.9 * ref + 0.1 * m[k] if abs(m[k] - ref) <= MOVE else ref
            k += 1
        cuts.append(b)
        for s, e in zip(cuts[:-1], cuts[1:]):
            if e - s < min_frames:
                continue
            core = m[s + (e - s) // 5: e - (e - s) // 5] if e - s >= 5 else m[s:e]
            p = float(np.median(core))
            pitch = int(round(p))
            out.append({"s": round(float(s) * HOP, 2), "e": round(float(e) * HOP, 2), "pitch": pitch,
                        "cents": int(round((p - pitch) * 100))})
    return out


def track(x: np.ndarray, sr: int, part: str) -> dict:
    mono = x.mean(axis=1) if x.ndim == 2 else x
    m = contour(mono, sr, part)
    lvl = _level(mono, sr)[:len(m)]
    ns = notes(m, lvl)
    return {"notes": ns,
            "contour": [None if np.isnan(v) else round(float(v), 2) for v in m]}


def _level(x: np.ndarray, sr: int, window: float = 0.03) -> np.ndarray:
    """dB per HOP frame (frame k centred at k*HOP)."""
    h, w = int(round(HOP * sr)), int(window * sr)
    pad = np.pad(x.astype(np.float64), (w // 2, w))
    n = int(len(x) / h) + 1
    sq = np.concatenate([[0.0], np.cumsum(pad * pad)])
    starts = h * np.arange(n)
    return 10 * np.log10((sq[starts + w] - sq[starts]) / w + 1e-12)


MIDI_DIR = "midi"
NO_NOTES = ("drums", "percussion", "fx")      # parts without pitched notes to show


def to_song_time(t: float, pieces: list[dict], sr: int) -> float:
    """A time in the stem as Suno made it, moved to the song's time with the stem's alignment pieces (each
    piece was moved earlier by its `lag` samples)."""
    if not pieces:
        return t
    best = None
    for p in pieces:
        u = t - p["lag"] / sr
        if p["start"] <= u < p["end"]:
            return u
        d = min(abs(u - p["start"]), abs(u - p["end"]))
        if best is None or d < best[0]:
            best = (d, u)
    return best[1]


def midi_notes(path, pieces: list[dict], sr: int) -> list[dict]:
    """Notes of every pitched track of a Suno transcription, in song time."""
    from . import midi
    out = []
    for tr in midi.read(path):
        if tr["is_drum"]:
            continue
        for n in tr["notes"]:
            s, e = to_song_time(n["s"], pieces, sr), to_song_time(n["e"], pieces, sr)
            if e > s:
                out.append({"s": round(s, 3), "e": round(e, 3), "pitch": n["pitch"], "vel": n["vel"]})
    out.sort(key=lambda n: (n["s"], n["pitch"]))
    return out


def build(project: Project, log=print) -> dict | None:
    """Write melody.json: per stem part, its notes from Suno's MIDI transcription (midi/<part>.mid) when there
    is one, else measured from the stem for the vocal and the bass. The vocal also gets its pitch contour.
    Returns None (and removes melody.json) when no part has notes."""
    stems = read_json(project.root / "stems.json") or {}
    sr = int(project.meta["sample_rate"])
    tracks = []
    for p in stems.get("parts", []):
        part = p["part"]
        if not p.get("file") or part in NO_NOTES:
            continue
        mid = project.root / MIDI_DIR / f"{part}.mid"
        t: dict = {"part": part, "name": p["name"]}
        if mid.exists():
            t["source"] = "suno"
            t["notes"] = midi_notes(mid, p.get("pieces") or [], sr)
            if part == "vocals":                     # the sung line still shows over Suno's notes
                m = contour(decode(project.root / p["file"], sr, 1)[:, 0], sr, part)
                t["contour"] = [None if np.isnan(v) else round(float(v), 2) for v in m]
        elif part in TRACKED:
            t["source"] = "pitch"
            t.update(track(decode(project.root / p["file"], sr, 1)[:, 0], sr, part))
        else:
            continue
        if not t["notes"]:
            continue
        tracks.append(t)
        ps = [n["pitch"] for n in t["notes"]]
        how = "Suno MIDI" if t["source"] == "suno" else "음높이를 재서"
        log(f"  {p['name']}: 음표 {len(ps)}개 ({how}), {name(min(ps))}~{name(max(ps))}")
    path = project.root / "melody.json"
    if not tracks:
        if path.exists():
            path.unlink()
        return None
    data = {"schema_version": 1, "at": now_iso(), "hop": HOP, "tracks": tracks}
    write_json(path, data)
    return data


def import_midi(project: Project, folder, log=print) -> dict | None:
    """Copy Suno MIDI transcriptions of the project's stems (`<part>.mid`, e.g. vocals.mid, keyboard.mid; each
    made from the take stems.json kept) into midi/ and rebuild melody.json."""
    import shutil
    from pathlib import Path
    from . import midi
    from .project import ProjectError
    from .stems import ORDER
    stems = read_json(project.root / "stems.json") or {}
    present = {p["part"] for p in stems.get("parts", []) if p.get("file")}
    files = sorted(Path(folder).expanduser().glob("*.mid"))
    if not files:
        raise ProjectError(f"MIDI 파일이 없습니다: {folder}")
    dest = project.root / MIDI_DIR
    dest.mkdir(exist_ok=True)
    took = []
    for f in files:
        part = f.stem.split("-")[0].lower().replace(" ", "_")
        if part not in ORDER:
            raise ProjectError(f"파일 이름에서 악기를 알 수 없습니다: {f.name} (vocals.mid, keyboard.mid …)")
        if part not in present:
            raise ProjectError(f"{f.name}: 이 프로젝트의 악기별 소리에 {part}가 없습니다")
        try:
            midi.read(f)                            # refuse a broken file before copying it
        except (midi.MidiError, IndexError) as e:
            raise ProjectError(f"{f.name}: MIDI 파일을 읽지 못했습니다 ({e})") from e
        tmp = dest / f".{part}.mid.tmp"
        shutil.copyfile(f, tmp)
        tmp.replace(dest / f"{part}.mid")
        took.append(part)
    log(f"MIDI {len(took)}개: {', '.join(took)}")
    return build(project, log)


NAMES = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]


def name(pitch: int) -> str:
    return f"{NAMES[pitch % 12]}{pitch // 12 - 1}"
