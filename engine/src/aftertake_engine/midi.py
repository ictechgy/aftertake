"""Standard MIDI File reader, multi-track GM splitter, and Beat MIDI writer."""
from __future__ import annotations

import os
import re
import tempfile
from pathlib import Path

import mido

class MidiError(ValueError):
    pass


def _vlq(data: bytes, i: int) -> tuple[int, int]:
    v = 0
    for _ in range(4):
        b = data[i]
        i += 1
        v = (v << 7) | (b & 0x7F)
        if not b & 0x80:
            return v, i
    raise MidiError("bad variable-length number")


def _events(trk: bytes):
    """(tick, kind, payload) for each event: kind 'on'/'off' (channel, pitch, vel), 'tempo' (us per quarter),
    'program' (channel, program), 'name' (text)."""
    i, tick, status = 0, 0, 0
    while i < len(trk):
        dt, i = _vlq(trk, i)
        tick += dt
        b = trk[i]
        if b & 0x80:
            status = b
            i += 1
        elif not status:
            raise MidiError("running status without a status byte")
        if status == 0xFF:
            kind = trk[i]
            n, i = _vlq(trk, i + 1)
            body = trk[i:i + n]
            i += n
            if kind == 0x51 and n == 3:
                yield tick, "tempo", int.from_bytes(body, "big")
            elif kind == 0x03:
                yield tick, "name", body.decode("utf-8", "replace")
            elif kind == 0x2F:
                yield tick, "end", None
                return
            status = 0                     # meta and sysex events cancel running status
        elif status in (0xF0, 0xF7):
            n, i = _vlq(trk, i)
            i += n
            status = 0
        else:
            hi, ch = status & 0xF0, status & 0x0F
            if hi in (0xC0, 0xD0):
                a = trk[i]
                i += 1
                if hi == 0xC0:
                    yield tick, "program", (ch, a)
            else:
                a, v = trk[i], trk[i + 1]
                i += 2
                if hi == 0x90 and v > 0:
                    yield tick, "on", (ch, a, v)
                elif hi == 0x80 or (hi == 0x90 and v == 0):
                    yield tick, "off", (ch, a, v)


def read(path: str | Path) -> list[dict]:
    """[{name, program, is_drum, notes: [{s, e, pitch, vel}]}] for each track that has notes."""
    data = Path(path).read_bytes()
    if data[:4] != b"MThd":
        raise MidiError("not a MIDI file")
    hlen = int.from_bytes(data[4:8], "big")
    fmt, ntrk, div = (int.from_bytes(data[8 + 2 * k:10 + 2 * k], "big") for k in range(3))
    if fmt not in (0, 1):
        raise MidiError(f"MIDI format {fmt} is not supported")
    if div & 0x8000:
        raise MidiError("SMPTE time division is not supported")
    i = 8 + hlen
    tracks = []
    for _ in range(ntrk):
        if data[i:i + 4] != b"MTrk":
            raise MidiError("missing track chunk")
        n = int.from_bytes(data[i + 4:i + 8], "big")
        tracks.append(list(_events(data[i + 8:i + 8 + n])))
        i += 8 + n
    # one tempo map for the whole file (format 1 keeps it in any track, usually the first)
    tempo = sorted((t, v) for evs in tracks for t, k, v in evs if k == "tempo") or [(0, 500000)]
    if tempo[0][0] > 0:
        tempo.insert(0, (0, 500000))
    marks = []                              # (tick, seconds at that tick, us per quarter from there)
    sec = 0.0
    for k, (t, us) in enumerate(tempo):
        if k:
            pt, pus = tempo[k - 1]
            sec += (t - pt) * pus / 1e6 / div
        marks.append((t, sec, us))

    def seconds(tick: int) -> float:
        lo = 0
        for k in range(len(marks)):
            if marks[k][0] <= tick:
                lo = k
            else:
                break
        t, s, us = marks[lo]
        return s + (tick - t) * us / 1e6 / div

    out = []
    for evs in tracks:
        name, program, drum = "", 0, False
        open_: dict[tuple[int, int], list[tuple[int, int]]] = {}
        notes = []
        for tick, kind, v in evs:
            if kind == "name":
                name = v
            elif kind == "program":
                program = v[1]
            elif kind == "on":
                ch, p, vel = v
                drum = drum or ch == 9
                open_.setdefault((ch, p), []).append((tick, vel))
            elif kind == "off":
                ch, p, _ = v
                if open_.get((ch, p)):
                    t0, vel = open_[(ch, p)].pop(0)
                    notes.append({"s": seconds(t0), "e": seconds(tick), "pitch": p, "vel": vel})
        # a note still sounding when its track ends lasts to the track's end
        end = max((tick for tick, _, _ in evs), default=0)
        for (ch, p), started in open_.items():
            for t0, vel in started:
                if end > t0:
                    notes.append({"s": seconds(t0), "e": seconds(end), "pitch": p, "vel": vel})
        if notes:
            notes.sort(key=lambda n: (n["s"], n["pitch"]))
            out.append({"name": name, "program": program, "is_drum": drum, "notes": notes})
    return out


_NAME_HINTS: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("backing_vocals", ("backing", "chorus", "harmony", "adlib")),
    ("vocals", ("vocal", "voice", "lead", "sing", "melody")),
    ("drums", ("drum", "kick", "snare", "hihat", "hi-hat", "kit")),
    ("percussion", ("perc", "shaker", "conga", "bongo", "tambourine")),
    ("bass", ("bass", "808", "sub")),
    ("guitar", ("guitar", "gtr")),
    ("keyboard", ("piano", "keys", "keyb", "organ", "ep", "rhodes", "clav", "wurlitzer")),
    ("strings", ("string", "violin", "viola", "cello", "orch")),
    ("brass", ("brass", "trumpet", "horn", "sax", "trombone")),
    ("woodwinds", ("woodwind", "flute", "clarinet", "oboe", "bassoon")),
    ("synth", ("synth", "pad", "arp", "lead synth")),
    ("fx", ("fx", "sfx", "effect")),
)


def part_for_track(name: str = "", program: int = 0, is_drum: bool = False) -> str:
    """Map a MIDI track name / GM program / channel-9 drum flag to an AfterTake part id."""
    if is_drum:
        return "drums"
    low = (name or "").strip().lower()
    if low:
        for part, keys in _NAME_HINTS:
            if any(re.search(rf"(?<![a-z]){re.escape(k)}", low) for k in keys):
                return part
    prog = int(program) if 0 <= int(program) <= 127 else 0
    if 0 <= prog <= 23:
        return "keyboard"
    if 24 <= prog <= 31:
        return "guitar"
    if 32 <= prog <= 39:
        return "bass"
    if 40 <= prog <= 51:
        return "strings"
    if 52 <= prog <= 54:
        return "vocals"
    if prog == 55:
        return "strings"
    if 56 <= prog <= 63:
        return "brass"
    if 64 <= prog <= 79:
        return "woodwinds"
    if 80 <= prog <= 103:
        return "synth"
    if 104 <= prog <= 111:
        return "other"
    if 112 <= prog <= 119:
        return "percussion"
    if 120 <= prog <= 127:
        return "fx"
    return "other"


def _save_mid_atomic(mid: mido.MidiFile, path: Path) -> Path:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp.mid", dir=path.parent)
    os.close(fd)
    tmp_p = Path(tmp)
    try:
        mid.save(str(tmp_p))
        os.chmod(tmp_p, 0o644)
        os.replace(tmp_p, path)
    except BaseException:
        tmp_p.unlink(missing_ok=True)
        raise
    return path


def split_multitrack(path: str | Path, out_dir: str | Path) -> dict[str, Path]:
    """Split a multi-track SMF (NeuralNote v2 / DAW export) into per-part standalone `.mid` files.

    Global tempo/time-signature meta messages are preserved on every generated `.mid` file so each part stays
    accurate on the song's clock. Returns `{part: Path}`."""
    src = Path(path).expanduser()
    try:
        read(src)
        try:
            mid = mido.MidiFile(str(src), charset="utf-8")
        except UnicodeDecodeError:
            mid = mido.MidiFile(str(src), charset="latin-1")
    except (OSError, ValueError, EOFError, IndexError) as e:
        raise MidiError(f"MIDI 파일을 읽지 못했습니다: {e}") from e
    if mid.type == 2:
        raise MidiError("MIDI format 2 is not supported")

    tpb = mid.ticks_per_beat or 480
    # Collect tempo/time-signature meta events and per-(track, channel) note streams grouped by part
    tempo_events: list[tuple[int, mido.MetaMessage]] = []
    grouped: dict[str, list[list[tuple[int, int, mido.Message | mido.MetaMessage]]]] = {}

    for _ti, trk in enumerate(mid.tracks):
        abs_tick = 0
        trk_name = ""
        chan_program: dict[int, int] = {}
        chan_msgs: dict[int, list[tuple[int, int, mido.Message]]] = {}
        order_seq = 0
        for msg in trk:
            abs_tick += msg.time
            order_seq += 1
            if msg.is_meta:
                if msg.type == "track_name":
                    trk_name = msg.name
                elif msg.type in ("set_tempo", "time_signature", "key_signature"):
                    tempo_events.append((abs_tick, msg.copy(time=0)))
            elif hasattr(msg, "channel"):
                ch = msg.channel
                if msg.type == "program_change":
                    chan_program[ch] = msg.program
                chan_msgs.setdefault(ch, []).append((abs_tick, order_seq, msg.copy(time=0)))

        for ch, evs in chan_msgs.items():
            has_notes = any(m.type in ("note_on", "note_off") for _, _, m in evs)
            if not has_notes:
                continue
            part = part_for_track(trk_name, chan_program.get(ch, 0), is_drum=(ch == 9))
            stream: list[tuple[int, int, mido.Message | mido.MetaMessage]] = [
                (0, 0, mido.MetaMessage("track_name", name=trk_name or part, time=0))
            ]
            if ch in chan_program and ch != 9:
                stream.append((0, 1, mido.Message("program_change", channel=ch, program=chan_program[ch], time=0)))
            for tick, seq, m in evs:
                stream.append((tick, seq + 10, m))
            grouped.setdefault(part, []).append(stream)

    if not grouped:
        raise MidiError("MIDI 파일에 음표 트랙이 없습니다")

    tempo_events.sort(key=lambda item: item[0])
    out_path = Path(out_dir)
    out_path.mkdir(parents=True, exist_ok=True)
    written: dict[str, Path] = {}

    for part, streams in grouped.items():
        part_mid = mido.MidiFile(type=1, ticks_per_beat=tpb, charset="utf-8")
        t_track = mido.MidiTrack()
        last = 0
        for tick, m in tempo_events:
            t_track.append(m.copy(time=max(0, tick - last)))
            last = tick
        if not any(isinstance(m, mido.MetaMessage) and m.type == "set_tempo" for m in t_track):
            t_track.append(mido.MetaMessage("set_tempo", tempo=500000, time=0))
        t_track.append(mido.MetaMessage("end_of_track", time=0))
        part_mid.tracks.append(t_track)

        for stream in streams:
            n_track = mido.MidiTrack()
            evs_sorted = sorted(stream, key=lambda item: (item[0], item[1]))
            last = 0
            for tick, _, m in evs_sorted:
                n_track.append(m.copy(time=max(0, tick - last)))
                last = tick
            n_track.append(mido.MetaMessage("end_of_track", time=0))
            part_mid.tracks.append(n_track)

        written[part] = _save_mid_atomic(part_mid, out_path / f"{part}.mid")
    return written


# -- Beat MIDI Writer --------------------------------------------------------------------------------

_CHORD_INTERVALS = {
    "": [0, 4, 7],
    "m": [0, 3, 7],
    "7": [0, 4, 7, 10],
    "maj7": [0, 4, 7, 11],
    "m7": [0, 3, 7, 10],
    "m7b5": [0, 3, 6, 10],
    "dim": [0, 3, 6],
    "sus4": [0, 5, 7],
    "sus2": [0, 2, 7],
    "6": [0, 4, 7, 9],
    "m6": [0, 3, 7, 9],
    "add9": [0, 4, 7, 14],
    "9": [0, 4, 7, 10, 14],
    "maj9": [0, 4, 7, 11, 14],
    "m9": [0, 3, 7, 10, 14],
    "13": [0, 4, 10, 14, 21],
}
_NOTE_LETTERS = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}
_DRUM_GM_NOTES = {
    "kick": 36, "808-kick": 36, "snare": 38, "clap": 39, "rim": 37,
    "tom-hi": 50, "tom-lo": 45, "hat": 42, "openhat": 46, "crash": 49, "shaker": 70, "perc": 60,
}
_KEYS_GM_PROG = {"ep": 4, "rhodes": 4, "piano": 0, "pad": 89, "acoustic-guitar": 25}
_BASS_GM_PROG = {"808": 38, "sub-bass": 38, "synth-bass": 38, "finger-bass": 33, "upright-bass": 32}
_INST_GM_PROG = {
    **_KEYS_GM_PROG,
    **_BASS_GM_PROG,
    "lead": 80,
    "pluck": 45,
    "pad-synth": 89,
    "bell": 14,
    "electric-guitar": 27,
    "strings": 48,
    "flute": 73,
    "brass": 61,
    "organ": 16,
    "marimba": 12,
    "synth-lead": 80,
    "synth-pad": 88,
}


def _parse_chord_symbol(symbol: str) -> tuple[int, str] | None:
    s = symbol.strip()
    if not s or s[0] not in _NOTE_LETTERS:
        return None
    pc = _NOTE_LETTERS[s[0]]
    i = 1
    if i < len(s) and s[i] in "#♯":
        pc += 1
        i += 1
    elif i < len(s) and s[i] in "b♭":
        pc -= 1
        i += 1
    q = s[i:]
    if q not in _CHORD_INTERVALS:
        return None
    return ((pc % 12) + 12) % 12, q


def _voicing(root: int, quality: str) -> list[int]:
    """Match Swift Chord.voicing (around C3–C4, centered near B3=59)."""
    iv = _CHORD_INTERVALS[quality]
    tones = [(root + x) % 12 for x in iv]
    if len(iv) >= 5:
        tones = tones[1:]
    pcs = sorted(dict.fromkeys(tones))
    best_score = float("inf")
    best_notes: list[int] = []
    for start in range(len(pcs)):
        order = pcs[start:] + pcs[:start]
        for base in range(48, 61):
            if base % 12 != order[0]:
                continue
            notes = [base]
            for pc in order[1:]:
                n = notes[-1] + 1
                while n % 12 != pc:
                    n += 1
                notes.append(n)
            mid = (notes[0] + notes[-1]) / 2.0
            half_steps = sum(1 for a, b in zip(notes, notes[1:]) if b - a == 1)
            score = abs(mid - 59.0) + 3.0 * half_steps + (4.0 if notes[-1] - notes[0] > 14 else 0.0)
            if score < best_score:
                best_score = score
                best_notes = notes
    return best_notes


def _bass_midi(root: int) -> int:
    n = 28
    while n % 12 != root % 12:
        n += 1
    return n


def _keys_rhythm(name: str) -> list[tuple[int, int, float]]:
    if name == "hold":
        return [(0, 16, 0.85)]
    if name == "stabs":
        return [(0, 2, 0.85), (6, 2, 0.6), (10, 2, 0.75)]
    if name == "half":
        return [(0, 8, 0.85), (8, 8, 0.7)]
    return [(0, 10, 0.9), (10, 6, 0.55)]


def _bass_rhythm(name: str, kicks: list[int]) -> list[tuple[int, int, float]]:
    if name == "root":
        return [(0, 16, 1.0)]
    if name == "half":
        return [(0, 8, 1.0), (8, 8, 0.85)]
    if name == "eighth":
        return [(2 * i, 2, 1.0 if i % 2 == 0 else 0.75) for i in range(8)]
    ks = sorted(set(kicks))
    if not ks:
        return [(0, 16, 1.0)]
    return [(s, (ks[i + 1] if i + 1 < len(ks) else 16) - s, 1.0) for i, s in enumerate(ks)]


def write_beat_midi(doc: dict, out_path: str | Path) -> Path:
    """Export an AfterTake BeatDocument (`beat.json`) as a Type-1 multi-track Standard MIDI File."""
    tpb = 480
    step_ticks = tpb // 4  # 120 ticks per 16th note
    tempo = float(doc.get("tempo", 90.0))
    swing = float(doc.get("swing", 0.5))
    swing_ticks = int(round((swing - 0.5) * 2.0 * step_ticks))

    def step_tick(bar_idx: int, step: int) -> int:
        base = (bar_idx * 16 + step) * step_ticks
        if step % 2 == 1:
            base += swing_ticks
        return max(bar_idx * 16 * step_ticks, base)

    def step_frac_tick(bar_idx: int, step_frac: float) -> int:
        base = int(round((bar_idx * 16 + step_frac) * step_ticks))
        r = round(step_frac)
        if abs(step_frac - r) < 0.02 and int(r) % 2 == 1:
            base += swing_ticks
        return max(bar_idx * 16 * step_ticks, base)

    mid = mido.MidiFile(type=1, ticks_per_beat=tpb, charset="utf-8")
    t_track = mido.MidiTrack()
    t_track.append(mido.MetaMessage("set_tempo", tempo=mido.bpm2tempo(tempo), time=0))
    t_track.append(mido.MetaMessage("time_signature", numerator=4, denominator=4, time=0))

    keys_evs: list[tuple[int, mido.Message]] = []
    bass_evs: list[tuple[int, mido.Message]] = []
    drum_evs: list[tuple[int, mido.Message]] = []
    inst_evs: dict[str, list[tuple[int, mido.Message]]] = {}

    tracks = doc.get("tracks") or []
    kick_id = next((t["id"] for t in tracks if t.get("sound") in ("kick", "808-kick")), None)
    sound_by_track = {t["id"]: str(t.get("sound") or t["id"]) for t in tracks if "id" in t}
    keys_cfg = doc.get("keys") or {}
    bass_cfg = doc.get("bass") or {}
    keys_prog = _INST_GM_PROG.get(str(keys_cfg.get("sound") or "ep").lower(), 4)
    bass_prog = _INST_GM_PROG.get(str(bass_cfg.get("sound") or "808").lower(), 38)

    raw_clips = [c for c in (doc.get("clips") or []) if not c.get("muted")]
    keys_clip_bars: set[int] = set()
    bass_clip_bars: set[int] = set()
    for c in raw_clips:
        if c.get("track_id") == "keys":
            keys_clip_bars.update(range(int(c.get("start_bar", 0)), int(c.get("start_bar", 0)) + int(c.get("bars", 1))))
        elif c.get("track_id") == "bass":
            bass_clip_bars.update(range(int(c.get("start_bar", 0)), int(c.get("start_bar", 0)) + int(c.get("bars", 1))))

    bar = 0
    bar_muted: list[set[str]] = []
    held: tuple[int, str] | None = None
    last_marker_tick = 0
    for sec in doc.get("sections", []):
        sec_tick = bar * 16 * step_ticks
        t_track.append(mido.MetaMessage("marker", text=str(sec.get("name") or "section"), time=max(0, sec_tick - last_marker_tick)))
        last_marker_tick = sec_tick
        muted = set(sec.get("mute") or [])
        pat = sec.get("pattern") or {}
        pbars = max(1, int(pat.get("bars", 1)))
        hits = pat.get("hits") or {}
        fills = sec.get("fills") or []
        chords = sec.get("chords") or [None]
        for j in range(int(sec.get("bars", 1))):
            bar_muted.append(muted)
            p_bar = j % pbars

            def _emit_drum_bar(hit_map: dict, local_bar: int) -> None:
                for tid, rows in hit_map.items():
                    if tid in muted:
                        continue
                    note_num = _DRUM_GM_NOTES.get(sound_by_track.get(tid, tid), 36)
                    for h in rows:
                        s = int(h["step"])
                        if s // 16 != local_bar:
                            continue
                        loc_s = s % 16
                        off = float(h.get("offset") or 0.0)
                        n_sub = max(1, int(h.get("ratchet") or 1))
                        sub_ticks = max(20, step_ticks // (2 * n_sub))
                        for k in range(n_sub):
                            t0 = step_frac_tick(bar, loc_s + off + k / n_sub)
                            vel_scale = 1.0 if n_sub == 1 else (0.72 + 0.28 * k / max(1, n_sub - 1))
                            vel = max(1, min(127, int(round(float(h.get("vel", 0.8)) * vel_scale * 127))))
                            drum_evs.append((t0, mido.Message("note_on", channel=9, note=note_num, velocity=vel, time=0)))
                            drum_evs.append((t0 + sub_ticks, mido.Message("note_off", channel=9, note=note_num, velocity=0, time=0)))

            rep_fill = next((f for f in reversed(fills) if f.get("replace", True) and int(f.get("start_bar", 0)) <= j < int(f.get("start_bar", 0)) + int(f.get("bars", 1))), None)
            if rep_fill is not None:
                _emit_drum_bar(rep_fill.get("hits") or {}, j - int(rep_fill.get("start_bar", 0)))
            else:
                _emit_drum_bar(hits, p_bar)
            for lf in fills:
                if not lf.get("replace", True) and int(lf.get("start_bar", 0)) <= j < int(lf.get("start_bar", 0)) + int(lf.get("bars", 1)):
                    _emit_drum_bar(lf.get("hits") or {}, j - int(lf.get("start_bar", 0)))

            # Chord of this bar
            sym = chords[j % len(chords)]
            chord = held
            rest = False
            if sym == "N.C.":
                rest = True
                chord = None
            elif isinstance(sym, str) and (parsed := _parse_chord_symbol(sym)) is not None:
                chord = parsed
            held = None if rest else chord

            if chord is not None and not rest:
                root, qual = chord
                if "keys" not in muted and bar not in keys_clip_bars:
                    notes = _voicing(root, qual)
                    for step, length, vel_f in _keys_rhythm(str(keys_cfg.get("rhythm") or "comp")):
                        t0 = step_tick(bar, step)
                        t1 = step_tick(bar, step + length) - 10
                        if t1 <= t0:
                            t1 = t0 + step_ticks
                        vel = max(1, min(127, int(round(vel_f * 110))))
                        for n in notes:
                            keys_evs.append((t0, mido.Message("note_on", channel=0, note=n, velocity=vel, time=0)))
                            keys_evs.append((t1, mido.Message("note_off", channel=0, note=n, velocity=0, time=0)))
                if "bass" not in muted and bar not in bass_clip_bars:
                    bnote = _bass_midi(root)
                    kicks = [int(h["step"]) % 16 for h in (hits.get(kick_id, []) if kick_id else []) if int(h["step"]) // 16 == p_bar]
                    for step, length, vel_f in _bass_rhythm(str(bass_cfg.get("rhythm") or "kick"), kicks):
                        t0 = step_tick(bar, step)
                        t1 = step_tick(bar, step + length) - 8
                        if t1 <= t0:
                            t1 = t0 + step_ticks
                        vel = max(1, min(127, int(round(vel_f * 115))))
                        bass_evs.append((t0, mido.Message("note_on", channel=1, note=bnote, velocity=vel, time=0)))
                        bass_evs.append((t1, mido.Message("note_off", channel=1, note=bnote, velocity=0, time=0)))
            bar += 1

    # Emit Piano Roll MIDI clips (for keys, bass, and custom instrument tracks)
    total_bars = bar
    melodic_channels = [2, 3, 4, 5, 6, 7, 8, 10, 11, 12, 13, 14, 15]
    inst_list = doc.get("instruments") or []
    inst_by_id = {inst["id"]: (idx, inst) for idx, inst in enumerate(inst_list) if "id" in inst}
    for clip in raw_clips:
        tid = clip.get("track_id")
        if tid == "keys":
            ch, oct_shift, target_evs = 0, 0, keys_evs
        elif tid == "bass":
            ch, oct_shift, target_evs = 1, 0, bass_evs
        elif tid in inst_by_id:
            idx, inst = inst_by_id[tid]
            if inst.get("muted"):
                continue
            ch = melodic_channels[idx % len(melodic_channels)]
            oct_shift = int(inst.get("octave") or 0) * 12
            target_evs = inst_evs.setdefault(tid, [])
        else:
            continue

        cbars = max(1, int(clip.get("bars", 1)))
        sbar = max(0, int(clip.get("start_bar", 0)))
        lbar = max(1, min(cbars, int(clip.get("loop_bars") or cbars)))
        lsteps = float(lbar * 16)
        clip_end_step = float(min(total_bars, sbar + cbars) * 16)
        reps = max(1, (cbars + lbar - 1) // lbar)
        for rep in range(reps):
            rep_bar = sbar + rep * lbar
            for nt in clip.get("notes") or []:
                st = float(nt.get("step", 0))
                if st >= lsteps:
                    continue
                g_step = rep_bar * 16 + st
                if g_step < 0 or g_step >= clip_end_step:
                    continue
                n_bar = min(total_bars - 1, max(0, int(g_step // 16)))
                if tid in ("keys", "bass") and tid in bar_muted[n_bar]:
                    continue
                loc_step = g_step - n_bar * 16
                dur = max(0.25, min(float(nt.get("len", 1.0)), clip_end_step - g_step))
                t0 = step_frac_tick(n_bar, loc_step)
                t1 = max(t0 + 20, step_frac_tick(n_bar, loc_step + dur) - 6)
                pitch = min(108, max(21, int(nt.get("pitch", 60)) + oct_shift))
                vel = max(1, min(127, int(round(float(nt.get("vel", 0.85)) * 127))))
                target_evs.append((t0, mido.Message("note_on", channel=ch, note=pitch, velocity=vel, time=0)))
                target_evs.append((t1, mido.Message("note_off", channel=ch, note=pitch, velocity=0, time=0)))

    t_track.append(mido.MetaMessage("end_of_track", time=0))
    mid.tracks.append(t_track)

    def _to_track(name: str, evs: list[tuple[int, mido.Message]], ch: int | None = None, prog: int | None = None):
        trk = mido.MidiTrack()
        trk.append(mido.MetaMessage("track_name", name=name, time=0))
        if ch is not None and prog is not None:
            trk.append(mido.Message("program_change", channel=ch, program=prog, time=0))
        evs.sort(key=lambda item: (item[0], 0 if item[1].type == "note_off" else 1, item[1].note))
        last = 0
        for tick, msg in evs:
            trk.append(msg.copy(time=max(0, tick - last)))
            last = tick
        trk.append(mido.MetaMessage("end_of_track", time=0))
        return trk

    if keys_evs:
        mid.tracks.append(_to_track("Keys", keys_evs, ch=0, prog=keys_prog))
    if bass_evs:
        mid.tracks.append(_to_track("Bass", bass_evs, ch=1, prog=bass_prog))
    for idx, inst in enumerate(inst_list):
        tid = inst.get("id")
        if tid in inst_evs and inst_evs[tid]:
            ch = melodic_channels[idx % len(melodic_channels)]
            prog = _INST_GM_PROG.get(str(inst.get("sound") or "lead").lower(), 80)
            mid.tracks.append(_to_track(str(inst.get("name") or tid), inst_evs[tid], ch=ch, prog=prog))
    if drum_evs:
        mid.tracks.append(_to_track("Drums", drum_evs))

    return _save_mid_atomic(mid, Path(out_path))
