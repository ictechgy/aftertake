"""A small Standard MIDI File reader (formats 0 and 1): notes with times in seconds, per track.

Enough for Suno's transcriptions (audio-midi): note on/off, tempo changes, program and track names.
"""
from __future__ import annotations

from pathlib import Path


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
