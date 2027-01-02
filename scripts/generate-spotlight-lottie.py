#!/usr/bin/env python3
"""Make the spotlight tour's gesture animations and the first-click guides, and check them.

Writes app/Resources/Lottie/spotlight-{drag,stage,panel,save}.json and
guide-{detail-toggle,stems,marker,checkup,master,spectrogram}.json: plain Bodymovin/Lottie 5.7.14 shape animations
(60 fps, 180 frames = a 3 s loop, a `hero` marker on the settled frame). None has a background of its own.

Two of them play straight over the dimmed window, on the control they are about: `spotlight-drag` on the waveform and
`spotlight-save` under the save button. They draw a pointer, tap ripples and small signs of what the control does.
All the others play in the framed stage at the head of the tour's or the guide's card. What they show is drawn on
cards: a `@lane` fill at 90...94 %, a 1 pt border and a `@canvas` edge around it. A card is the ground for what is
drawn on it. `spotlight-stage`, `spotlight-panel` and `guide-detail-toggle` are one card each: a small AfterTake
window.

Where things are (the app places the overlays by these numbers, so the check below holds them fixed):
  spotlight-drag       360 x 140  drag (88, 76) -> (264, 76); marked span x 88...264, y 38...114; marker at
                                  y 20
  spotlight-stage      300 x 164  the window x 10...290, y 10...154 with its rail; tap at (29, 86) (스템) brings two
                                  stem lanes; the line under the zoomed lane is dragged (169, 93) -> (169, 107)
  spotlight-panel      300 x 164  the window; the side panel from x 117 with three tabs at x 151, 203, 255, y 30:
                                  the markers, the check-up, the finished song
  spotlight-save       240 x 120  pointer (114, 92) -> (160, 28), 2 pt under the button's middle (160, 26); the new
                                  file at (74, 82)
  guide-detail-toggle  300 x 156  the window x 10...290, y 10...146; the rail's top tile (29, 28) pressed twice: the
                                  song lane grows from y 18...44 to y 18...138 and goes back
  guide-stems          300 x 168  three stem lanes x 12...288 (y 10...42, 48...80, 86...118): solo at
                                  (246, 26), notes at (270, 26); the note strip y 126...158
  guide-marker         300 x 160  kinds of sound y 10...42 (first kind at (49, 26)); the fix y 50...102;
                                  original / fix switch at (64, 130) and the choose button at (226, 130)
  guide-checkup        300 x 160  the song y 10...56 with finds at x 84 and x 216; their cards y 66...150:
                                  play at (32, 130), make a fix at (94, 130)
  guide-master         300 x 160  the whole song y 10...58; three faders x 12...170 and a stereo meter
                                  x 178...288, both y 66...150; done at (262, 112)
  guide-spectrogram    300 x 164  a spectrogram window x 10...290, y 10...154; STFT heatmap; drag
                                  (92, 40) -> (218, 65) around the whistle; tag at (114, 31)

Colours: every fill and stroke carries AfterTake's light colour in `c` and the name of its Theme token in
`nm` ("@waveNow", "@markTone", ...). The app reads the name and draws the light or the dark colour.

Reading over a real screen: anything coloured sits on a `@canvas` edge of its own or on a card. A stroke has
the same path under it, stroked 2.5 pt wider in @canvas; a filled badge or the pointer has a wider @canvas
shape under it; a card has its @canvas edge and carries what lies wholly inside it. Only soft tints (40 % or
less) and the glyphs drawn on a badge go without.

How the files are built so that every player agrees:
  * a paint sits in a group of its own with the geometry it paints (geometry, trim, paint, transform);
  * something that fades is a layer of its own and the layer fades, so an edge and its line fade as one;
    inside a layer only a paint's own opacity changes;
  * a spring is three keyframes (40 % -> 112 % -> 100 %), never an easing curve that leaves 0...1;
  * nothing is scaled to zero, and only paths are trimmed;
  * there are no masks: a lane opens by its rectangle growing, and what is drawn in it is stretched in step
    with it, so it stays inside the lane;
  * the first and the last frame are empty, and every animated value ends where it began: frame 180 is
    frame 0. Values that moved go back while nothing is drawn (frames 176...180).

Usage: scripts/generate-spotlight-lottie.py [--check] [--embed FILE]
  --check        check the files that are there; write nothing.
  --embed FILE   also put animations into an HTML preview, between its /*LOTTIE-PAYLOAD-BEGIN*/ and
                 /*LOTTIE-PAYLOAD-END*/ marks. The preview says which ones it shows in a
                 /*LOTTIE-NAMES: a, b, c*/ comment; without one it gets the four spotlight gestures.

Runs on Python 3.9+, standard library only.
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = ROOT / "app" / "Resources" / "Lottie"
THEME = ROOT / "app" / "Sources" / "AfterTake" / "UI" / "Theme.swift"

VERSION, FR, OP = "5.7.14", 60, 180
HOLD = 36    # frames (0.6 s) the settled picture stays still from the hero frame on
RESET = 176  # nothing is drawn from here to OP; values that moved return to their start
MARGIN = 6.0  # artwork keeps this far inside the frame
BEGIN, END = "/*LOTTIE-PAYLOAD-BEGIN*/", "/*LOTTIE-PAYLOAD-END*/"

# The contract with the tour: size, hero frame, layers allowed nearer the edge (name prefix -> margin), and
# where named groups must be. An anchor is (layer, group, frame, kind, numbers): "box" is the geometry's
# x0, y0, x1, y1 without its stroke (None = not checked), "centre" is its middle.
SPECS = {
    "spotlight-drag": {
        "w": 360, "h": 140, "hero": 115, "tight": {},
        "anchors": [
            ("span", "span tint", 115, "box", (88, 38, 264, 114)),
            ("pointer", "pointer", 38, "box", (88, 76, None, None)),
            ("pointer", "pointer", 86, "box", (264, 76, None, None)),
            ("marker", "pill", 115, "centre", (176, 20)),
        ],
    },
    "spotlight-stage": {
        "w": 300, "h": 164, "hero": 112, "tight": {},
        "anchors": [
            ("window", "card", 112, "box", (10, 10, 290, 154)),
            ("rail", "tile 3 on", 112, "centre", (29, 86)),
            ("pointer", "pointer", 20, "box", (29, 86, None, None)),
            ("tap ripple", "ring", 28, "centre", (29, 86)),
            ("pointer", "pointer", 64, "box", (169, 93, None, None)),
            ("pointer", "pointer", 88, "box", (169, 107, None, None)),
            ("lane zoom", "well", 20, "box", (56, 50, 282, 146)),
            ("lane zoom", "well", 60, "box", (56, 50, 282, 90)),
            ("lane zoom", "well", 112, "box", (56, 50, 282, 104)),
            ("lane vocal", "well", 112, "box", (56, 110, 282, 126)),
            ("lane drums", "well", 112, "box", (56, 130, 282, 146)),
            ("grip", "grip", 112, "centre", (169, 107)),
        ],
    },
    "spotlight-panel": {
        "w": 300, "h": 164, "hero": 115, "tight": {},
        "anchors": [
            ("window", "card", 115, "box", (10, 10, 290, 154)),
            ("tabs", "pill", 20, "centre", (151, 30)),
            ("tabs", "pill", 64, "centre", (203, 30)),
            ("tabs", "pill", 115, "centre", (255, 30)),
            ("pointer", "pointer", 34, "box", (203, 32, None, None)),
            ("pointer", "pointer", 76, "box", (255, 32, None, None)),
            ("page markers", "row 1", 20, "box", (125, 48, 281, 77)),
            ("page checkup", "song well", 64, "box", (125, 48, 281, 77)),
            ("page master", "button", 115, "box", (125, 117, 281, 146)),
        ],
    },
    "spotlight-save": {
        "w": 240, "h": 120, "hero": 115, "tight": {},
        "anchors": [
            ("pointer", "pointer", 12, "box", (114, 92, None, None)),
            ("pointer", "pointer", 40, "box", (160, 28, None, None)),
            ("tap ripple", "ripple", 46, "centre", (160, 28)),
            ("saved", "card", 115, "centre", (74, 82)),
            ("saved check", "disc", 115, "centre", (88, 98)),
        ],
    },
    "guide-detail-toggle": {
        "w": 300, "h": 156, "hero": 112, "tight": {},
        "anchors": [
            ("window", "card", 112, "box", (10, 10, 290, 146)),
            ("rail", "tile 1 on", 112, "centre", (29, 28)),
            ("tap ripple fold", "ring", 26, "centre", (29, 28)),
            ("tap ripple open", "ring", 72, "centre", (29, 28)),
            ("pointer", "pointer", 20, "box", (29, 28, None, None)),
            ("pointer", "pointer", 66, "box", (29, 28, None, None)),
            ("lane song", "well", 16, "box", (56, 18, 282, 44)),
            ("lane song", "well", 52, "box", (56, 18, 282, 138)),   # folded: the song takes the whole stage
            ("lane song", "well", 112, "box", (56, 18, 282, 44)),
            ("markers", "dot 2", 16, "centre", (173, 24)),          # the markers do not move when it folds
            ("markers", "dot 2", 52, "centre", (173, 24)),
            ("markers", "dot 2", 112, "centre", (173, 24)),
        ],
    },
    "guide-stems": {
        "w": 300, "h": 168, "hero": 114, "tight": {},
        "anchors": [
            ("lane vocal", "card", 114, "box", (12, 10, 288, 42)),
            ("lane drum", "card", 114, "box", (12, 48, 288, 80)),
            ("lane bass", "card", 114, "box", (12, 86, 288, 118)),
            ("note strip", "card", 114, "box", (12, 126, 288, 158)),
            ("pointer", "pointer", 28, "box", (246, 26, None, None)),
            ("pointer", "pointer", 64, "box", (270, 26, None, None)),
            ("tap ripple solo", "ripple", 34, "centre", (246, 26)),
            ("tap ripple notes", "ripple", 70, "centre", (270, 26)),
        ],
    },
    "guide-marker": {
        "w": 300, "h": 160, "hero": 115, "tight": {},
        "anchors": [
            ("kinds", "card", 115, "box", (12, 10, 288, 42)),
            ("fix", "card", 115, "box", (12, 50, 288, 102)),
            ("choose", "card", 115, "box", (12, 110, 288, 150)),
            ("kind chosen", "ring", 115, "centre", (49, 26)),
            ("switch knob", "knob", 40, "centre", (46, 130)),
            ("switch knob", "knob", 115, "centre", (82, 130)),
            ("choose button", "button", 115, "centre", (226, 130)),
        ],
    },
    "guide-checkup": {
        "w": 300, "h": 160, "hero": 115, "tight": {},
        "anchors": [
            ("song", "card", 115, "box", (12, 10, 288, 56)),
            ("find 1", "card", 115, "box", (12, 66, 146, 150)),
            ("find 2", "card", 115, "box", (154, 66, 288, 150)),
            ("find 1", "pin", 115, "centre", (84, 66)),
            ("find 2", "pin", 115, "centre", (216, 66)),
            ("pointer", "pointer", 78, "box", (35, 132, None, None)),
            ("pointer", "pointer", 94, "box", (120, 131, None, None)),
        ],
    },
    "guide-master": {
        "w": 300, "h": 160, "hero": 115, "tight": {},
        "anchors": [
            ("song", "card", 115, "box", (12, 10, 288, 58)),
            ("faders", "card", 115, "box", (12, 66, 170, 150)),
            ("meter", "card", 115, "box", (178, 66, 288, 150)),
            ("done", "disc", 115, "centre", (262, 112)),
        ],
    },
    "guide-spectrogram": {
        "w": 300, "h": 164, "hero": 115, "tight": {},
        "anchors": [
            ("spectrogram", "card", 115, "box", (10, 10, 290, 154)),
            ("spectrogram", "spec well", 115, "box", (18, 18, 282, 146)),
            ("box", "box line", 115, "box", (92, 40, 218, 65)),
            ("pointer", "pointer", 30, "box", (92, 40, None, None)),
            ("pointer", "pointer", 80, "box", (218, 65, None, None)),
            ("press ripple", "ripple", 36, "centre", (92, 40)),
            ("marker", "pill", 115, "centre", (114, 31)),
        ],
    },
    "guide-ai-connect": {
        "w": 300, "h": 164, "hero": 115, "tight": {},
        "anchors": [
            ("setup card", "card", 115, "box", (12, 10, 178, 86)),
            ("terminal card", "card", 115, "box", (196, 10, 288, 86)),
            ("status card", "card", 115, "box", (12, 98, 288, 154)),
            ("copy ripple", "ripple", 34, "centre", (156, 62)),
            ("status led", "dot", 115, "centre", (38, 126)),
            ("connected", "disc", 115, "centre", (268, 126)),
        ],
    },
    "guide-stems-download": {
        "w": 300, "h": 164, "hero": 115, "tight": {},
        "anchors": [
            ("download card", "card", 115, "box", (12, 10, 288, 66)),
            ("stems card", "card", 115, "box", (12, 78, 288, 154)),
            ("cached", "disc", 115, "centre", (266, 38)),
            ("stem rows", "vocal dot", 115, "centre", (30, 92)),
        ],
    },
    "library-import": {
        "w": 300, "h": 160, "hero": 115, "tight": {},
        "anchors": [
            ("drop card", "card", 115, "box", (12, 14, 204, 148)),
            ("beat card", "card", 115, "box", (214, 14, 288, 148)),
            ("drop ripple", "ripple", 64, "centre", (108, 78)),
            ("ready", "disc", 115, "centre", (180, 36)),
        ],
    },
    "library-list": {
        "w": 300, "h": 160, "hero": 115, "tight": {},
        "anchors": [
            ("list card", "card", 115, "box", (12, 12, 288, 148)),
            ("row 1 status", "dot", 115, "centre", (234, 37)),
            ("row 2 status", "dot", 115, "centre", (234, 80)),
            ("tap ripple", "ripple", 70, "centre", (152, 37)),
            ("pointer", "pointer", 64, "box", (152, 37, None, None)),
        ],
    },
}
NAMES = tuple(SPECS)

# Theme.swift's tokens: light, dark. The dark value is only checked against Theme.swift here.
TOKENS = {
    "@canvas": ("ECEEF2", "17181C"), "@surface": ("E6E9EF", "1D1F24"), "@lane": ("FFFFFF", "101114"),
    "@well": ("E5E8EE", "262930"), "@hairline": ("DDE0E7", "292C35"), "@edge": ("C7CCD6", "3D414E"),
    "@ink": ("171A21", "F1F3F7"), "@primaryInk": ("FFFFFF", "17181C"), "@sub": ("5C6473", "8D94A3"),
    "@faint": ("AEB5C2", "4B5261"), "@wave": ("AEBFE8", "3F5487"), "@waveNow": ("3B63C8", "80A0F4"),
    "@waveFill": ("E9EFFD", "232B40"), "@waveEdge": ("A7BCE9", "405891"), "@markTone": ("D45249", "FF7C72"),
    "@markInk": ("FFFFFF", "17181C"), "@dim": ("8A919E", "8A919E"), "@hud": ("1C1C1E", "3A3A3C"),
    "@hudInk": ("F4F5F8", "F4F5F8"),
    "@specLabel": ("4A3F66", "E9E4F5"), "@specBg": ("F4F1FA", "1B1730"),
    "@specLow": ("C7B2E6", "48246B"), "@specMid": ("C2609C", "B5446A"),
    "@specHot": ("E9A93A", "F7C56B"),
}
EDGE = "@canvas"                              # the edge colour under everything coloured
ON_BADGE = {"@primaryInk", "@markInk"}        # glyphs drawn on a badge; they need no edge of their own
TINT = 40.0                                   # a paint at this opacity or less is a tint
EDGE_EXTRA = 2.0                              # an edge stroke is at least this much wider than its line
CARD, CARD_TOKEN = "card", "@lane"            # a card: a group named "card..." filled with @lane,
CARD_SOLID = (85.0, 95.0)                     # this solid (%), on a @canvas edge like any other fill

# cubic-bezier(x1, y1, x2, y2): `o` of a keyframe is (x1, y1), `i` is (x2, y2). All stay inside 0...1.
EASE = {
    "lin": (0.167, 0.167, 0.833, 0.833),
    "inout": (0.65, 0.0, 0.35, 1.0),
    "out": (0.22, 1.0, 0.36, 1.0),
    "soft": (0.4, 0.0, 0.2, 1.0),
}
KAPPA = 0.5523  # a quarter circle as one cubic


def rgba(token: str) -> list:
    h = TOKENS[token][0]
    return [round(int(h[n:n + 2], 16) / 255, 4) for n in (0, 2, 4)] + [1]


def bezier_y(curve, x: float) -> float:
    """y of cubic-bezier `curve` at x (0...1)."""
    x1, y1, x2, y2 = curve
    lo, hi = 0.0, 1.0
    for _ in range(40):
        t = (lo + hi) / 2
        if 3 * (1 - t) ** 2 * t * x1 + 3 * (1 - t) * t * t * x2 + t ** 3 < x:
            lo = t
        else:
            hi = t
    t = (lo + hi) / 2
    return 3 * (1 - t) ** 2 * t * y1 + 3 * (1 - t) * t * t * y2 + t ** 3


# ---------------------------------------------------------------------------------------------------------
# Building blocks. Scenes are written bottom-up (painter's order); `layer` and `comp` turn that into
# Lottie's order, where the first item is on top.

class Anim:
    """Keyframes: (frame, value) or (frame, value, ease). The ease is for the way to the next keyframe."""

    def __init__(self, *frames):
        self.frames = frames


def back(*frames):
    """Keyframes for a value that ends away from its start: it stays to RESET, then returns unseen."""
    first, last = frames[0][1], frames[-1][1]
    if first == last:
        return Anim(*frames)
    if frames[-1][0] >= RESET:
        raise ValueError("a value still moves at frame %s" % frames[-1][0])
    return Anim(*frames[:-1], (frames[-1][0], last, "lin"), (RESET, last, "lin"), (OP, first))


def show(t0, t1, out0, out1, peak=100):
    """An opacity: up from t0 to t1, down from out0 to out1."""
    return Anim((t0, 0, "out"), (t1, peak, "lin"), (out0, peak, "inout"), (out1, 0))


def _vec(v, pad):
    out = list(v) if isinstance(v, (list, tuple)) else [v]
    return out + [pad] if pad is not None and len(out) == 2 else out


def val(v, pad=None):
    """A Lottie property. `pad` makes a layer's 2-D position, anchor or scale 3-D, as After Effects does."""
    if isinstance(v, Anim):
        keys = []
        for n, frame in enumerate(v.frames):
            key = {"t": frame[0], "s": _vec(frame[1], pad)}
            if n + 1 < len(v.frames):
                x1, y1, x2, y2 = EASE[frame[2] if len(frame) > 2 else "inout"]
                key["o"] = {"x": [x1], "y": [y1]}
                key["i"] = {"x": [x2], "y": [y2]}
            keys.append(key)
        return {"a": 1, "k": keys}
    if isinstance(v, (list, tuple)):
        return {"a": 0, "k": _vec(v, pad)}
    return {"a": 0, "k": v}


def tr(p=(0, 0), a=(0, 0), s=(100, 100), r=0, o=100):
    return {"ty": "tr", "p": val(p), "a": val(a), "s": val(s), "r": val(r), "o": val(o),
            "sk": val(0), "sa": val(0), "nm": "Transform"}


def gr(nm, items, **transform):
    """A group, its items in Lottie's order; the transform goes last."""
    return {"ty": "gr", "nm": nm, "it": list(items) + [tr(**transform)], "np": len(items), "cix": 2, "bm": 0}


def rc(p, s, r=0):
    return {"ty": "rc", "d": 1, "p": val(p), "s": val(s), "r": val(r), "nm": "Rect"}


def el(p, s):
    return {"ty": "el", "d": 1, "p": val(p), "s": val(s), "nm": "Ellipse"}


def sh(v, i=None, o=None, closed=False):
    zero = [[0, 0] for _ in v]
    return {"ty": "sh", "ks": {"a": 0, "k": {"i": [list(q) for q in (i or zero)],
                                             "o": [list(q) for q in (o or zero)],
                                             "v": [list(q) for q in v], "c": closed}}, "nm": "Path"}


def tm(s=0, e=100, o=0):
    return {"ty": "tm", "s": val(s), "e": val(e), "o": val(o), "m": 1, "nm": "Trim"}


def fl(token, o=100):
    return {"ty": "fl", "c": val(rgba(token)), "o": val(o), "r": 1, "bm": 0, "nm": token}


def st(token, w, o=100, dash=None, lc=2, lj=2):
    out = {"ty": "st", "c": val(rgba(token)), "o": val(o), "w": val(w), "lc": lc, "lj": lj, "bm": 0, "nm": token}
    if dash:
        out["d"] = [{"n": "d", "nm": "dash", "v": val(dash[0])}, {"n": "g", "nm": "gap", "v": val(dash[1])},
                    {"n": "o", "nm": "offset", "v": val(0)}]
    return out


def filled(nm, geometry, token, o=100, **transform):
    return gr(nm, list(geometry) + [fl(token, o)], **transform)


def stroked(nm, geometry, token, w, o=100, trim=None, dash=None, lc=2, **transform):
    items = list(geometry) + ([trim] if trim else []) + [st(token, w, o, dash, lc)]
    return gr(nm, items, **transform)


def edged(nm, geometry, token, w, edge=1.25, trim=None, dash=None):
    """A line that reads on any ground: the same path in @canvas under it, `edge` wider on each side.
    Returns (edge, line); `stack` puts several of these in one layer."""
    return (stroked(nm + " edge", geometry, EDGE, w + 2 * edge, trim=trim, dash=dash),
            stroked(nm, geometry, token, w, trim=trim, dash=dash))


def stack(*pairs):
    """All edges first, then all lines, so no line is cut by a neighbour's edge."""
    return [pair[0] for pair in pairs] + [pair[1] for pair in pairs]


def check_path(cx, cy, size):
    """A check mark about `size` wide, drawn from its short arm."""
    return sh([(cx - 0.46 * size, cy + 0.04 * size), (cx - 0.13 * size, cy + 0.36 * size),
               (cx + 0.46 * size, cy - 0.32 * size)])


def arc_path(cx, cy, r, a0, a1):
    """A circular arc (degrees, clockwise on screen from a0 to a1; at most a quarter turn) as one cubic."""
    t0, t1 = math.radians(a0), math.radians(a1)
    k = 4 / 3 * math.tan((t1 - t0) / 4) * r
    v0 = (cx + r * math.cos(t0), cy + r * math.sin(t0))
    v1 = (cx + r * math.cos(t1), cy + r * math.sin(t1))
    return sh([v0, v1], i=[(0, 0), (k * math.sin(t1), -k * math.cos(t1))],
              o=[(-k * math.sin(t0), k * math.cos(t0)), (0, 0)])


def layer(nm, children, p=(0, 0), a=(0, 0), s=(100, 100), r=0, o=100):
    """A shape layer; `children` are groups, written bottom-up."""
    return {"ddd": 0, "ind": 0, "ty": 4, "nm": nm, "sr": 1,
            "ks": {"o": val(o), "r": val(r), "p": val(p, 0), "a": val(a, 0), "s": val(s, 100)},
            "ao": 0, "shapes": list(reversed(children)), "ip": 0, "op": OP, "st": 0, "bm": 0}


def comp(nm, layers):
    """The animation; `layers` are written bottom-up."""
    spec = SPECS[nm]
    ordered = list(reversed(layers))
    for n, item in enumerate(ordered):
        item["ind"] = n + 1
    return {"v": VERSION, "fr": FR, "ip": 0, "op": OP, "w": spec["w"], "h": spec["h"], "nm": nm, "ddd": 0,
            "assets": [], "layers": ordered, "markers": [{"tm": spec["hero"], "cm": "hero", "dr": 0}]}


def pop(t, lo=40, over=112, up=10, settle=8):
    """A badge popping in at frame t: scale keyframes with a gentle overshoot (opacity is keyed apart)."""
    return [(t, (lo, lo), "out"), (t + up, (over, over), "inout"), (t + up + settle, (100, 100))]


def popped(t, out0, out1, **kw):
    """`pop`, then a small step back as the layer fades between out0 and out1."""
    lo = kw.get("lo", 40)
    return back(*(pop(t, **kw)[:-1] + [(t + kw.get("up", 10) + kw.get("settle", 8), (100, 100), "lin"),
                                       (out0, (100, 100), "inout"), (out1, (92, 92), "lin"),
                                       (RESET, (92, 92), "lin"), (OP, (lo, lo))]))


# The pointer: the arrow people already have under their hand. Its tip is the layer's origin, so a layer
# position is the spot it points at and a press shrinks it toward the tip.
POINTER = [(0, 0), (0, 16.2), (3.7, 12.7), (6.3, 18.8), (8.9, 17.7), (6.3, 11.8), (11.5, 11.8)]


def pointer(p, taps=(), s=None, o=100):
    """The pointer layer. `taps` are the frames it presses and lets go at once."""
    if s is None and taps:
        frames = []
        for t in taps:
            frames += [(t, (100, 100), "soft"), (t + 4, (84, 84), "out"), (t + 12, (100, 100), "lin")]
        s = Anim(*frames)
    path = sh(POINTER, closed=True)
    return layer("pointer", [
        stroked("pointer edge", [path], EDGE, 5.0),     # 2 pt of it shows around the arrow
        filled("pointer", [path], "@ink"),
        stroked("pointer rim", [path], "@ink", 1.0),    # rounds the arrow's corners
    ], p=p, s=s if s is not None else (100, 100), o=o)


def ripple(nm, centre, t, token, d0=8, d1=30, w=1.75, last=20):
    """A ring that opens from a press at frame t and is gone `last` frames later."""
    size = back((t, (d0, d0), "out"), (t + last, (d1, d1)))
    return layer(nm, stack(edged("ripple", [el(centre, size)], token, w)),
                 o=Anim((t, 0, "lin"), (t + 3, 85, "out"), (t + last, 0)))


# ---------------------------------------------------------------------------------------------------------
# 1. Drag: press on the waveform, drag across the part that sounds off, let go; a marker stays there.

def scene_drag():
    x0, x1, y = 88.0, 264.0, 76.0                # the drag, along the waveform's centre line
    top, bottom = 38.0, 114.0                    # the marked span
    arrive, press, drag0, drag1, release = 26, 30, 38, 86, 90
    out0, out1 = 152, 168
    mid = (x0 + x1) / 2

    def span_box(right):
        return ((x0 + right) / 2, (top + bottom) / 2), (right - x0, bottom - top)

    (c0, s0), (c1, s1) = span_box(x0 + 2), span_box(x1)
    span_p = back((drag0, c0, "inout"), (drag1, c1))
    span_s = back((drag0, s0, "inout"), (drag1, s1))
    box = [rc(span_p, span_s, 6)]
    span = layer("span", [filled("span tint", box, "@markTone", o=18)]
                 + stack(edged("span line", box, "@markTone", 1.5, edge=1.0)),
                 o=show(press + 4, press + 10, out0, out1))

    # The way the pointer came: dots along the drag, from the ring where it pressed.
    dots = [sh([(x0, y), (x1, y)])]
    drawn = back((drag0, 0, "inout"), (drag1, 100))
    trail = layer("trail", stack(edged("dots", dots, "@ink", 2.5, trim=tm(e=drawn), dash=(0.1, 9))),
                  o=show(drag0, drag0 + 4, out0, out1))
    start = layer("start", stack(edged("ring", [el((x0, y), (9, 9))], "@ink", 2.0)), p=(x0, y), a=(x0, y),
                  s=popped(press, out0, out1, up=7, settle=6), o=show(press, press + 5, out0, out1))

    stem = layer("marker stem", stack(edged("stem", [sh([(mid, top - 0.5), (mid, 29)])], "@markTone", 1.75,
                                            trim=tm(e=back((release + 2, 0, "out"), (release + 10, 100))))),
                 o=show(release + 2, release + 4, out0, out1))
    marker = layer("marker", [
        filled("pill edge", [rc((mid, 20), (37.5, 21.5), 10.75)], EDGE),
        filled("pill", [rc((mid, 20), (34, 18), 9)], "@markTone"),
        filled("pill dot", [el((mid - 8, 20), (4.5, 4.5))], "@markInk"),
        filled("pill bar", [rc((mid + 3.5, 20), (12, 3), 1.5)], "@markInk"),
    ], p=(mid, 29), a=(mid, 29), s=popped(release + 6, out0, out1),
       o=show(release + 6, release + 12, out0, out1 - 2))

    hand = pointer(
        p=back((6, (60, 104), "out"), (arrive, (x0, y), "lin"), (drag0, (x0, y), "inout"), (drag1, (x1, y))),
        s=Anim((press, (100, 100), "soft"), (press + 5, (84, 84), "lin"), (release, (84, 84), "out"),
               (release + 8, (100, 100))),
        o=show(6, 16, out0, out1))

    return comp("spotlight-drag", [
        span, trail, start,
        ripple("press ripple", (x0, y), press, "@markTone", d0=10, d1=34, last=22),
        stem, marker, hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# Cards, waves and small icons: what the stage gesture and the guides are drawn with.

def box_rc(box, r=0.0):
    """A rectangle from its corners (x0, y0, x1, y1)."""
    x0, y0, x1, y1 = box
    return rc(((x0 + x1) / 2.0, (y0 + y1) / 2.0), (x1 - x0, y1 - y0), r)


def card(geometry, border="@edge", lane=90, nm=CARD):
    """A card, bottom-up: its @canvas edge, the @lane fill, a 1 pt border. What lies inside it needs no
    edge of its own."""
    return [stroked(nm + " halo", geometry, EDGE, 3.5), filled(nm, geometry, CARD_TOKEN, o=lane),
            stroked(nm + " border", geometry, border, 1.0)]


def levels(n, seed, lo=0.3, hi=1.0, shape=None):
    """n numbers in lo...hi, times shape(u) for u in 0...1; the same on every run."""
    out = []
    for k in range(n):
        seed = (seed * 1664525 + 1013904223) % 4294967296
        part = shape(k / float(max(n - 1, 1))) if shape else 1.0
        out.append(part * (lo + (hi - lo) * seed / 4294967296.0))
    return out


def song_shape(u):
    """Verse, chorus, verse, chorus: the loud parts are tall."""
    return 0.3 if u < 0.06 else 0.55 if u < 0.3 else 0.95 if u < 0.5 else 0.6 if u < 0.68 \
        else 1.0 if u < 0.92 else 0.4


def bars(x0, x1, y, heights, w=2.0):
    """Waveform bars about the line y, spread evenly over x0...x1."""
    step = (x1 - x0) / float(len(heights))
    return [rc((x0 + step * (k + 0.5), y), (w, max(w, h)), w / 2.0) for k, h in enumerate(heights)]


def wave_pts(x0, x1, y, amps):
    step = (x1 - x0) / float(len(amps) - 1)
    return [(x0 + step * k, y + a) for k, a in enumerate(amps)]


def smooth_path(pts):
    """A smooth line through the points (Catmull-Rom tangents)."""
    ins, outs, last = [], [], len(pts) - 1
    for k in range(len(pts)):
        a, b = pts[max(k - 1, 0)], pts[min(k + 1, last)]
        tx, ty = (b[0] - a[0]) / 6.0, (b[1] - a[1]) / 6.0
        ins.append((-tx, -ty) if k else (0, 0))
        outs.append((tx, ty) if k < last else (0, 0))
    return sh(pts, i=ins, o=outs)


def morph(*frames):
    """A path that changes shape: (frame, path, ease), ...; the paths have the same number of points."""
    keys = []
    for n, frame in enumerate(frames):
        key = {"t": frame[0], "s": [frame[1]["ks"]["k"]]}
        if n + 1 < len(frames):
            x1, y1, x2, y2 = EASE[frame[2] if len(frame) > 2 else "inout"]
            key["o"] = {"x": [x1], "y": [y1]}
            key["i"] = {"x": [x2], "y": [y2]}
        keys.append(key)
    return {"ty": "sh", "ks": {"a": 1, "k": keys}, "nm": "Path"}


def mic_icon(cx, cy, token, w=1.4, o=100):
    """A microphone: the capsule, its holder and a foot."""
    k = 4.5 * KAPPA
    holder = sh([(cx - 4.5, cy - 1), (cx, cy + 3.5), (cx + 4.5, cy - 1)],
                i=[(0, 0), (-k, 0), (0, k)], o=[(0, k), (k, 0), (0, 0)])
    return [filled("mic", [rc((cx, cy - 2.5), (5, 8.5), 2.5)], token, o=o),
            stroked("mic stand", [holder, sh([(cx, cy + 3.5), (cx, cy + 6.5)]),
                                  sh([(cx - 2.5, cy + 6.5), (cx + 2.5, cy + 6.5)])], token, w, o=o)]


def drum_icon(cx, cy, token, d=11.0, w=1.4, o=100):
    """A drum from above: two rings."""
    return [stroked("drum", [el((cx, cy), (d, d)), el((cx, cy), (d * 0.42, d * 0.42))], token, w, o=o)]


def bass_icon(cx, cy, token, w=1.5, o=100):
    """A slow wave."""
    return [stroked("bass", [smooth_path([(cx - 6, cy), (cx - 3, cy - 3.6), (cx, cy), (cx + 3, cy + 3.6),
                                          (cx + 6, cy)])], token, w, o=o)]


def note_icon(cx, cy, token, nm="note", w=1.4, o=100):
    """An eighth note."""
    head = (cx - 1.6, cy + 3.6)
    stem = sh([(cx + 0.7, cy + 3.2), (cx + 0.7, cy - 5.2), (cx + 4.2, cy - 1.4)],
              i=[(0, 0), (0, 0), (0.3, -2.0)], o=[(0, 0), (2.4, 0.6), (0, 0)])
    return [filled(nm + " head", [el(head, (5.2, 4.0))], token, o=o, p=head, a=head, r=-18),
            stroked(nm + " stem", [stem], token, w, o=o)]


def zigzag_icon(cx, cy, token, nm="noise", w=1.4):
    """A scratchy sound."""
    return [stroked(nm, [sh([(cx - 5.5, cy + 2), (cx - 2.75, cy - 3.2), (cx, cy + 3.2), (cx + 2.75, cy - 3.2),
                             (cx + 5.5, cy + 2)])], token, w)]


def fade_icon(cx, cy, token):
    """An ending: bars that die away."""
    return [filled("ending", [rc((cx - 4.5 + 3 * n, cy), (1.8, h), 0.9) for n, h in enumerate((9, 6.5, 4, 2))],
                   token)]


def spark_path(cx, cy, r):
    """A four-point star."""
    q = 0.28 * r
    return sh([(cx, cy - r), (cx + q, cy - q), (cx + r, cy), (cx + q, cy + q), (cx, cy + r), (cx - q, cy + q),
               (cx - r, cy), (cx - q, cy - q)], closed=True)


def ring_layer(nm, centre, t, token, d0=7, d1=20, w=1.5, last=18, peak=85):
    """A ring that opens on a card at frame t; the card under it is its ground."""
    size = back((t, (d0, d0), "out"), (t + last, (d1, d1)))
    return layer(nm, [stroked("ring", [el(centre, size)], token, w)],
                 o=Anim((t, 0, "lin"), (t + 3, peak, "out"), (t + last, 0)))


# ---------------------------------------------------------------------------------------------------------
# The mini window: AfterTake's workbench in one card. The rail is a strip inside it, never a card of its own, so
# beside the real rail it reads as a picture of the window and not as a second rail.

RAIL_X, RAIL_EDGE = 29.0, 48.0               # the rail's middle and its line
LANE0, LANE1 = 56.0, 282.0                   # the lanes beside it
TILE_YS = (28.0, 57.0, 86.0, 115.0)          # 정밀, 스펙트럼, 스템, 가사


def window(bottom, o):
    return layer("window", card([box_rc((10, 10, 290, bottom), 11)], lane=94), o=o)


def rail_glyph(n, token, o=100):
    """The signs on the real rail's four tiles, drawn small."""
    x, y = RAIL_X, TILE_YS[n]
    if n == 0:       # a bar that opens up and down
        return [stroked("glyph 1", [rc((x, y), (11, 3.6), 1.6), sh([(x - 2.6, y - 4.6), (x, y - 7), (x + 2.6, y - 4.6)]),
                                    sh([(x - 2.6, y + 4.6), (x, y + 7), (x + 2.6, y + 4.6)])], token, 1.3, o=o)]
    if n == 1:       # a pulse
        return [stroked("glyph 2", [sh([(x - 7, y + 0.5), (x - 3.6, y + 0.5), (x - 1.4, y - 5.5), (x + 1.6, y + 5.5),
                                        (x + 3.6, y + 0.5), (x + 7, y + 0.5)])], token, 1.3, o=o)]
    if n == 2:       # a stack of sheets
        return [stroked("glyph 3", [sh([(x, y - 6), (x + 6.5, y - 2.6), (x, y + 0.8), (x - 6.5, y - 2.6)], closed=True),
                                    sh([(x - 6.5, y + 0.8), (x, y + 4.2), (x + 6.5, y + 0.8)]),
                                    sh([(x - 6.5, y + 4), (x, y + 7.4), (x + 6.5, y + 4)])], token, 1.2, o=o)]
    return [stroked("glyph 4", [sh([(x - 6, y - 4.5), (x + 6, y - 4.5)]), sh([(x - 6, y), (x + 3.5, y)]),
                                sh([(x - 6, y + 4.5), (x + 5, y + 4.5)])], token, 1.4, o=o)]


def rail(bottom, on, o):
    """The rail: its line and its tiles. `on[n]` is how lit tile n is, 0...100 or keyframes."""
    def off(v):
        return Anim(*[(f[0], 100 - f[1]) + tuple(f[2:]) for f in v.frames]) if isinstance(v, Anim) else 100 - v

    groups = [stroked("rail line", [sh([(RAIL_EDGE, 11), (RAIL_EDGE, bottom - 1)])], "@hairline", 1.0, lc=1)]
    for n in range(4):
        tile = [rc((RAIL_X, TILE_YS[n]), (28, 24), 6.5)]
        groups += [filled("tile %d on" % (n + 1), tile, "@waveFill", o=on[n]),
                   stroked("tile %d edge" % (n + 1), tile, "@waveEdge", 1.0, o=on[n])]
        groups += rail_glyph(n, "@dim", o=off(on[n])) + rail_glyph(n, "@waveNow", o=on[n])
    return layer("rail", groups, o=o)


def stretch(frames, whole):
    """Keyframes (frame, top, bottom, ease) of a lane's edges, as the lane's position and size and as the
    transform that stretches what was drawn for `whole` = (top, bottom) with it."""
    mid0, high0 = (whole[0] + whole[1]) / 2.0, whole[1] - whole[0]
    x, w = (LANE0 + LANE1) / 2.0, LANE1 - LANE0
    pos, size, scale = [], [], []
    for f in frames:
        ease = tuple(f[3:])
        mid, high = (f[1] + f[2]) / 2.0, f[2] - f[1]
        pos.append((f[0], (x, mid)) + ease)
        size.append((f[0], (w, high)) + ease)
        scale.append((f[0], (100, 100.0 * high / high0)) + ease)
    if len(frames) == 1:     # a lane that never moves
        return pos[0][1], size[0][1], {"p": pos[0][1], "a": (x, mid0), "s": scale[0][1]}
    return back(*pos), back(*size), {"p": back(*pos), "a": (x, mid0), "s": back(*scale)}


def song_lane(frames, seed, o, marks, lens=None):
    """The whole song with its markers. The bars stretch with the lane; a marker's dot stays where it is."""
    whole = (18.0, 44.0)
    pos, size, move = stretch(frames, whole)
    heights = [19.0 * h for h in levels(56, seed, 0.35, 1.0, song_shape)]
    groups = [filled("well", [rc(pos, size, 5)], "@waveFill", o=100),
              filled("wave", bars(LANE0 + 4, LANE1 - 4, 31.0, heights, 1.9), "@wave", **move)]
    for n, (x, w) in enumerate(marks):
        groups.append(filled("span %d" % (n + 1), [box_rc((x, whole[0], x + w, whole[1]), 0)], "@markTone", o=20, **move))
    out = [layer("lane song", groups, o=o)]
    if lens:
        box = [box_rc((lens[0], 20, lens[1], 42), 3.5)]
        out.append(layer("lens", [filled("lens tint", box, "@waveNow", o=12), stroked("lens line", box, "@waveNow", 1.25)],
                         o=o))
    out.append(layer("markers", [filled("dot %d" % (n + 1), [el((x, 24), (5.5, 5.5))], "@markTone")
                                 for n, (x, _) in enumerate(marks)], o=o))
    return out


def zoom_lane(frames, seed, o, span):
    """The part of the song under the lens, large, with the marker that lies in it."""
    whole = (50.0, 90.0)
    pos, size, move = stretch(frames, whole)
    tall = [32.0 * h for h in levels(37, seed, 0.3, 1.0, lambda u: 0.5 + 0.5 * math.sin(u * 8.2 + 0.4) ** 2)]
    return layer("lane zoom", [
        filled("well", [rc(pos, size, 5)], "@waveFill"),
        filled("span", [box_rc((span[0], whole[0], span[1], whole[1]), 0)], "@markTone", o=18, **move),
        filled("wave", bars(LANE0 + 5, LANE1 - 5, 70.0, tall, 3.0), "@waveNow", **move),
    ], o=o)


# ---------------------------------------------------------------------------------------------------------
# 2. Stage: the rail's tiles turn lanes on, and the line between two lanes is dragged to share the room.

def scene_stage():
    tap, grab, drop = 22, 66, 88
    out0, out1 = 151, 167
    up = show(4, 14, out0, out1)
    gx, g0, g1 = 169.0, 93.0, 107.0              # the line between the lanes, before and after the drag

    lit = back((tap + 1, 0, "out"), (tap + 8, 100))
    song = song_lane([(tap, 18, 44)], 20261220, up, ((104.0, 11.0), (196.0, 15.0)), lens=(148.0, 214.0))
    zoom = zoom_lane([(tap + 4, 50, 146, "soft"), (tap + 24, 50, 90, "lin"), (grab + 2, 50, 90, "inout"), (drop, 50, 104)],
                     20261227, up, (146.0, 186.0))

    def stem(nm, n, icon, wave, token):
        tops = ((96.0, 119.0), (110.0, 126.0)) if n == 0 else ((123.0, 146.0), (130.0, 146.0))
        pos, size, move = stretch([(grab + 2,) + tops[0] + ("inout",), (drop,) + tops[1]], tops[0])
        y = sum(tops[0]) / 2.0
        y1 = sum(tops[1]) / 2.0
        ride = back((grab + 2, (0, 0), "inout"), (drop, (0, y1 - y)))
        t = tap + 13 + 5 * n
        return layer(nm, [filled("well", [rc(pos, size, 5)], "@well")]
                     + [dict(g, it=g["it"][:-1] + [tr(p=ride)]) for g in icon(66.0, y, token)]
                     + [filled("wave", wave(y), token, **move)],
                     p=back((t, (0, 7), "out"), (t + 14, (0, 0))), o=show(t, t + 10, out0, out1))

    def voice(y):
        return bars(80, LANE1 - 6, y, [17.0 * h for h in levels(42, 41, 0.3, 1.0,
                                       lambda u: 0.16 + 0.84 * max(0.0, math.sin(u * 15.0)) ** 0.6)], 2.0)

    def hits(y):
        return [rc((84 + 24.0 * k + 4.0 * j, y), (2.0, h), 1.0) for k in range(8) for j, h in enumerate((16, 9, 5, 2.5))]

    def small_mic(x, y, token):
        return [filled("icon", [rc((x, y - 1.6), (4, 7), 2)], token),
                stroked("icon stand", [sh([(x - 3.6, y - 0.6), (x, y + 3.2), (x + 3.6, y - 0.6)],
                                          i=[(0, 0), (-2, 0), (0, 2)], o=[(0, 2), (2, 0), (0, 0)]),
                                       sh([(x, y + 3.2), (x, y + 5.2)])], token, 1.2)]

    lanes = [stem("lane vocal", 0, small_mic, voice, "@waveNow"),
             stem("lane drums", 1, lambda x, y, token: drum_icon(x, y, token, d=9.0, w=1.2), hits, "@dim")]

    at = back((grab + 2, (gx, g0), "inout"), (drop, (gx, g1)))
    held = Anim((grab - 2, 0, "out"), (grab + 4, 100, "lin"), (drop + 2, 100, "inout"), (drop + 14, 0))
    grip = layer("grip", [
        stroked("line", [sh([(LANE0 + 2, g0), (LANE1 - 2, g0)])], "@waveNow", 1.5, o=held, p=at, a=(gx, g0)),
        filled("grip", [rc((gx, g0), (26, 3.5), 1.75)], "@waveNow", p=at, a=(gx, g0)),
    ], o=show(tap + 22, tap + 32, out0, out1))

    hand = pointer(
        p=back((4, (62, 122), "out"), (19, (RAIL_X, TILE_YS[2]), "lin"), (tap + 14, (RAIL_X, TILE_YS[2]), "inout"),
               (grab - 6, (gx, g0), "lin"), (grab + 2, (gx, g0), "inout"), (drop, (gx, g1), "lin"),
               (drop + 6, (gx, g1), "soft"), (drop + 20, (gx + 16, g1 + 12))),
        s=Anim((tap, (100, 100), "soft"), (tap + 4, (84, 84), "out"), (tap + 12, (100, 100), "lin"),
               (grab - 4, (100, 100), "soft"), (grab + 1, (84, 84), "lin"), (drop, (84, 84), "out"),
               (drop + 8, (100, 100))),
        o=show(4, 12, out0, out1))

    return comp("spotlight-stage", [
        window(154.0, up), rail(154.0, (100, 0, lit, 0), up), *song, zoom, *lanes, grip,
        ring_layer("tap ripple", (RAIL_X, TILE_YS[2]), tap, "@waveNow", d0=8, d1=26, w=1.75, last=20), hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 3. Panel: three tabs on one side panel. The markers, what the check-up found, the finished song.

def scene_panel():
    tap1, tap2 = 34, 76
    out0, out1 = 152, 168
    up = show(4, 14, out0, out1)
    px0, px1, edge = 125.0, 281.0, 117.0         # the panel's content and its left line
    tabs = (151.0, 203.0, 255.0)
    ty, cell = 30.0, 52.0

    # What the panel is beside: the lanes, quiet.
    left0, left1 = 18.0, 109.0
    lanes = [filled("well 1", [box_rc((left0, 18, left1, 44), 5)], "@waveFill"),
             filled("wave 1", bars(left0 + 4, left1 - 4, 31, [19 * h for h in levels(24, 91, 0.35, 1.0, song_shape)], 1.9),
                    "@wave"),
             filled("well 2", [box_rc((left0, 50, left1, 96), 5)], "@waveFill"),
             filled("wave 2", bars(left0 + 5, left1 - 5, 73, [36 * h for h in levels(15, 17, 0.3, 1.0)], 3.0), "@wave"),
             filled("well 3", [box_rc((left0, 102, left1, 121), 5)], "@well"),
             filled("wave 3", bars(left0 + 5, left1 - 5, 111.5, [13 * h for h in levels(20, 5, 0.2, 1.0)], 2.0), "@edge"),
             filled("well 4", [box_rc((left0, 127, left1, 146), 5)], "@well"),
             filled("wave 4", bars(left0 + 5, left1 - 5, 136.5, [13 * h for h in levels(20, 77, 0.2, 1.0)], 2.0), "@edge"),
             filled("span", [box_rc((52, 50, 70, 96), 0)], "@markTone", o=18)]
    beside = layer("lanes", lanes, o=up)
    line = layer("panel edge", [stroked("line", [sh([(edge, 11), (edge, 153)])], "@hairline", 1.0, lc=1),
                                filled("grip", [rc((edge, 82), (3.5, 24), 1.75)], "@edge")], o=up)

    # The tabs: one groove, one pill that slides.
    def tab_glyph(n, token, o):
        x, y = tabs[n] - 11.0, ty
        if n == 0:       # a flag
            g = [stroked("tab 1 sign", [sh([(x - 3, y + 5), (x - 3, y - 4.6), (x + 4, y - 4.6), (x + 1.8, y - 1.7),
                                            (x + 4, y + 1.2), (x - 3, y + 1.2)])], token, 1.3, o=o)]
        elif n == 1:     # a lens
            g = [stroked("tab 2 sign", [el((x - 0.8, y - 0.8), (7.6, 7.6)), sh([(x + 2.1, y + 2.1), (x + 4.8, y + 4.8)])],
                         token, 1.3, o=o)]
        else:            # a disc
            g = [stroked("tab 3 sign", [el((x, y), (9.6, 9.6)), el((x, y), (2.6, 2.6))], token, 1.3, o=o)]
        return g + [filled("tab %d word" % (n + 1), [rc((tabs[n] + 7.5, y), (18, 3.4), 1.7)], token, o=o)]

    lit = (back((tap1 + 2, 100, "soft"), (tap1 + 12, 0)),
           Anim((tap1 + 2, 0, "soft"), (tap1 + 12, 100, "lin"), (tap2 + 2, 100, "soft"), (tap2 + 12, 0)),
           back((tap2 + 2, 0, "soft"), (tap2 + 12, 100)))

    def unlit(v):
        return Anim(*[(f[0], 100 - f[1]) + tuple(f[2:]) for f in v.frames])

    pill = [rc(back((tap1 + 2, (tabs[0], ty), "inout"), (tap1 + 16, (tabs[1], ty), "lin"),
                    (tap2 + 2, (tabs[1], ty), "inout"), (tap2 + 16, (tabs[2], ty))), (cell - 2, 20), 5.5)]
    groove = [filled("groove", [box_rc((px0 - 1, 18, px1 + 1, 42), 7.5)], "@well"),
              filled("pill", pill, "@waveFill"), stroked("pill edge", pill, "@waveEdge", 1.0)]
    for n in range(3):
        groove += tab_glyph(n, "@dim", unlit(lit[n])) + tab_glyph(n, "@waveNow", lit[n])
    strip = layer("tabs", groove, o=up)

    def page(nm, groups, t_in, t_out):
        """A page comes from the right a little and goes without moving on."""
        o = [(4, 0, "out"), (14, 100, "lin")] if t_in is None else [(t_in + 6, 0, "out"), (t_in + 16, 100, "lin")]
        o += [(out0, 100, "inout"), (out1, 0)] if t_out is None else [(t_out + 2, 100, "soft"), (t_out + 9, 0)]
        p = (0, 0) if t_in is None else back((t_in + 6, (9, 0), "out"), (t_in + 22, (0, 0)))
        return layer(nm, groups, p=p, o=Anim(*o))

    tops = (48.0, 82.5, 117.0)

    def row(n, top, h=29.0):
        box = [box_rc((px0, top, px1, top + h), 6)]
        return [filled("row %d" % n, box, "@waveFill", o=55), stroked("row %d edge" % n, box, "@hairline", 1.0)]

    def words(n, x, y, w, w2):
        return [filled("words %d" % n, [rc((x + w / 2.0, y - 4), (w, 3.6), 1.8)], "@sub"),
                filled("more %d" % n, [rc((x + w2 / 2.0, y + 4), (w2, 3), 1.5)], "@faint")]

    markers = []
    for n, (top, w, w2) in enumerate(zip(tops, (58, 42, 66), (84, 70, 52))):
        y = top + 14.5
        markers += row(n + 1, top) + [
            filled("number %d" % (n + 1), [rc((px0 + 14, y), (13, 13), 4)], "@markTone", o=18),
            stroked("number %d edge" % (n + 1), [rc((px0 + 14, y), (13, 13), 4)], "@markTone", 1.2),
            filled("number %d dot" % (n + 1), [el((px0 + 14, y), (4, 4))], "@markTone"),
        ] + words(n + 1, px0 + 28, y, w, w2) + [
            stroked("go %d" % (n + 1), [sh([(px1 - 13, y - 3.5), (px1 - 9.5, y), (px1 - 13, y + 3.5)])], "@faint", 1.4)]

    checkup = [filled("song well", [box_rc((px0, tops[0], px1, tops[0] + 29), 6)], "@waveFill"),
               filled("song wave", bars(px0 + 5, px1 - 5, tops[0] + 14.5,
                                        [21 * h for h in levels(38, 20261220, 0.35, 1.0, song_shape)], 2.0), "@wave"),
               filled("finds", [box_rc((163, tops[0], 173, tops[0] + 29), 0), box_rc((233, tops[0], 245, tops[0] + 29), 0)],
                      "@markTone", o=24),
               filled("find dots", [el((168, tops[0] + 5), (5, 5)), el((239, tops[0] + 5), (5, 5))], "@markTone")]
    for n, (top, w, w2) in enumerate(zip(tops[1:], (50, 62), (76, 58))):
        y = top + 14.5
        checkup += row(n + 2, top) + [
            filled("play %d ground" % n, [el((px0 + 14, y), (15, 15))], "@waveNow"),
            filled("play %d" % n, [sh([(px0 + 12.2, y - 3.2), (px0 + 17.4, y), (px0 + 12.2, y + 3.2)], closed=True)],
                   "@primaryInk"),
        ] + words(n + 2, px0 + 28, y, w, w2) + [filled("find %d" % n, [el((px1 - 12, y), (6, 6))], "@markTone")]

    master = []
    for n, (y, at) in enumerate(((57.0, 0.70), (77.0, 0.46), (97.0, 0.84))):
        x0, x1 = px0 + 24, px1 - 4
        knob = x0 + (x1 - x0) * at
        master += [filled("fader %d sign" % n, [el((px0 + 7, y), (7, 7))], "@faint"),
                   filled("fader %d bed" % n, [box_rc((x0, y - 1.75, x1, y + 1.75), 1.75)], "@edge"),
                   filled("fader %d" % n, [box_rc((x0, y - 1.75, knob, y + 1.75), 1.75)], "@waveNow"),
                   filled("fader %d knob" % n, [el((knob, y), (11, 11))], "@lane"),
                   stroked("fader %d knob edge" % n, [el((knob, y), (10, 10))], "@waveNow", 1.75)]
    master += [filled("button", [box_rc((px0, tops[2], px1, tops[2] + 29), 7)], "@ink"),
               stroked("check", [check_path(px0 + 56, tops[2] + 14.5, 10)], "@primaryInk", 2.0,
                       trim=tm(e=back((tap2 + 20, 0, "out"), (tap2 + 34, 100)))),
               filled("button word", [rc((px0 + 89, tops[2] + 14.5), (40, 4), 2)], "@primaryInk")]

    hand = pointer(
        p=back((8, (226, 96), "out"), (28, (tabs[1], ty + 2), "lin"), (tap1 + 16, (tabs[1], ty + 2), "inout"),
               (tap2 - 6, (tabs[2], ty + 2), "lin"), (tap2 + 10, (tabs[2], ty + 2), "soft"), (tap2 + 28, (264, 52))),
        taps=(tap1, tap2), o=show(8, 18, out0, out1))

    return comp("spotlight-panel", [
        window(154.0, up), beside, line, strip,
        page("page markers", markers, None, tap1), page("page checkup", checkup, tap1, tap2),
        page("page master", master, tap2, None),
        ring_layer("tap ripple 1", (tabs[1], ty), tap1, "@waveNow", d0=7, d1=21, last=18),
        ring_layer("tap ripple 2", (tabs[2], ty), tap2, "@waveNow", d0=7, d1=21, last=18),
        hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 4. Save: press the save button; the fixes go out as a new file.

def scene_save():
    tx, ty = 160.0, 28.0                         # the tap; the tour's own ring is around the real button
    dx, dy = 74.0, 82.0                          # the new file
    tap = 40
    out0, out1 = 152, 168

    # From under the button, down and to the left, to the file.
    curve = sh([(146, 52), (102, dy)], o=[(0, 21), (0, 0)], i=[(0, 0), (23, 0)])
    flow = layer("flow", stack(edged("curve", [curve], "@waveNow", 2.0,
                                     trim=tm(e=back((tap + 8, 0, "inout"), (tap + 34, 100))))),
                 o=show(tap + 8, tap + 10, out0, out1))
    head = layer("flow head", stack(edged("head", [sh([(107.5, dy - 4.75), (102, dy), (107.5, dy + 4.75)])],
                                          "@waveNow", 2.0)), o=show(tap + 29, tap + 36, out0, out1))

    # A sheet with a turned corner and the song on it: a file of its own, beside the original.
    x0, y0, x1, y1, fold = dx - 16, dy - 20, dx + 16, dy + 20, 9.0
    sheet = [sh([(x0 + 4, y0), (x1 - fold, y0), (x1, y0 + fold), (x1, y1 - 4), (x1 - 4, y1), (x0 + 4, y1), (x0, y1 - 4),
                 (x0, y0 + 4)],
                i=[(-2.2, 0), (0, 0), (0, 0), (0, 0), (2.2, 0), (0, 0), (0, 2.2), (0, 0)],
                o=[(0, 0), (0, 0), (0, 0), (0, 2.2), (0, 0), (-2.2, 0), (0, 0), (0, -2.2)], closed=True)]
    corner = [sh([(x1 - fold, y0 + 1), (x1 - fold, y0 + fold), (x1 - 1, y0 + fold)])]
    grow = popped(tap + 34, out0, out1, lo=60, over=106)
    saved = layer("saved", card(sheet, lane=94) + [
        stroked("corner", corner, "@edge", 1.0),
        filled("song", [rc((dx - 9 + 4.5 * n, dy + 3), (2.4, h), 1.2) for n, h in enumerate((7, 14, 19, 11, 6))],
               "@waveNow"),
    ], p=(dx, dy), a=(dx, dy), s=grow, o=show(tap + 34, tap + 40, out0, out1))
    cx, cy = dx + 14, dy + 16
    done = layer("saved check", [
        filled("disc edge", [el((cx, cy), (20, 20))], EDGE),
        filled("disc", [el((cx, cy), (16, 16))], "@waveNow"),
        stroked("check", [check_path(cx, cy, 8)], "@primaryInk", 2.0,
                trim=tm(e=back((tap + 54, 0, "out"), (tap + 66, 100)))),
    ], p=(cx, cy), a=(cx, cy), s=popped(tap + 48, out0, out1), o=show(tap + 48, tap + 54, out0, out1))

    hand = pointer(
        p=back((12, (114, 92), "soft"), (36, (tx, ty), "lin"), (tap + 8, (tx, ty), "soft"),
               (tap + 22, (176, 44))),          # after the press it steps off the button's label
        taps=(tap,), o=show(4, 14, out0, out1))

    return comp("spotlight-save", [
        flow, head, saved, done,
        ripple("tap ripple", (tx, ty), tap, "@waveNow", d1=28),
        hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 5. Guide, the detail button on the left rail: pressing it folds the detail lanes away and the whole song takes
#    the stage. Its markers stay where they are, and the same tile opens the lanes again.

def scene_detail_toggle():
    by = TILE_YS[0]
    tap1, tap2 = 20, 66
    out0, out1 = 149, 165
    up = show(4, 12, out0, out1)
    marks = ((92.0, 10.0), (173.0, 14.0), (236.0, 9.0))

    lit = Anim((tap1 + 1, 100, "soft"), (tap1 + 8, 0, "lin"), (tap2 + 1, 0, "soft"), (tap2 + 8, 100))
    song = song_lane([(tap1 + 6, 18, 44, "soft"), (tap1 + 28, 18, 138, "lin"), (tap2 + 4, 18, 138, "soft"),
                      (tap2 + 24, 18, 44)], 20261221, up, marks)
    lanes_o = Anim((4, 0, "out"), (12, 100, "lin"), (tap1 + 3, 100, "soft"), (tap1 + 11, 0, "lin"),
                   (tap2 + 16, 0, "out"), (tap2 + 28, 100, "lin"), (out0, 100, "inout"), (out1, 0))
    zoom = zoom_lane([(0, 50, 98)], 20261228, lanes_o, (146.0, 184.0))

    # The spectrogram: three rows of cells, soft, middling and loud.
    cols, left, step = 27, LANE0 + 5, (LANE1 - LANE0 - 10) / 27.0
    energy, cells = levels(cols * 3, 20261234, 0.0, 1.0), ([], [], [])
    for r in range(3):
        for c in range(cols):
            e = energy[r * cols + c] * (0.55 + 0.45 * song_shape(c / float(cols - 1))) + 0.14 * r
            cells[0 if e < 0.38 else 1 if e < 0.68 else 2].append(
                rc((left + step * (c + 0.5), 112.5 + 8.5 * r), (step - 1.6, 7.0), 1.5))
    spectrum = layer("lane spectrum", [
        filled("well", [box_rc((LANE0, 104, LANE1, 138), 5)], "@well"),
        filled("cells soft", cells[0], "@waveNow", o=20), filled("cells mid", cells[1], "@waveNow", o=50),
        filled("cells loud", cells[2], "@waveNow", o=90)], o=lanes_o)

    # Folded: each marker answers once. Nothing was lost.
    still = [ring_layer("marker ping %d" % (n + 1), (x, 24.0), tap1 + 27 + 4 * n, "@markTone", d0=7, d1=18)
             for n, (x, _) in enumerate(marks)]

    hand = pointer(
        p=back((4, (62, 66), "out"), (17, (RAIL_X, by), "lin"), (tap1 + 10, (RAIL_X, by), "inout"),
               (tap1 + 26, (34, 126), "lin"), (tap2 - 16, (34, 126), "inout"), (tap2 - 3, (RAIL_X, by), "lin"),
               (tap2 + 9, (RAIL_X, by), "soft"), (tap2 + 26, (34, 126))),
        taps=(tap1, tap2), o=show(4, 12, out0, out1))

    return comp("guide-detail-toggle", [
        window(146.0, up), rail(146.0, (lit, 100, 0, 0), up), *song, zoom, spectrum, *still,
        ring_layer("tap ripple fold", (RAIL_X, by), tap1, "@waveNow", d0=8, d1=26, w=1.75, last=20),
        ring_layer("tap ripple open", (RAIL_X, by), tap2, "@waveNow", d0=8, d1=26, w=1.75, last=20),
        hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 6. Guide, stems: three lanes. The lamp plays one alone; the note opens its notes.

def scene_stems():
    x0, x1 = 12.0, 288.0
    icon_x, wave0, wave1, solo_x, note_x = 30.0, 50.0, 226.0, 246.0, 270.0
    tops = (10.0, 48.0, 86.0)
    tap1, tap2 = 28, 64
    out0, out1 = 151, 167

    def lane(nm, n, groups):
        top, t = tops[n], 4 + 4 * n
        cy = top + 16.0
        return layer(nm, groups, p=(150, cy), a=(150, cy),
                     s=popped(t, out0, out1, lo=92, over=101.5, up=8, settle=6), o=show(t, t + 6, out0, out1))

    def dim():
        """The lanes that are not heard: what is on them steps back to 32 %. Their cards stay."""
        return back((tap1 + 4, 100, "soft"), (tap1 + 18, 32))

    def frame(n):
        cy = tops[n] + 16.0
        return cy, [box_rc((x0, tops[n], x1, tops[n] + 32), 9)], \
            [filled("chip", [rc((icon_x, cy), (20, 20), 6)], "@well", o=100 if n == 0 else dim())]

    # The voice: its lamp comes on, then its note badge.
    cy, body, chip = frame(0)
    heights = [20.0 * h for h in levels(44, 97, 0.22, 1.0, lambda u: 0.25 + 0.75 * abs(math.sin(u * 10.2)) ** 0.8)]
    badge = [rc((note_x, cy), (18, 18), 5.5)]
    noted = back((tap2 + 2, 0, "out"), (tap2 + 8, 100))
    vocal = lane("lane vocal", 0, card(body, lane=92) + [
        filled("lit tint", body, "@waveNow", o=back((tap1 + 2, 0, "out"), (tap1 + 14, 10))),
        stroked("lit border", body, "@waveNow", 1.0, o=back((tap1 + 2, 0, "out"), (tap1 + 12, 100))),
    ] + chip + mic_icon(icon_x, cy, "@waveNow") + [
        filled("wave", bars(wave0, wave1, cy, heights, 2.25), "@waveNow"),
        stroked("lamp", [el((solo_x, cy), (12, 12))], "@edge", 1.25),
        stroked("lamp lit", [el((solo_x, cy), (12, 12))], "@waveNow", 1.25, o=back((tap1 + 2, 0, "out"), (tap1 + 8, 100))),
        filled("lamp dot", [el((solo_x, cy), (6.5, 6.5))], "@waveNow", o=back((tap1 + 2, 0, "out"), (tap1 + 7, 100)),
               p=(solo_x, cy), a=(solo_x, cy), s=back(*pop(tap1 + 2, lo=50, over=118, up=6, settle=5))),
        stroked("badge", badge, "@edge", 1.0),
        filled("badge lit", badge, "@waveNow", o=noted),
    ] + note_icon(note_x - 0.6, cy, "@sub", o=back((tap2 + 2, 100, "out"), (tap2 + 8, 0)))
      + note_icon(note_x - 0.6, cy, "@primaryInk", nm="note lit", o=noted))

    # Drums: hits that die away. Bass: a slow wave.
    cy, body, chip = frame(1)
    beat = []
    for k in range(6):
        strong = (18, 10, 6, 3.5) if k % 2 == 0 else (12, 7, 4, 2.5)
        beat += [rc((56 + 29.0 * k + 4.0 * j, cy), (2.25, h), 1.125) for j, h in enumerate(strong)]
    drum = lane("lane drum", 1, card(body, lane=92) + chip + drum_icon(icon_x, cy, "@sub", d=12.0, o=dim()) + [
        filled("wave", beat, "@sub", o=dim()),
        stroked("lamp", [el((solo_x, cy), (12, 12))], "@edge", 1.25, o=dim()),
    ])
    cy, body, chip = frame(2)
    swing = (0, -6.5, 6.5, -6.5, 6.5, -6.5, 6.5, -6.5, 6.5, -6.5, 6.5, 0)
    bass = lane("lane bass", 2, card(body, lane=92) + chip + bass_icon(icon_x, cy, "@sub", o=dim()) + [
        stroked("wave", [smooth_path(wave_pts(wave0, wave1, cy, swing))], "@sub", 2.0, o=dim()),
        stroked("lamp", [el((solo_x, cy), (12, 12))], "@edge", 1.25, o=dim()),
    ])

    # The notes of the voice, in a strip of their own.
    top, t = 126.0, tap2 + 4
    cy = top + 16.0
    strip = layer("note strip", card([box_rc((x0, top, x1, top + 32), 9)], "@waveNow", lane=92) + [
        filled("chip", [rc((icon_x, cy), (20, 20), 6)], "@well"),
    ] + note_icon(icon_x - 0.6, cy, "@waveNow") + [
        stroked("rows", [sh([(wave0, y), (278, y)]) for y in (cy - 8, cy, cy + 8)], "@hairline", 1.0),
    ], p=(150, cy), a=(150, cy), s=popped(t, out0, out1, lo=92, over=101.5, up=8, settle=6),
       o=show(t, t + 6, out0, out1))
    notes = []
    for n, (a, b, y) in enumerate(((54, 98, cy + 8), (102, 138, cy), (142, 204, cy - 8), (208, 258, cy))):
        t = tap2 + 12 + 5 * n
        mid = ((a + b) / 2.0, y)
        notes.append(layer("note %d" % (n + 1), [filled("bar", [box_rc((a, y - 3, b, y + 3), 3)], "@waveNow")],
                           p=mid, a=mid, s=popped(t, out0, out1, lo=55, over=108, up=7, settle=5),
                           o=show(t, t + 5, out0, out1)))

    hand = pointer(
        p=back((8, (204, 70), "out"), (24, (solo_x, 26), "lin"), (tap1 + 20, (solo_x, 26), "inout"),
               (tap2 - 4, (note_x, 26), "lin"), (tap2 + 8, (note_x, 26), "soft"), (tap2 + 22, (277, 40))),
        taps=(tap1, tap2), o=show(8, 16, out0, out1))

    return comp("guide-stems", [
        vocal, drum, bass, strip, *notes,
        ripple("tap ripple solo", (solo_x, 26), tap1, "@waveNow", d0=12, d1=26),
        ripple("tap ripple notes", (note_x, 26), tap2, "@waveNow", d0=12, d1=26),
        hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 7. Guide, an opened marker: say what kind of sound it is, a fix is made, hear both, keep one.

def scene_marker():
    tap1, tap2, tap3 = 20, 58, 94
    out0, out1 = 152, 168
    ky, fy, cy = 26.0, 76.0, 130.0               # the three cards' middle lines
    morph0, morph1 = tap1 + 10, tap1 + 36

    # The kinds of sound, as pills: scratchy, a beat, a note, an ending.
    centres = (49.0, 116.0, 183.0, 250.0)
    icons = (zigzag_icon, lambda x, y, tok: drum_icon(x, y, tok, d=9.0), note_icon, fade_icon)
    pills = []
    for n, (cx, icon) in enumerate(zip(centres, icons)):
        pills += [stroked("pill %d" % (n + 1), [rc((cx, ky), (58, 20), 10)], "@edge", 1.0)] \
            + [dict(g, nm="%s %d" % (g["nm"], n + 1)) for g in icon(cx - 17, ky, "@sub")] \
            + [filled("label %d" % (n + 1), [rc((cx + 8, ky), (26, 4), 2)], "@faint")]
    kinds = layer("kinds", card([box_rc((12, 10, 288, 42), 9)]) + pills, o=show(4, 12, out0, out1))
    first = [rc((centres[0], ky), (58, 20), 10)]
    chosen = layer("kind chosen", [
        filled("ground", first, "@lane"),
        filled("tint", first, "@markTone", o=14),
        stroked("ring", first, "@markTone", 1.5),
    ] + zigzag_icon(centres[0] - 17, ky, "@markTone") + [
        filled("label", [rc((centres[0] + 8, ky), (26, 4), 2)], "@ink"),
    ], p=(centres[0], ky), a=(centres[0], ky), s=popped(tap1 + 2, out0, out1, lo=90, over=105, up=8, settle=6),
       o=show(tap1 + 2, tap1 + 8, out0, out1))

    # The marked part: rough, then the fix.
    rough = sh(wave_pts(104, 196, fy, (0, -13, 8, -17, 15, -6, 16, -14, 5, -15, 11, -8, 0)))
    clean = smooth_path(wave_pts(104, 196, fy, (0, -5, 0, 6, 0, -6.5, 0, 6.5, 0, -6, 0, 5, 0)))

    def shape():
        return morph((morph0, rough, "soft"), (morph1, clean, "lin"), (RESET, clean, "lin"), (OP, rough))

    before = [14.0 * h for h in levels(18, 5, 0.3, 1.0)]
    after = [14.0 * h for h in levels(18, 9, 0.3, 1.0)]
    span = [box_rc((98, 57, 202, 95), 7)]
    fix = layer("fix", card([box_rc((12, 50, 288, 102), 9)]) + [
        filled("before", bars(22, 94, fy, before), "@wave"),
        filled("after", bars(206, 278, fy, after), "@wave"),
        filled("span rough", span, "@markTone", o=back((morph0 + 6, 14, "soft"), (morph0 + 20, 0))),
        filled("span clean", span, "@waveNow", o=back((morph0 + 6, 0, "soft"), (morph0 + 20, 12))),
        stroked("rough", [shape()], "@markTone", 2.0, o=back((morph0 + 6, 100, "soft"), (morph0 + 20, 0))),
        stroked("clean", [shape()], "@waveNow", 2.25, o=back((morph0 + 6, 0, "soft"), (morph0 + 20, 100))),
    ], o=show(8, 16, out0, out1))

    # Original or fix: a switch. Then the button that keeps the one that sounds better.
    track = [rc((64, cy), (76, 24), 12)]
    choose = layer("choose", card([box_rc((12, 110, 288, 150), 9)]) + [
        filled("track", track, "@well"),
        stroked("track border", track, "@edge", 1.0),
    ], o=show(12, 20, out0, out1))
    knob = [rc((46, cy), (36, 20), 10)]
    slide = layer("switch knob", [filled("knob", knob, "@surface"), stroked("knob border", knob, "@edge", 1.0)],
                  p=back((tap2 + 2, (0, 0), "soft"), (tap2 + 16, (36, 0))), o=show(12, 20, out0, out1))
    a_path = [sh([(46 - 3.2, cy + 3.6), (46, cy - 3.6), (46 + 3.2, cy + 3.6)]), sh([(46 - 1.9, cy + 1.2), (46 + 1.9, cy + 1.2)])]
    b_path = [sh([(82 - 2.3, cy - 3.6), (82 + 0.3, cy - 3.6), (82 + 0.3, cy), (82 + 0.6, cy + 3.6), (82 - 2.3, cy + 3.6)],
                 i=[(0, 0), (0, 0), (2.3, 0), (2.6, 0), (0, 0)], o=[(0, 0), (2.3, 0), (2.6, 0), (0, 0), (0, 0)],
                 closed=True),
              sh([(82 - 2.3, cy), (82 + 0.3, cy)])]
    to_b = back((tap2 + 4, 0, "soft"), (tap2 + 14, 100))
    letters = layer("switch letters", [
        stroked("a", a_path, "@sub", 1.5),
        stroked("a on", a_path, "@ink", 1.5, o=back((tap2 + 4, 100, "soft"), (tap2 + 14, 0))),
        stroked("b", b_path, "@sub", 1.5),
        stroked("b on", b_path, "@waveNow", 1.5, o=to_b),
    ], o=show(12, 20, out0, out1))

    def sound(nm, r, half, t):
        return layer(nm, [stroked("arc", [arc_path(108, cy, r, -half, half)], "@waveNow", 1.75)],
                     o=Anim((t, 0, "out"), (t + 8, 100, "soft"), (t + 15, 35, "out"), (t + 23, 100, "lin"),
                            (out0, 100, "inout"), (out1, 0)))

    button = layer("choose button", [
        filled("button", [rc((226, cy), (104, 26), 8)], "@ink"),
        filled("label", [rc((236, cy), (40, 4.5), 2.25)], "@primaryInk", o=88),
        stroked("check", [check_path(198, cy, 11)], "@primaryInk", 2.25,
                trim=tm(e=back((tap3 + 4, 0, "out"), (tap3 + 16, 100)))),
    ], p=(226, cy), a=(226, cy),
       s=Anim((tap3, (100, 100), "soft"), (tap3 + 4, (96, 96), "out"), (tap3 + 12, (100, 100))),
       o=show(12, 20, out0, out1))

    hand = pointer(
        p=back((6, (96, 66), "out"), (16, (53, 29), "lin"), (tap1 + 14, (53, 29), "inout"), (tap2 - 4, (86, 131), "lin"),
               (tap2 + 16, (86, 131), "inout"), (tap3 - 4, (264, 131))),
        taps=(tap1, tap2, tap3), o=show(6, 14, out0, out1))

    return comp("guide-marker", [
        kinds, chosen, fix, choose, slide, letters,
        sound("sound near", 7.0, 40, tap2 + 10), sound("sound far", 12.0, 36, tap2 + 14),
        button,
        ripple("tap ripple kind", (53, 29), tap1, "@markTone", d0=10, d1=26),
        ripple("tap ripple switch", (86, 131), tap2, "@waveNow", d0=10, d1=26),
        ripple("tap ripple choose", (264, 131), tap3, "@waveNow", d0=10, d1=24),
        hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 8. Guide, the checkup: the song is read through, what sounds off is listed, and each find can be heard
#    and handed on to be fixed.

def scene_checkup():
    out0, out1 = 152, 168
    sy = 33.0                                    # the song's middle line
    spots = (84.0, 216.0)
    beam0, beam1 = 8, 60                         # the beam runs x 20 -> 280
    tap_play, tap_fix = 78, 94

    def passes(x):
        return int(round(beam0 + (x - 20.0) / 260.0 * (beam1 - beam0)))

    heights = [24.0 * h for h in levels(65, 11, 0.3, 1.0, song_shape)]
    xs = [20 + 4.0 * (k + 0.5) for k in range(65)]
    odd = {}
    for n, x in enumerate(spots):
        near = sorted(range(65), key=lambda k: abs(xs[k] - x))[:4]
        for k, h in zip(sorted(near), ((30, 13, 36, 19), (17, 35, 12, 31))[n]):
            heights[k] = float(h)
            odd.setdefault(n, []).append(k)
    song = layer("song", card([box_rc((12, 10, 288, 56), 9)]) + [
        filled("wave", bars(20, 280, sy, heights), "@wave"),
    ], o=show(4, 12, out0, out1))

    beam = layer("beam", [
        filled("glow far", [box_rc((13, 13.5, 27, 52.5), 3)], "@waveNow", o=12),
        filled("glow near", [box_rc((17, 13.5, 23, 52.5), 2)], "@waveNow", o=22),
        stroked("core", [sh([(20, 14.5), (20, 51.5)])], "@waveNow", 1.75),
    ], p=back((beam0, (0, 0), "lin"), (beam1, (260, 0))), o=show(beam0 - 2, beam0 + 3, beam1 - 3, beam1 + 3))

    def snippet(x0, amps):
        return sh(wave_pts(x0 + 6, x0 + 108, 104, amps))

    def find(n, x0, t):
        """A find's card; it comes out of the pin that fell from its place in the song."""
        pin = (spots[n], 66.0)
        amps = ((0, -3, 2, -6, 5, -2, 6, -5, 2, -4, 3, -1, 0), (0, 2, -4, 6, -3, 5, -6, 2, -5, 4, -2, 1, 0))[n]
        pill = [rc((x0 + 82, 130), (84, 18), 9)]
        return layer("find %d" % (n + 1), card([box_rc((x0, 66, x0 + 134, 150), 9)]) + [
            filled("pin edge", [el(pin, (10.5, 10.5))], EDGE),
            filled("pin", [el(pin, (7, 7))], "@markTone"),
            filled("title", [rc((x0 + 33, 80), (42, 4.5), 2.25)], "@ink", o=82),
            filled("sub", [rc((x0 + 26, 88), (28, 3.5), 1.75)], "@faint"),
            filled("time", [rc((x0 + 111, 84), (26, 11), 5.5)], "@well"),
            filled("snippet", [box_rc((x0 + 10, 95, x0 + 124, 113), 5)], "@well"),
            stroked("snippet wave", [snippet(x0 + 10, amps)], "@markTone", 1.5),
            filled("play", [el((x0 + 20, 130), (18, 18))], "@well"),
            stroked("play border", [el((x0 + 20, 130), (18, 18))], "@edge", 1.0),
            filled("play glyph", [sh([(x0 + 17.6, 125.9), (x0 + 17.6, 134.1), (x0 + 24.4, 130)], closed=True)], "@ink"),
            filled("fix tint", pill, "@waveNow", o=12),
            stroked("fix border", pill, "@waveNow", 1.25),
            filled("fix spark", [spark_path(x0 + 56, 130, 4.5)], "@waveNow"),
            filled("fix label", [rc((x0 + 88, 130), (36, 4), 2)], "@waveNow"),
        ], p=pin, a=pin, s=popped(t, out0, out1, lo=88, over=102, up=8, settle=6), o=show(t, t + 6, out0, out1))

    found = []
    for n, x in enumerate(spots):
        t = passes(x)
        spot = (x, sy)
        found += [
            # The bars that sound off turn coral as the beam passes; a ring answers there.
            layer("rough %d" % (n + 1), [filled("bars", [rc((xs[k], sy), (2.0, heights[k]), 1.0) for k in odd[n]],
                                               "@markTone")], o=show(t, t + 5, out0, out1)),
            ring_layer("ping %d" % (n + 1), spot, t, "@markTone", d0=8, d1=30, last=20, peak=90),
            # A dotted line down to its card, and the dot that falls along it.
            layer("trail %d" % (n + 1), stack(edged("dots", [sh([(x, 52.5), (x, 60.0)])], "@markTone", 1.5,
                                                    trim=tm(e=back((t + 5, 0, "soft"), (t + 13, 100))), dash=(0.1, 3.75))),
                  o=show(t + 5, t + 7, out0, out1)),
            layer("drop %d" % (n + 1), [filled("dot edge", [el(spot, (9.5, 9.5))], EDGE),
                                        filled("dot", [el(spot, (6.5, 6.5))], "@markTone")],
                  p=back((t + 2, (0, 0), "soft"), (t + 14, (0, 33))),
                  o=Anim((t + 1, 0, "lin"), (t + 3, 100, "lin"), (t + 14, 100, "lin"), (t + 19, 0))),
            find(n, (12.0, 154.0)[n], t + 12),
        ]

    # Hear the first find, then hand it on to be fixed.
    playing = layer("play lit", [
        filled("disc", [el((32, 130), (18, 18))], "@ink"),
        filled("pause", [rc((29.7, 130), (2.3, 7.5), 1.15), rc((34.3, 130), (2.3, 7.5), 1.15)], "@primaryInk"),
    ], o=show(tap_play + 2, tap_play + 6, out0, out1))
    head = layer("playhead", [stroked("head", [sh([(28, 97.5), (28, 110.5)])], "@ink", 1.25)],
                 p=back((tap_play + 3, (0, 0), "lin"), (tap_play + 17, (102, 0))),
                 o=Anim((tap_play + 3, 0, "lin"), (tap_play + 5, 100, "lin"), (tap_play + 15, 100, "lin"),
                        (tap_play + 19, 0)))
    pill = [rc((94, 130), (84, 18), 9)]
    fixing = layer("fix lit", [
        filled("fill", pill, "@waveNow"),
        filled("label", [rc((100, 130), (36, 4), 2)], "@primaryInk"),
        stroked("check", [check_path(70, 130, 9)], "@primaryInk", 2.0,
                trim=tm(e=back((tap_fix + 4, 0, "out"), (tap_fix + 13, 100)))),
    ], o=show(tap_fix + 2, tap_fix + 7, out0, out1))

    hand = pointer(
        p=back((58, (74, 112), "out"), (tap_play - 5, (35, 132), "lin"), (tap_play + 8, (35, 132), "inout"),
               (tap_fix - 3, (120, 131))),
        taps=(tap_play, tap_fix), o=show(58, 66, out0, out1))

    return comp("guide-checkup", [
        song, beam, *found, playing, head, fixing,
        ripple("tap ripple play", (35, 132), tap_play, "@ink", d0=10, d1=26),
        ripple("tap ripple fix", (120, 131), tap_fix, "@waveNow", d0=10, d1=26),
        hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 9. Guide, the master: the chosen fixes go into the song, then it is polished and brought to one level.

def scene_master():
    out0, out1 = 152, 168
    sy = 34.0
    joins = ((84.0, 14), (196.0, 18))            # where a fix goes in, and when it sets off
    unify = 32

    heights = [26.0 * h for h in levels(65, 23, 0.32, 1.0, song_shape)]
    song_bars = bars(20, 280, sy, heights)
    patches = []
    for n, (x, t) in enumerate(joins):
        patches.append(filled("patch %d" % (n + 1), [box_rc((x - 15, 15, x + 15, 53), 6)], "@markTone",
                              o=back((t + 12, 18, "soft"), (t + 22, 0))))
    song = layer("song", card([box_rc((12, 10, 288, 58), 9)]) + patches + [
        filled("wave", song_bars, "@wave"),
    ], o=show(4, 12, out0, out1))
    whole = layer("song whole", [filled("wave", song_bars, "@waveNow")], o=show(unify, unify + 16, out0, out1))

    def fix_pill(n, x, t):
        start = (x, 92.0)
        return layer("fix %d" % (n + 1), [
            filled("pill edge", [rc(start, (39.5, 21.5), 10.75)], EDGE),
            filled("pill", [rc(start, (36, 18), 9)], "@waveNow"),
            stroked("pill check", [check_path(x, 92, 9)], "@primaryInk", 2.0),
        ], p=back((t, start, "soft"), (t + 18, (x, sy))), a=start,
           s=back((t + 12, (100, 100), "soft"), (t + 21, (62, 62))),
           o=Anim((4 + 3 * n, 0, "out"), (10 + 3 * n, 100, "lin"), (t + 13, 100, "soft"), (t + 21, 0)))

    # Three faders glide to where the song sits right.
    base, reach = 138.0, 58.0
    start_at, end_at = (0.18, 0.9, 0.4), (0.6, 0.6, 0.6)
    rails, knobs = [], []
    for n, x in enumerate((46.0, 91.0, 136.0)):
        f0, f1 = 44 + 6 * n, 64 + 6 * n
        rail = [sh([(x, base), (x, base - reach)])]
        rails += [stroked("rail %d" % (n + 1), rail, "@hairline", 3.0),
                  stroked("level %d" % (n + 1), rail, "@waveNow", 3.0,
                          trim=tm(e=back((f0, 100 * start_at[n], "soft"), (f1, 100 * end_at[n]))))]
        y = base - reach * start_at[n]
        knobs.append(layer("fader %d" % (n + 1), [
            filled("knob", [rc((x, y), (22, 11), 4.5)], "@ink"),
            stroked("grip", [sh([(x - 4.5, y), (x + 4.5, y)])], "@primaryInk", 1.25),
        ], p=back((f0, (0, 0), "soft"), (f1, (0, -reach * (end_at[n] - start_at[n])))), o=show(30, 38, out0, out1)))
    faders = layer("faders", card([box_rc((12, 66, 170, 150), 9)]) + [
        stroked("ticks", [sh([(24, y), (28, y)]) for y in (80, 94.5, 109, 123.5, 138)], "@faint", 1.0),
    ] + rails, o=show(30, 38, out0, out1))

    # A stereo meter: the two sides come level at the line.
    floor, level = 140.0, 46.0

    def side(nm, x, frames):
        keys_p = [(t, (x, floor - h / 2.0), "soft") for t, h in frames]
        keys_s = [(t, (12, h), "soft") for t, h in frames]
        return filled(nm, [rc(back(*keys_p), back(*keys_s), 3)], "@waveNow")

    line = floor - level
    meter = layer("meter", card([box_rc((178, 66, 288, 150), 9)]) + [
        stroked("scale", [sh([(190, y), (194, y)]) for y in (80, 95, 110, 125, 140)], "@faint", 1.0),
        filled("well left", [box_rc((198, 78, 210, floor), 3)], "@well"),
        filled("well right", [box_rc((218, 78, 230, floor), 3)], "@well"),
        side("left", 204, ((62, 20), (80, 50), (92, level))),
        side("right", 224, ((62, 58), (78, 42), (92, level))),
        stroked("line", [sh([(194, line), (234, line)])], "@ink", 1.25),
        filled("line mark", [sh([(236.5, line), (241.5, line - 3.2), (241.5, line + 3.2)], closed=True)], "@ink"),
    ], o=show(36, 44, out0, out1))

    done = layer("done", [
        filled("disc", [el((262, 112), (22, 22))], "@waveNow"),
        stroked("check", [check_path(262, 112, 10.5)], "@primaryInk", 2.25,
                trim=tm(e=back((98, 0, "out"), (110, 100)))),
    ], p=(262, 112), a=(262, 112), s=popped(92, out0, out1), o=show(92, 98, out0, out1))

    return comp("guide-master", [
        song, whole, faders, *knobs, meter, done,
        *[fix_pill(n, x, t) for n, (x, t) in enumerate(joins)],
    ])


# ---------------------------------------------------------------------------------------------------------
# 10. Guide, the spectrogram: drag a box around a sound to mark only its band of pitch, here a thin whistle
#     high above the voice. What sounds below it is left alone.

def scene_spectrogram():
    bx0, by0, bx1, by1 = 92.0, 40.0, 218.0, 65.0         # the box: across is time, down is pitch
    arrive, press, drag0, drag1, release = 26, 30, 36, 78, 82
    out0, out1 = 152, 168

    # High-resolution rectilinear STFT time-frequency grid inside spec well's rounded corners.
    gx0, gy0, gx1, gy1 = 21.0, 21.0, 279.0, 143.0
    cols, rows = 44, 22
    col_w = (gx1 - gx0) / float(cols)
    row_h = (gy1 - gy0) / float(rows)
    grain = levels(cols * rows, 20270102, -0.05, 0.05)

    # Beat pulses, phrase windows (with discrete chord/overtone steps), and sharp percussion transients.
    beat_centers = (3.0, 14.0, 25.0, 36.0)
    transients = (8, 19, 30, 41)
    phrases = ((1, 10, 18.2), (11, 21, 18.6), (22, 32, 18.0), (33, 42, 18.4))

    def phrase_for(c):
        for a, b, fund in phrases:
            if a <= c <= b:
                return a, b, fund
        return None

    tiers = [[] for _ in range(6)]
    kept_cores = []
    tier_styles = (
        ("spec t0", "@specLow", 28),
        ("spec t1", "@specLow", 62),
        ("spec t2", "@specMid", 48),
        ("spec t3", "@specMid", 84),
        ("spec t4", "@specHot", 62),
        ("spec t5", "@specHot", 96),
    )

    def tier_for(energy):
        if energy < 0.14:
            return -1
        if energy < 0.27:
            return 0
        if energy < 0.42:
            return 1
        if energy < 0.56:
            return 2
        if energy < 0.72:
            return 3
        if energy < 0.86:
            return 4
        return 5

    for r in range(rows):
        row_tiers = []
        for c in range(cols):
            e = grain[r * cols + c]
            ph = phrase_for(c)
            fund = ph[2] if ph else 18.4

            # Continuous bass & fundamental band running across the entire spectrogram width.
            beat = max(math.exp(-((c - bc) / 2.2) ** 2) for bc in beat_centers)
            fund_amp = 0.78 + 0.22 * beat
            e += fund_amp * math.exp(-((r - fund) / 1.45) ** 2)
            # Subtle low-end body floor so rows 17..20 read as a solid horizontal energy band.
            if 17 <= r <= 20:
                e += 0.18 + 0.08 * beat

            # Crisp horizontal harmonic overtone shelves stacked above each discrete phrase note.
            if ph is not None:
                a, b, pfund = ph
                u = (c - a) / float(max(b - a, 1))
                env = 0.78 + 0.22 * math.sin(math.pi * u)
                e += env * 0.56 * math.exp(-((r - (pfund - 4.4)) / 0.78) ** 2)   # 2nd harmonic (~r 14)
                e += env * 0.36 * math.exp(-((r - (pfund - 6.8)) / 0.68) ** 2)   # 3rd harmonic (~r 11.5)
                e += env * 0.20 * math.exp(-((r - (pfund - 8.9)) / 0.58) ** 2)   # 4th harmonic (~r 9.5)

            # Narrow 1-2 column vertical broadband percussion transients rising from bottom toward mids.
            for tc in transients:
                dc = abs(c - tc)
                if dc <= 1 and r >= 7:
                    vert = max(0.0, (r - 6.0) / 14.0)
                    col_fall = 1.0 if dc == 0 else 0.42
                    e += col_fall * (0.20 + 0.46 * vert)
                elif dc == 0 and 4 <= r <= 6:
                    # Whisper-faint shimmer at the top of strong hits only.
                    e += 0.15 * max(0.0, (r - 3.0) / 4.0)

            # Hero high-frequency whistle/sibilance band: dead-straight horizontal narrow-band streak.
            if 13 <= c <= 32:
                edge_tap = 0.68 if c in (13, 32) else 1.0
                shimmer = 0.03 * grain[r * cols + c]
                if r == 5:
                    e = max(e, (0.94 + shimmer) * edge_tap if edge_tap < 1.0 else 0.94 + shimmer)
                elif r in (4, 6):
                    side = 0.28 if edge_tap < 1.0 else 0.50 + shimmer
                    e = max(e, side)

            # Keep upper sky clean except the whistle and whisper-faint transient tips.
            if r <= 3:
                e = min(e, 0.12)
            row_tiers.append(tier_for(max(0.0, min(1.0, e))))

        # Run-length merge contiguous horizontal bins of the same tier (0.2 pt bleed avoids hairlines).
        cy = gy0 + (r + 0.5) * row_h
        c = 0
        while c < cols:
            t = row_tiers[c]
            end = c + 1
            while end < cols and row_tiers[end] == t:
                end += 1
            if t >= 0:
                cx = gx0 + (c + end) * 0.5 * col_w
                w = (end - c) * col_w + 0.2
                shape_rc = rc((cx, cy), (w, row_h + 0.2), 0)
                tiers[t].append(shape_rc)
                if t == 5 and r >= 17:
                    kept_cores.append(shape_rc)
            c = end

    # Frequency gridlines and right-edge miniature plates floating cleanly over the heatmap.
    freq_ys = (48.0, 86.0, 124.0)
    freq_widths = (12.0, 10.0, 13.0)
    heatmap_groups = [filled(nm, rects, token, o=o) for (nm, token, o), rects in zip(tier_styles, tiers) if rects]

    picture = layer("spectrogram", card([box_rc((10, 10, 290, 154), 11)], lane=94) + [
        filled("spec well", [box_rc((18, 18, 282, 146), 7.5)], "@specBg", o=100),
    ] + heatmap_groups + [
        # Razor-straight luminous core highlight bar centered directly along row 5.
        filled("whistle core", [rc((155.0, 51.5), (104.0, 2.0), 1.0)], "@specHot", o=95),
        stroked("pitch lines", [sh([(22, y), (250, y)]) for y in freq_ys], "@specLow", 0.75, o=24),
        filled("freq plates", [rc((265, y), (22, 9), 3) for y in freq_ys], "@lane", o=88),
        stroked("freq plate edges", [rc((265, y), (22, 9), 3) for y in freq_ys], "@specLow", 0.75, o=32),
        filled("freq labels", [rc((265, y), (w, 2.2), 1.1) for y, w in zip(freq_ys, freq_widths)],
               "@specLabel", o=84),
        stroked("spec edge", [box_rc((18, 18, 282, 146), 7.5)], "@specLow", 0.75, o=35),
    ], o=show(4, 12, out0, out1))

    # Once the upper band is boxed, the warm fundamental band below subtly stays bright untouched.
    kept = layer("kept", [filled("kept core", kept_cores, "@specHot", o=18)],
                 o=show(release + 6, release + 20, out0, out1 - 2))

    def box_at(x, y):
        return ((bx0 + x) / 2.0, (by0 + y) / 2.0), (x - bx0, y - by0)

    (c0, s0), (c1, s1) = box_at(bx0 + 2, by0 + 2), box_at(bx1, by1)
    shape = [rc(back((drag0, c0, "inout"), (drag1, c1)), back((drag0, s0, "inout"), (drag1, s1)), 3.5)]
    box = layer("box", [filled("box tint", shape, "@markTone", o=12), stroked("box line", shape, "@markTone", 1.5)],
                o=show(press + 4, press + 10, out0, out1))

    corners = [(bx0, by0), (bx1, by0), (bx0, by1), (bx1, by1)]
    handles = layer("handles", [
        filled("handle fills", [el(pt, (3.8, 3.8)) for pt in corners], "@lane", o=100),
        stroked("handle rings", [el(pt, (3.8, 3.8)) for pt in corners], "@markTone", 1.2, o=100),
    ], o=show(release + 2, release + 10, out0, out1 - 2))

    # Right-side frequency axis indicator beside the frequency plates.
    bracket = layer("pitch bracket", [
        stroked("span", [sh([(249, by0), (249, by1)])], "@markTone", 2.2,
                trim=tm(e=back((drag0, 100 * 2 / (by1 - by0), "inout"), (drag1, 100)))),
    ], o=show(press + 4, press + 10, out0, out1))
    guides = layer("pitch guides", [
        stroked("guide top", [sh([(bx1 + 3, by0), (247, by0)])], "@markTone", 0.9, o=48, dash=(2, 3)),
        stroked("guide bottom", [sh([(bx1 + 3, by1), (247, by1)])], "@markTone", 0.9, o=48, dash=(2, 3)),
    ], o=show(release - 4, release + 6, out0, out1 - 2))

    # Sleek coral frequency-band chip above the marquee's top-left corner.
    marker = layer("marker", [
        filled("pill", [rc((114, 31), (42, 11.5), 5.75)], "@markTone"),
        filled("pill left", [rc((105, 31), (9.5, 2.0), 1.0)], "@markInk"),
        filled("pill dot", [el((112.5, 31), (2.0, 2.0))], "@markInk"),
        filled("pill right", [rc((121.5, 31), (11.5, 2.0), 1.0)], "@markInk"),
    ], p=(114, 31), a=(114, 31), s=popped(release + 4, out0, out1),
       o=show(release + 4, release + 10, out0, out1 - 2))

    hand = pointer(
        p=back((6, (68, 92), "out"), (arrive, (bx0, by0), "lin"), (drag0, (bx0, by0), "inout"),
               (drag1, (bx1, by1), "lin"), (release + 6, (bx1, by1), "soft"), (release + 20, (232, 86))),
        s=Anim((press, (100, 100), "soft"), (press + 5, (84, 84), "lin"), (release, (84, 84), "out"),
               (release + 8, (100, 100))),
        o=show(6, 16, out0, out1))

    return comp("guide-spectrogram", [
        picture, kept, guides, bracket, box, handles,
        ripple("press ripple", (bx0, by0), press, "@markTone", d0=8, d1=26, last=20),
        marker, hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 11. Guide, AI connection: pick a tool, copy the MCP command, run it in the terminal, and watch the status
#     turn connected.

def scene_ai_connect():
    out0, out1 = 152, 168
    tap = 28

    setup = layer("setup card", card([box_rc((12, 10, 178, 86), 9)]) + [
        # Tool selector pills (first one selected)
        filled("tool 1", [box_rc((22, 21, 66, 38), 5)], "@waveFill"),
        stroked("tool 1 edge", [box_rc((22, 21, 66, 38), 5)], "@waveNow", 1.25),
        filled("tool 1 bar", [rc((44, 29.5), (24, 3.5), 1.75)], "@waveNow"),
        filled("tool 2", [box_rc((72, 21, 116, 38), 5)], "@well"),
        filled("tool 2 bar", [rc((94, 29.5), (22, 3.5), 1.75)], "@faint"),
        filled("tool 3", [box_rc((122, 21, 168, 38), 5)], "@well"),
        filled("tool 3 bar", [rc((145, 29.5), (24, 3.5), 1.75)], "@faint"),
        # Command preview well + copy button at (156, 62)
        filled("cmd well", [box_rc((22, 48, 138, 76), 6)], "@well"),
        filled("cmd line 1", [rc((60, 57), (58, 3.5), 1.75)], "@ink", o=70),
        filled("cmd line 2", [rc((72, 67), (82, 3.5), 1.75)], "@sub", o=65),
        filled("copy btn", [rc((156, 62), (24, 24), 6)], "@waveFill"),
        stroked("copy btn edge", [rc((156, 62), (24, 24), 6)], "@waveNow", 1.25),
        stroked("copy sheet back", [box_rc((150.5, 55.5, 158.5, 64.5), 1.8)], "@waveNow", 1.35),
        filled("copy sheet front bg", [box_rc((153.5, 58.5, 161.5, 67.5), 1.8)], "@lane"),
        stroked("copy sheet front", [box_rc((153.5, 58.5, 161.5, 67.5), 1.8)], "@waveNow", 1.35),
    ], o=show(2, 10, out0, out1))

    # Dashed bridge from setup card to terminal card (floating between cards -> edged)
    bridge = layer("bridge", stack(edged("link", [sh([(178, 48), (196, 48)])], "@waveNow", 1.75,
                                         edge=1.25, dash=(3, 3),
                                         trim=tm(e=back((36, 0, "out"), (54, 100))))),
                   o=show(34, 40, out0, out1))

    term = layer("terminal card", card([box_rc((196, 10, 288, 86), 9)]) + [
        filled("term header", [box_rc((202, 16, 282, 29), 4)], "@well"),
        filled("dot 1", [el((210, 22.5), (4.5, 4.5))], "@faint"),
        filled("dot 2", [el((219, 22.5), (4.5, 4.5))], "@faint"),
        filled("dot 3", [el((228, 22.5), (4.5, 4.5))], "@faint"),
        stroked("prompt", [sh([(207, 41), (213, 45.5), (207, 50)])], "@waveNow", 1.75),
        stroked("cmd typed", [sh([(219, 45.5), (275, 45.5)])], "@ink", 2.5,
                trim=tm(e=back((46, 0, "out"), (70, 100)))),
        stroked("reply bar", [sh([(207, 60), (254, 60)])], "@wave", 2.2,
                trim=tm(e=back((66, 0, "out"), (84, 100)))),
        stroked("restart arc", [arc_path(269, 68, 7.5, -110, -20),
                                arc_path(269, 68, 7.5, -20, 70),
                                arc_path(269, 68, 7.5, 70, 160)], "@waveNow", 1.6,
                trim=tm(e=back((70, 0, "out"), (88, 100)))),
        filled("restart head", [sh([(272, 60.5), (266, 58), (268.5, 64)], closed=True)], "@waveNow",
               o=show(78, 84, out0, out1)),
    ], o=show(8, 16, out0, out1))

    # Downward feed from terminal into status card
    feed = layer("feed", stack(edged("drop", [sh([(242, 86), (242, 98)])], "@waveNow", 1.75,
                                     edge=1.25, trim=tm(e=back((80, 0, "out"), (90, 100))))),
                 o=show(78, 82, out0, out1))

    status_base = layer("status card", card([box_rc((12, 98, 288, 154), 9)]) + [
        filled("wave off", bars(62, 240, 126, levels(28, 19, 10, 32, song_shape), 2.5), "@wave", o=45),
    ], o=show(6, 14, out0, out1))

    status_on = layer("status wave", [
        filled("wave on", bars(62, 240, 126, levels(28, 19, 10, 32, song_shape), 2.5), "@waveNow"),
    ], o=show(88, 100, out0, out1))

    led = layer("status led", [
        filled("led off", [el((38, 126), (14, 14))], "@faint"),
        filled("dot", [el((38, 126), (14, 14))], "@waveNow", o=show(86, 96, out0, out1)),
    ], o=show(6, 14, out0, out1))

    led_pulse = layer("led pulse", [
        stroked("ring", [el((38, 126), back((86, (14, 14), "out"), (108, (30, 30))))], "@waveNow", 1.6),
    ], o=Anim((86, 0, "lin"), (90, 80, "out"), (108, 0)))

    connected = layer("connected", [
        filled("disc", [el((268, 126), (20, 20))], "@waveNow"),
        stroked("check", [check_path(268, 126, 9.5)], "@primaryInk", 2.0,
                trim=tm(e=back((96, 0, "out"), (108, 100)))),
    ], p=(268, 126), a=(268, 126), s=popped(90, out0, out1), o=show(90, 96, out0, out1))

    hand = pointer(
        p=back((6, (124, 78), "out"), (tap - 4, (156, 62), "lin"), (tap + 14, (156, 62), "soft"),
               (tap + 32, (192, 74))),
        taps=(tap,),
        o=show(6, 14, 62, 72))

    return comp("guide-ai-connect", [
        setup, term, status_base, status_on, bridge, feed, led, led_pulse, connected,
        ripple("copy ripple", (156, 62), tap, "@waveNow", d0=8, d1=24, last=18),
        hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 12. Guide, stem download: download the local AI model once, cache it, and split the song into separate
#     stem lanes.

def scene_stems_download():
    out0, out1 = 152, 168

    dl_card = layer("download card", card([box_rc((12, 10, 288, 66), 9)]) + [
        # Left icon tile with download arrow
        filled("icon tile", [box_rc((22, 20, 56, 56), 8)], "@waveFill"),
        stroked("icon border", [box_rc((22, 20, 56, 56), 8)], "@waveEdge", 1.0),
        stroked("tray", [sh([(29, 44), (29, 48), (49, 48), (49, 44)])], "@waveNow", 1.8),
        # Model option dots under progress track
        filled("model 1", [rc((84, 52), (34, 6), 3)], "@waveNow"),
        filled("model 2", [rc((126, 52), (34, 6), 3)], "@well"),
        filled("model 3", [rc((168, 52), (34, 6), 3)], "@well"),
        # Progress bar track + fill
        filled("track", [box_rc((67, 29, 240, 39), 5)], "@well"),
        stroked("progress", [sh([(72, 34), (235, 34)])], "@waveNow", 7.0,
                trim=tm(e=back((16, 0, "soft"), (62, 100)))),
    ], o=show(2, 10, out0, out1))

    arrow = layer("download arrow", [
        stroked("shaft", [sh([(39, 27), (39, 42)])], "@waveNow", 2.0),
        stroked("head", [sh([(33.5, 37.5), (39, 42.5), (44.5, 37.5)])], "@waveNow", 2.0),
    ], p=back((14, (0, -3), "inout"), (28, (0, 2), "inout"), (42, (0, -3), "inout"),
              (56, (0, 2), "inout"), (68, (0, 0))),
       o=show(6, 12, out0, out1))

    cached = layer("cached", [
        filled("disc", [el((266, 38), (22, 22))], "@waveNow"),
        stroked("check", [check_path(266, 38, 10.0)], "@primaryInk", 2.1,
                trim=tm(e=back((70, 0, "out"), (82, 100)))),
    ], p=(266, 38), a=(266, 38), s=popped(64, out0, out1), o=show(64, 70, out0, out1))

    pipes = layer("pipes", stack(
        edged("pipe left", [sh([(90, 66), (90, 78)])], "@waveNow", 1.75, edge=1.25,
              trim=tm(e=back((68, 0, "out"), (78, 100)))),
        edged("pipe mid", [sh([(150, 66), (150, 78)])], "@wave", 1.75, edge=1.25,
              trim=tm(e=back((71, 0, "out"), (81, 100)))),
        edged("pipe right", [sh([(210, 66), (210, 78)])], "@dim", 1.75, edge=1.25,
              trim=tm(e=back((74, 0, "out"), (84, 100)))),
    ), o=show(66, 70, out0, out1))

    stems_bg = layer("stems card", card([box_rc((12, 78, 288, 154), 9)]) + [
        stroked("div 1", [sh([(22, 104), (278, 104)])], "@hairline", 1.0),
        stroked("div 2", [sh([(22, 128), (278, 128)])], "@hairline", 1.0),
    ], o=show(4, 12, out0, out1))

    # Combined waveform visible before the split completes
    combined = layer("combined", [
        filled("wave", bars(46, 236, 116, levels(28, 37, 14, 48, song_shape), 2.5), "@wave", o=70),
    ], o=Anim((6, 0, "out"), (14, 100, "lin"), (72, 100, "soft"), (84, 0)))

    # Three separated stem rows at y = 92, 116, 140
    row_specs = (("vocal", 92.0, "@waveNow", 11), ("drums", 116.0, "@wave", 23), ("bass", 140.0, "@dim", 41))
    row_items = []
    for name, ry, token, seed in row_specs:
        row_items += [
            filled(name + " dot", [el((30, ry), (8, 8))], token),
            filled(name + " wave", bars(46, 224, ry, levels(26, seed, 5, 16, song_shape), 2.4), token),
            filled(name + " solo", [rc((246, ry), (14, 12), 3.5)], "@waveFill" if name == "vocal" else "@well"),
            filled(name + " mute", [rc((266, ry), (14, 12), 3.5)], "@well"),
        ]
    stem_rows = layer("stem rows", row_items, o=show(80, 94, out0, out1))

    return comp("guide-stems-download", [
        dl_card, arrow, cached, pipes, stems_bg, combined, stem_rows,
    ])


# ---------------------------------------------------------------------------------------------------------
# 13. Library, import: drag a song file into the drop card or open the beat builder on the right.

def scene_library_import():
    out0, out1 = 152, 168
    start, drop, release = (42.0, 40.0), (108.0, 78.0), 64

    drop_card = layer("drop card", card([box_rc((12, 14, 204, 148), 11)]) + [
        stroked("drop well", [box_rc((26, 28, 190, 134), 8)], "@waveEdge", 1.5, dash=(4, 4)),
    ], o=show(2, 10, out0, out1))

    dragged = layer("file tile", [
        filled("tile edge", [box_rc((-14, -17, 14, 17), 5)], EDGE),
        filled("tile", [box_rc((-12, -15, 12, 15), 4)], "@waveFill"),
        stroked("tile border", [box_rc((-12, -15, 12, 15), 4)], "@waveNow", 1.4),
        filled("note bar 1", [rc((-2, -3), (10, 2.5), 1.25)], "@waveNow"),
        filled("note bar 2", [rc((0, 3), (14, 2.5), 1.25)], "@waveNow"),
        filled("note bar 3", [rc((-3, 9), (8, 2.5), 1.25)], "@wave"),
    ], p=back((8, start, "out"), (24, start, "inout"), (58, drop)),
       s=back((58, (100, 100), "soft"), (72, (72, 72))),
       o=Anim((6, 0, "out"), (14, 100, "lin"), (62, 100, "soft"), (72, 0)))

    song_ready = layer("song wave", [
        filled("wave", bars(42, 174, 82, levels(21, 53, 12, 46, song_shape), 3.0), "@waveNow"),
    ], o=show(68, 82, out0, out1))

    ready = layer("ready", [
        filled("disc edge", [el((180, 36), (25, 25))], EDGE),
        filled("disc", [el((180, 36), (21, 21))], "@waveNow"),
        stroked("check", [check_path(180, 36, 9.5)], "@primaryInk", 2.1,
                trim=tm(e=back((84, 0, "out"), (96, 100)))),
    ], p=(180, 36), a=(180, 36), s=popped(78, out0, out1), o=show(78, 84, out0, out1))

    beat_cells = []
    active = {(0, 0), (0, 2), (1, 1), (1, 3), (2, 0), (2, 2)}
    for r in range(4):
        for c in range(3):
            cx = 231.0 + c * 20.0
            cy = 48.0 + r * 22.0
            token = "@waveNow" if (c, r) in ((0, 0), (1, 1), (2, 2)) else "@wave" if (c, r) in active else "@well"
            beat_cells.append(filled("pad %d_%d" % (c, r), [rc((cx, cy), (14, 14), 3.5)], token))
    beat_card = layer("beat card", card([box_rc((214, 14, 288, 148), 11)]) + [
        filled("beat title", [rc((251, 28), (38, 4), 2)], "@faint"),
    ] + beat_cells, o=show(6, 14, out0, out1))

    beat_pulse = layer("beat pulse", [
        stroked("glow 1", [rc((231, 48), (16, 16), 4.5)], "@waveNow", 1.5),
        stroked("glow 2", [rc((251, 70), (16, 16), 4.5)], "@waveNow", 1.5),
        stroked("glow 3", [rc((271, 92), (16, 16), 4.5)], "@waveNow", 1.5),
    ], o=show(84, 96, out0, out1))

    hand = pointer(
        p=back((8, (64, 108), "out"), (24, start, "inout"), (58, drop, "soft"), (90, (144, 112))),
        s=Anim((24, (100, 100), "soft"), (28, (86, 86), "lin"), (58, (86, 86), "out"), (66, (100, 100))),
        o=show(8, 16, 98, 110))

    return comp("library-import", [
        drop_card, beat_card, beat_pulse, song_ready, dragged,
        ripple("drop ripple", drop, release - 6, "@waveNow", d0=10, d1=32, last=20),
        ready, hand,
    ])


# ---------------------------------------------------------------------------------------------------------
# 14. Library, list: see each song's status at a glance (waiting, done, beat) and tap a row to reopen it.

def scene_library_list():
    out0, out1 = 152, 168
    tap = 64

    base = layer("list card", card([box_rc((12, 12, 288, 148), 11)]) + [
        stroked("div 1", [sh([(24, 58.5), (276, 58.5)])], "@hairline", 1.0),
        stroked("div 2", [sh([(24, 101.5), (276, 101.5)])], "@hairline", 1.0),
        # Row 1 (waiting for picks)
        filled("r1 icon box", [rc((38, 37), (22, 22), 6)], "@well"),
        filled("r1 glyph", [el((38, 37), (6, 6))], "@waveNow"),
        filled("r1 title", [rc((98, 32), (82, 5.5), 2.75)], "@ink", o=82),
        filled("r1 sub", [rc((78, 42), (42, 4), 2)], "@faint"),
        # Row 2 (all done)
        filled("r2 icon box", [rc((38, 80), (22, 22), 6)], "@well"),
        filled("r2 glyph", [el((38, 80), (6, 6))], "@wave"),
        filled("r2 title", [rc((104, 75), (94, 5.5), 2.75)], "@ink", o=62),
        filled("r2 sub", [rc((84, 85), (54, 4), 2)], "@faint"),
        stroked("r2 chev", [sh([(264, 76), (268, 80), (264, 84)])], "@faint", 1.6),
        # Row 3 (beat project with 2x2 grid icon)
        filled("r3 icon box", [rc((38, 123), (22, 22), 6)], "@well"),
        filled("r3 g1", [rc((35, 120), (4.5, 4.5), 1.2)], "@dim"),
        filled("r3 g2", [rc((41, 120), (4.5, 4.5), 1.2)], "@dim"),
        filled("r3 g3", [rc((35, 126), (4.5, 4.5), 1.2)], "@dim"),
        filled("r3 g4", [rc((41, 126), (4.5, 4.5), 1.2)], "@dim"),
        filled("r3 title", [rc((94, 118), (74, 5.5), 2.75)], "@ink", o=62),
        filled("r3 sub", [rc((74, 128), (34, 4), 2)], "@faint"),
        stroked("r3 chev", [sh([(264, 119), (268, 123), (264, 127)])], "@faint", 1.6),
    ], o=show(2, 10, out0, out1))

    row1_hi = layer("row 1 highlight", [
        filled("hi tint", [box_rc((18, 18, 282, 56), 7)], "@waveNow", o=14),
    ], o=show(tap + 4, tap + 14, out0, out1))

    r1_chev = layer("row 1 chevron", [
        stroked("chev", [sh([(264, 33), (268, 37), (264, 41)])], "@waveNow", 1.8),
    ], p=back((tap + 6, (0, 0), "out"), (tap + 18, (3, 0))),
       o=show(2, 10, out0, out1))

    r1_status = layer("row 1 status", [
        filled("dot", [el((234, 37), (8, 8))], "@markTone"),
        filled("pill", [rc((248, 37), (14, 5), 2.5)], "@markTone", o=38),
    ], o=show(10, 18, out0, out1))

    r1_pulse = layer("row 1 pulse", [
        stroked("ring", [el((234, 37), back((20, (8, 8), "out"), (44, (20, 20))))], "@markTone", 1.4),
    ], o=Anim((20, 0, "lin"), (24, 75, "out"), (44, 0)))

    r2_status = layer("row 2 status", [
        filled("dot", [el((234, 80), (8, 8))], "@waveNow"),
        filled("pill", [rc((248, 80), (14, 5), 2.5)], "@wave", o=45),
    ], o=show(14, 22, out0, out1))

    hand = pointer(
        p=back((18, (118, 96), "out"), (tap - 6, (152, 37), "lin"), (tap + 18, (152, 37), "soft"),
               (tap + 32, (186, 52))),
        taps=(tap,),
        o=show(18, 26, 98, 110))

    return comp("library-list", [
        base, row1_hi, r1_status, r1_pulse, r2_status, r1_chev,
        ripple("tap ripple", (152, 37), tap, "@waveNow", d0=8, d1=28, last=20),
        hand,
    ])


SCENES = {"spotlight-drag": scene_drag, "spotlight-stage": scene_stage,
          "spotlight-panel": scene_panel, "spotlight-save": scene_save,
          "guide-detail-toggle": scene_detail_toggle, "guide-stems": scene_stems, "guide-marker": scene_marker,
          "guide-checkup": scene_checkup, "guide-master": scene_master, "guide-spectrogram": scene_spectrogram,
          "guide-ai-connect": scene_ai_connect, "guide-stems-download": scene_stems_download,
          "library-import": scene_library_import, "library-list": scene_library_list}


def tidy(node):
    """Round to 3 places; whole numbers become ints."""
    if isinstance(node, bool):
        return node
    if isinstance(node, float):
        rounded = round(node, 3)
        return int(rounded) if rounded == int(rounded) else rounded
    if isinstance(node, dict):
        return {k: tidy(v) for k, v in node.items()}
    if isinstance(node, list):
        return [tidy(v) for v in node]
    return node


def render(name: str) -> str:
    return json.dumps(tidy(SCENES[name]()), ensure_ascii=False, separators=(",", ":")) + "\n"


# ---------------------------------------------------------------------------------------------------------
# The check. It reads a file as any player would; of the scenes it knows only SPECS and what a card is.

GEOMETRY, PAINTS = {"rc", "el", "sh"}, {"fl", "st"}
SHAPE_TYPES = GEOMETRY | PAINTS | {"gr", "tm", "tr"}


def is_num(x) -> bool:
    return isinstance(x, (int, float)) and not isinstance(x, bool) and math.isfinite(x)


class Checker:
    def __init__(self, doc, spec):
        self.doc, self.spec, self.errors = doc, spec, []
        self.layers = self.shapes = 0
        self.hero = None

    def err(self, where, what):
        self.errors.append("%s: %s" % (where, what))

    # -- properties ---------------------------------------------------------------------------------------

    def prop(self, prop, where, dims, lo=None, hi=None, positive=False):
        """A scalar (dims 1) or vector property, fixed or keyframed. Returns False when it cannot be read."""
        if not isinstance(prop, dict) or "k" not in prop:
            self.err(where, "is not a property ({a, k})")
            return False
        if prop.get("a") not in (0, 1):
            self.err(where, "`a` must be 0 or 1")
            return False

        def value_ok(v, label):
            items = v if isinstance(v, list) else [v]
            if not items or not all(is_num(x) for x in items):
                return self.err(where, "%s is not numeric" % label)
            if len(items) < dims or (dims == 1 and len(items) != 1):
                return self.err(where, "%s has %d components, wants %d" % (label, len(items), dims))
            for x in items[:max(dims, 1)]:
                if (lo is not None and x < lo) or (hi is not None and x > hi) or (positive and x <= 0):
                    return self.err(where, "%s %s is out of range" % (label, x))

        if prop["a"] == 0:
            value_ok(prop["k"], "value")
            return True
        keys = prop["k"]
        if not isinstance(keys, list) or len(keys) < 2 or not all(isinstance(k, dict) for k in keys):
            self.err(where, "keyframes must be a list of two or more")
            return False
        self.keyframes(keys, where, lambda k, n: value_ok(k.get("s"), "keyframe %d" % n))
        first, last = keys[0].get("s"), keys[-1].get("s")
        if isinstance(first, list) and isinstance(last, list) and all(is_num(x) for x in first + last):
            if len(first) != len(last) or any(abs(a - b) > 1e-6 for a, b in zip(first, last)):
                self.err(where, "does not loop: starts at %s, ends at %s" % (first, last))
        return True

    def keyframes(self, keys, where, check_value):
        last_t = None
        for n, key in enumerate(keys):
            t = key.get("t")
            if not is_num(t) or not 0 <= t <= self.doc.get("op", 0):
                self.err(where, "keyframe %d has a time outside 0...op" % n)
            elif last_t is not None and t <= last_t:
                self.err(where, "keyframe times must rise (%s after %s)" % (t, last_t))
            last_t = t if is_num(t) else last_t
            if "s" not in key:
                self.err(where, "keyframe %d has no `s`" % n)
                continue
            check_value(key, n)
            if "e" in key:
                check_value({"s": key["e"]}, n)
            if key.get("h") not in (None, 0, 1):
                self.err(where, "keyframe %d: `h` must be 0 or 1" % n)
            if n + 1 < len(keys) and key.get("h") != 1:
                for side in ("o", "i"):
                    handle = key.get(side)
                    if not isinstance(handle, dict):
                        self.err(where, "keyframe %d has no `%s` easing handle" % (n, side))
                        continue
                    for axis in ("x", "y"):
                        v = handle.get(axis)
                        items = v if isinstance(v, list) else [v]
                        if not items or not all(is_num(x) for x in items):
                            self.err(where, "keyframe %d: %s.%s is not numeric" % (n, side, axis))
                        elif any(not 0 <= x <= 1 for x in items):
                            self.err(where, "keyframe %d: %s.%s leaves 0...1" % (n, side, axis))

    def transform(self, t, where):
        self.prop(t.get("a"), where + ".a", 2)
        self.prop(t.get("p"), where + ".p", 2)
        self.prop(t.get("s"), where + ".s", 2, positive=True)
        self.prop(t.get("r"), where + ".r", 1, -3600, 3600)
        self.prop(t.get("o"), where + ".o", 1, 0, 100)

    def bezier(self, ks, where):
        if not isinstance(ks, dict) or "k" not in ks or ks.get("a") not in (0, 1):
            return self.err(where, "is not a path property")

        def shape_ok(s, label):
            s = s[0] if isinstance(s, list) and len(s) == 1 else s
            if not isinstance(s, dict) or not isinstance(s.get("c"), bool):
                self.err(where, "%s is not a path ({c, v, i, o})" % label)
                return None
            counts = []
            for key in ("v", "i", "o"):
                pts = s.get(key)
                if not isinstance(pts, list) or not all(
                        isinstance(q, list) and len(q) == 2 and all(is_num(x) for x in q) for q in pts):
                    self.err(where, "%s: `%s` is not a list of points" % (label, key))
                    return None
                counts.append(len(pts))
            if len(set(counts)) != 1 or counts[0] < 2:
                self.err(where, "%s: v, i, o hold %s points" % (label, counts))
                return None
            return counts[0]

        if ks["a"] == 0:
            shape_ok(ks["k"], "path")
            return
        keys = ks["k"]
        if not isinstance(keys, list) or len(keys) < 2 or not all(isinstance(k, dict) for k in keys):
            return self.err(where, "path keyframes must be a list of two or more")
        counts = []
        self.keyframes(keys, where, lambda k, n: counts.append(shape_ok(k.get("s"), "keyframe %d" % n)))
        if len(set(counts)) != 1:
            self.err(where, "vertex counts differ between keyframes: %s" % counts)
        if keys[0].get("s") != keys[-1].get("s"):
            self.err(where, "path does not loop")

    # -- shapes -------------------------------------------------------------------------------------------

    def paint(self, item, where):
        token = item.get("nm")
        if token not in TOKENS:
            self.err(where, "`nm` %r is not a colour token" % (token,))
        c = item.get("c")
        colour = c.get("k") if isinstance(c, dict) else None
        if not (isinstance(c, dict) and c.get("a") == 0 and isinstance(colour, list) and len(colour) == 4
                and all(is_num(x) and 0 <= x <= 1 for x in colour)):
            self.err(where, "`c` must be four fixed numbers in 0...1")
        elif token in TOKENS and any(abs(a - b) > 0.002 for a, b in zip(colour, rgba(token))):
            self.err(where, "`c` is not the light colour of %s" % token)
        self.prop(item.get("o"), where + ".o", 1, 0, 100)
        if item["ty"] == "st":
            self.prop(item.get("w"), where + ".w", 1, positive=True)
            for key in ("lc", "lj"):
                if item.get(key) not in (1, 2, 3):
                    self.err(where, "`%s` must be 1, 2 or 3" % key)
            dash = item.get("d", [])
            if not isinstance(dash, list):
                return self.err(where, "`d` must be a list")
            for n, entry in enumerate(dash):
                if not isinstance(entry, dict) or entry.get("n") not in ("d", "g", "o"):
                    self.err(where, "dash %d: `n` must be d, g or o" % n)
                else:
                    self.prop(entry.get("v"), "%s.d[%d]" % (where, n), 1, 0)

    def items(self, items, where, top=False):
        """A layer's `shapes` (top) or a group's `it`."""
        if not isinstance(items, list) or not items:
            return self.err(where, "has no shape items")
        stage = 0   # 0 geometry and groups, 1 trim, 2 paint, 3 transform
        geometry = paints = 0
        for n, item in enumerate(items):
            here = "%s[%d]" % (where, n)
            ty = item.get("ty") if isinstance(item, dict) else None
            if ty not in SHAPE_TYPES:
                self.err(here, "shape type %r is not supported" % (ty,))
                continue
            self.shapes += 1
            here += " " + ty
            if top and ty != "gr":
                self.err(here, "a layer holds groups only")
            order = {"tm": 1, "fl": 2, "st": 2, "tr": 3}.get(ty, 0)
            if order < stage:
                self.err(here, "is out of order (geometry, trim, paint, transform)")
            stage = max(stage, order)
            if ty == "gr":
                self.items(item.get("it"), here)
            elif ty in ("rc", "el"):
                geometry += 1
                self.prop(item.get("p"), here + ".p", 2)
                self.prop(item.get("s"), here + ".s", 2, positive=True)
                if ty == "rc":
                    self.prop(item.get("r"), here + ".r", 1, 0)
            elif ty == "sh":
                geometry += 1
                self.bezier(item.get("ks"), here)
            elif ty == "tm":
                if not geometry:
                    self.err(here, "trims nothing")
                self.prop(item.get("s"), here + ".s", 1, 0, 100)
                self.prop(item.get("e"), here + ".e", 1, 0, 100)
                self.prop(item.get("o"), here + ".o", 1)
                if item.get("m") not in (1, 2):
                    self.err(here, "`m` must be 1 or 2")
            elif ty in PAINTS:
                paints += 1
                if not geometry:
                    self.err(here, "paints nothing (no geometry before it in its group)")
                self.paint(item, here)
            elif ty == "tr":
                if n != len(items) - 1:
                    self.err(here, "the transform must be the group's last item")
                self.transform(item, here)
        if not top:
            if items[-1].get("ty") != "tr":
                self.err(where, "a group must end with its transform")
            if paints > 1:
                self.err(where, "one paint per group")

    # -- the document -------------------------------------------------------------------------------------

    def run(self):
        doc, spec = self.doc, self.spec
        for key, want in (("v", VERSION), ("ddd", 0), ("fr", FR), ("ip", 0), ("op", OP),
                          ("w", spec["w"]), ("h", spec["h"])):
            if doc.get(key) != want or isinstance(doc.get(key), bool):
                self.err("header", "`%s` is %r, wants %r" % (key, doc.get(key), want))
        if doc.get("assets") != []:
            self.err("header", "`assets` must be empty")
        layers = doc.get("layers")
        if not isinstance(layers, list) or not layers:
            self.err("header", "no layers")
            return self
        self.layers = len(layers)
        inds = {}
        for n, item in enumerate(layers):
            where = "layer %d %r" % (n, item.get("nm") if isinstance(item, dict) else None)
            if not isinstance(item, dict) or item.get("ty") != 4:
                self.err(where, "layer type %r is not a shape layer (4)"
                         % (item.get("ty") if isinstance(item, dict) else None))
                continue
            ind = item.get("ind")
            if not isinstance(ind, int) or ind in inds:
                self.err(where, "`ind` must be a whole number used once")
            else:
                inds[ind] = item
            for key, want in (("ip", 0), ("op", OP), ("st", 0)):
                if item.get(key) != want:
                    self.err(where, "`%s` is %r, wants %r" % (key, item.get(key), want))
            if item.get("parent") is not None:
                self.err(where, "a layer has no parent here")
            if isinstance(item.get("ks"), dict):
                self.transform(item["ks"], where + " ks")
            else:
                self.err(where, "no `ks`")
            self.items(item.get("shapes"), where + " shapes", top=True)
        names = [item.get("nm") for item in layers if isinstance(item, dict)]
        for nm in sorted(set(n for n in names if names.count(n) > 1), key=str):
            self.err("layers", "the name %r is used %d times" % (nm, names.count(nm)))
        markers = doc.get("markers")
        heroes = [m for m in markers if isinstance(m, dict) and m.get("cm") == "hero"] \
            if isinstance(markers, list) else []
        if len(heroes) != 1 or not is_num(heroes[0].get("tm")):
            self.err("markers", "wants one `hero` marker")
        elif heroes[0]["tm"] != spec["hero"]:
            self.err("markers", "the hero frame is %g, wants %g" % (heroes[0]["tm"], spec["hero"]))
        elif not 0 <= heroes[0]["tm"] + HOLD < OP:
            self.err("markers", "no room for the %d-frame hold after the hero frame" % HOLD)
        else:
            self.hero = heroes[0]["tm"]
        if not self.errors:
            frames = [self.drawn(frame) for frame in range(OP)]
            self.carried(frames)
            self.bounds(frames)
            self.seam(frames)
            self.settled(frames)
            self.grounds(frames)
            self.edges(frames)
            self.anchors(frames)
        return self

    # -- where things are drawn ---------------------------------------------------------------------------

    @staticmethod
    def at(prop, frame, default):
        """The value of a property at a frame, as a list."""
        if not isinstance(prop, dict):
            return list(default)
        k = prop["k"]
        if prop.get("a") != 1:
            return list(k) if isinstance(k, list) else [k]
        if frame <= k[0]["t"]:
            return list(k[0]["s"])
        for a, b in zip(k, k[1:]):
            if a["t"] <= frame < b["t"]:
                if a.get("h") == 1:
                    return list(a["s"])
                u = (frame - a["t"]) / (b["t"] - a["t"])
                out = []
                for n, (s0, s1) in enumerate(zip(a["s"], a.get("e", b["s"]))):
                    def pick(v):
                        return (v[n] if n < len(v) else v[0]) if isinstance(v, list) else v
                    curve = (pick(a["o"]["x"]), pick(a["o"]["y"]), pick(a["i"]["x"]), pick(a["i"]["y"]))
                    out.append(s0 + (s1 - s0) * bezier_y(curve, u))
                return out
        return list(k[-1]["s"])

    def matrix(self, t, frame):
        a = self.at(t.get("a"), frame, (0, 0))
        p = self.at(t.get("p"), frame, (0, 0))
        s = self.at(t.get("s"), frame, (100, 100))
        r = math.radians(self.at(t.get("r"), frame, (0,))[0])
        cos, sin, sx, sy = math.cos(r), math.sin(r), s[0] / 100, s[1] / 100
        m = (cos * sx, sin * sx, -sin * sy, cos * sy, p[0], p[1])
        return self.mul(m, (1, 0, 0, 1, -a[0], -a[1]))

    @staticmethod
    def mul(m, n):
        """m after n: a point goes through n first."""
        return (m[0] * n[0] + m[2] * n[1], m[1] * n[0] + m[3] * n[1],
                m[0] * n[2] + m[2] * n[3], m[1] * n[2] + m[3] * n[3],
                m[0] * n[4] + m[2] * n[5] + m[4], m[1] * n[4] + m[3] * n[5] + m[5])

    def drawn(self, frame):
        """Everything painted at a frame, top first: one record per paint and piece of geometry, with its
        box in the frame's own space, with (`box`) and without (`geo`) the stroke's half width."""
        records = []

        def geometry_box(item):
            if item["ty"] in ("rc", "el"):
                p, s = self.at(item["p"], frame, (0, 0)), self.at(item["s"], frame, (0, 0))
                return (p[0] - s[0] / 2, p[1] - s[1] / 2, p[0] + s[0] / 2, p[1] + s[1] / 2)
            ks = item["ks"]
            shapes = [ks["k"]] if ks.get("a") != 1 else [k["s"] for k in ks["k"]]
            xs, ys = [], []
            for s in shapes:
                s = s[0] if isinstance(s, list) else s
                for v, i, o in zip(s["v"], s["i"], s["o"]):
                    xs += [v[0], v[0] + i[0], v[0] + o[0]]
                    ys += [v[1], v[1] + i[1], v[1] + o[1]]
            return (min(xs), min(ys), max(xs), max(ys))

        def placed(m, box, grow):
            x0, y0, x1, y1 = box
            corners = [(x0 - grow, y0 - grow), (x1 + grow, y0 - grow), (x0 - grow, y1 + grow), (x1 + grow, y1 + grow)]
            pts = [(m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]) for x, y in corners]
            return (min(q[0] for q in pts), min(q[1] for q in pts), max(q[0] for q in pts), max(q[1] for q in pts))

        def walk(items, m, alpha, layer_nm, group_nm):
            last = items[-1] if items and items[-1].get("ty") == "tr" else None
            if last:
                m = self.mul(m, self.matrix(last, frame))
                alpha *= self.at(last.get("o"), frame, (100,))[0] / 100
            if alpha <= 0.004:
                return
            shapes, trimmed_away = [], False
            for item in items:
                ty = item["ty"]
                if ty == "gr":
                    walk(item["it"], m, alpha, layer_nm, item.get("nm"))
                elif ty in GEOMETRY:
                    shapes.append(geometry_box(item))
                elif ty == "tm":
                    s, e = self.at(item["s"], frame, (0,))[0], self.at(item["e"], frame, (100,))[0]
                    trimmed_away = abs(e - s) < 1e-6
                elif ty in PAINTS and not trimmed_away:
                    own = alpha * self.at(item["o"], frame, (100,))[0] / 100
                    if own <= 0.004:
                        continue
                    grow = self.at(item["w"], frame, (0,))[0] / 2 if ty == "st" else 0
                    for box in shapes:
                        records.append({"layer": layer_nm, "group": group_nm, "ty": ty, "token": item.get("nm"),
                                        "alpha": own, "paint": self.at(item["o"], frame, (100,))[0],
                                        "box": placed(m, box, grow), "geo": placed(m, box, 0)})

        for item in self.doc["layers"]:
            alpha = self.at(item["ks"].get("o"), frame, (100,))[0] / 100
            walk(item["shapes"], self.matrix(item["ks"], frame), alpha, item.get("nm"), None)
        return records

    def bounds(self, frames):
        """Everything stays MARGIN inside the frame; the layers named in `tight` may go nearer."""
        w, h, worst = self.spec["w"], self.spec["h"], {}
        for frame, records in enumerate(frames):
            for rec in records:
                margin = MARGIN
                for prefix, tight in self.spec["tight"].items():
                    if str(rec["layer"]).startswith(prefix):
                        margin = tight
                x0, y0, x1, y1 = rec["box"]
                over = max(margin - x0, margin - y0, x1 - (w - margin), y1 - (h - margin))
                where = "%s / %s" % (rec["layer"], rec["group"])
                if over > 1e-6 and over > worst.get(where, (0,))[0]:
                    worst[where] = (over, frame, margin)
        for where, (over, frame, margin) in sorted(worst.items()):
            self.err("bounds", "%r comes within %.2f pt of the edge at frame %d (wants %g)"
                     % (where, margin - over, frame, margin))

    @staticmethod
    def is_card(rec) -> bool:
        return rec["ty"] == "fl" and rec["token"] == CARD_TOKEN and str(rec["group"]).startswith(CARD) \
            and CARD_SOLID[0] <= rec["paint"] <= CARD_SOLID[1]

    def carried(self, frames):
        """Mark what a card carries: a paint whose whole box, stroke and all, lies on a card's fill that is
        drawn under it and is about as solid as it is."""
        for records in frames:
            cards = [(n, rec) for n, rec in enumerate(records) if self.is_card(rec)]
            for n, rec in enumerate(records):
                x0, y0, x1, y1 = rec["box"]
                rec["on_card"] = any(
                    m > n and under["alpha"] >= 0.85 * rec["alpha"]
                    and under["geo"][0] <= x0 + 1e-6 and under["geo"][1] <= y0 + 1e-6
                    and under["geo"][2] >= x1 - 1e-6 and under["geo"][3] >= y1 - 1e-6 for m, under in cards)

    def path_at(self, ks, frame):
        """The numbers of a keyframed path at a frame."""
        keys = ks["k"]

        def flat(s):
            s = s[0] if isinstance(s, list) else s
            return [x for part in ("v", "i", "o") for q in s[part] for x in q]

        if frame <= keys[0]["t"]:
            return flat(keys[0]["s"])
        for a, b in zip(keys, keys[1:]):
            if a["t"] <= frame < b["t"]:
                if a.get("h") == 1:
                    return flat(a["s"])
                curve = tuple(v[0] if isinstance(v, list) else v
                              for v in (a["o"]["x"], a["o"]["y"], a["i"]["x"], a["i"]["y"]))
                u = bezier_y(curve, (frame - a["t"]) / (b["t"] - a["t"]))
                return [x + (y - x) * u for x, y in zip(flat(a["s"]), flat(a.get("e", b["s"])))]
        return flat(keys[-1]["s"])

    def values(self, frame):
        """Every animated number of the document at a frame, paths too."""
        out = []

        def visit(node):
            if isinstance(node, dict):
                if node.get("ty") == "sh" and isinstance(node.get("ks"), dict) and node["ks"].get("a") == 1:
                    out.append(tuple(round(x, 3) for x in self.path_at(node["ks"], frame)))
                    return
                if node.get("a") == 1 and isinstance(node.get("k"), list) and "s" in node["k"][0] \
                        and isinstance(node["k"][0]["s"], list) and is_num(node["k"][0]["s"][0]):
                    out.append(tuple(round(x, 3) for x in self.at(node, frame, ())))
                for v in node.values():
                    visit(v)
            elif isinstance(node, list):
                for v in node:
                    visit(v)

        visit(self.doc["layers"])
        return out

    def seam(self, frames):
        """Frame 180 is frame 0, and the loop meets on an empty picture."""
        if self.values(OP) != self.values(0):
            self.err("loop", "frame %d is not frame 0" % OP)
        for frame in (0, OP - 1):
            if frames[frame]:
                rec = frames[frame][0]
                self.err("loop", "frame %d is not empty (%s / %s is drawn)" % (frame, rec["layer"], rec["group"]))

    def settled(self, frames):
        """Nothing moves for HOLD frames from the hero frame on."""
        def snapshot(frame):
            return [tuple(round(x, 3) for x in rec["box"]) + (round(rec["alpha"], 4),) for rec in frames[frame]]

        hero = int(self.hero)
        if not frames[hero]:
            self.err("hold", "the hero frame %d is empty" % hero)
        still = self.values(hero)
        for frame in range(hero + 1, hero + HOLD + 1):
            if self.values(frame) != still or snapshot(frame) != snapshot(hero):
                self.err("hold", "the picture moves at frame %d, within %d frames of the hero frame %d"
                         % (frame, HOLD, hero))
                break

    def grounds(self, frames):
        """No background: a fill over more than 8 % of the frame is a tint (30 % or less), a card, or
        something a card carries."""
        area, seen = self.spec["w"] * self.spec["h"], set()
        for frame, records in enumerate(frames):
            for rec in records:
                x0, y0, x1, y1 = rec["geo"]
                where = "%s / %s" % (rec["layer"], rec["group"])
                if rec["ty"] == "fl" and (x1 - x0) * (y1 - y0) > 0.08 * area and rec["alpha"] > 0.30 \
                        and not self.is_card(rec) and not rec["on_card"] and where not in seen:
                    seen.add(where)
                    self.err("ground", "%r fills %.0f %% of the frame at %.0f %% opacity (frame %d)"
                             % (where, 100 * (x1 - x0) * (y1 - y0) / area, 100 * rec["alpha"], frame))

    def edges(self, frames):
        """Everything coloured has a @canvas edge under it in its layer, or a card carries it."""
        def most(prop):
            k = prop["k"]
            return max(key["s"][0] for key in k) if prop.get("a") == 1 else (k[0] if isinstance(k, list) else k)

        # The lines that are ever seen (more than a tint) with no card under them.
        bare = set((rec["layer"], rec["group"]) for records in frames for rec in records
                   if rec["ty"] == "st" and rec["alpha"] > TINT / 100 and not rec["on_card"])

        # Strokes: the same geometry, trim and transform under it, stroked wider in @canvas.
        for item in self.doc["layers"]:
            units = []      # top first
            for group in item["shapes"]:
                it = group["it"]
                paint = next((x for x in it if x["ty"] in PAINTS), None)
                if paint is not None:
                    units.append((group.get("nm"), paint,
                                  json.dumps([x for x in it if x["ty"] in GEOMETRY | {"tm", "tr"}], sort_keys=True)))
            for n, (nm, paint, shape) in enumerate(units):
                token = paint.get("nm")
                if paint["ty"] != "st" or token == EDGE or token in ON_BADGE or most(paint["o"]) <= TINT \
                        or (item.get("nm"), nm) not in bare:
                    continue
                if not any(p["ty"] == "st" and p.get("nm") == EDGE and s == shape
                           and most(p["w"]) >= most(paint["w"]) + EDGE_EXTRA and most(p["o"]) >= 100
                           for _, p, s in units[n + 1:]):
                    self.err("edge", "the %s line %r in layer %r has no %s edge under it"
                             % (token, nm, item.get("nm"), EDGE))

        # Fills: a @canvas shape under it in the layer that shows at least 1 pt around it.
        seen = set()
        for frame, records in enumerate(frames):
            for n, rec in enumerate(records):
                where = "%s / %s" % (rec["layer"], rec["group"])
                if rec["ty"] != "fl" or rec["token"] == EDGE or rec["token"] in ON_BADGE or where in seen:
                    continue
                if rec["alpha"] <= TINT / 100 or rec["on_card"]:
                    continue
                x0, y0, x1, y1 = rec["box"]
                if not any(under["layer"] == rec["layer"] and under["token"] == EDGE
                           and under["box"][0] <= x0 - 1 and under["box"][1] <= y0 - 1
                           and under["box"][2] >= x1 + 1 and under["box"][3] >= y1 + 1
                           for under in records[n + 1:]):
                    seen.add(where)
                    self.err("edge", "the %s fill %r has no %s edge around it (frame %d)"
                             % (rec["token"], where, EDGE, frame))

    def anchors(self, frames):
        """The places the tour counts on."""
        for layer_nm, group_nm, frame, kind, want in self.spec["anchors"]:
            where = "%s / %s at frame %d" % (layer_nm, group_nm, frame)
            found = [rec for rec in frames[frame] if rec["layer"] == layer_nm and rec["group"] == group_nm]
            if not found:
                self.err("place", "%s is not drawn" % where)
                continue
            x0, y0, x1, y1 = found[0]["geo"]
            have = (x0, y0, x1, y1) if kind == "box" else ((x0 + x1) / 2, (y0 + y1) / 2)
            if any(w is not None and abs(a - w) > 0.05 for a, w in zip(have, want)):
                self.err("place", "%s: %s is %s, wants %s"
                         % (where, kind, tuple(round(a, 2) for a in have), want))


def check_theme() -> list:
    """The palette here against Theme.swift, when the file is there."""
    if not THEME.is_file():
        return []
    found = dict()
    pattern = re.compile(r"static let (\w+)\s*=\s*dyn\(0x([0-9A-Fa-f]{6}),\s*(?:[0-9.]+,\s*)?0x([0-9A-Fa-f]{6})")
    for m in pattern.finditer(THEME.read_text(encoding="utf-8")):
        found[m.group(1)] = (m.group(2).upper(), m.group(3).upper())
    out = []
    for token, pair in TOKENS.items():
        theirs = found.get(token[1:])
        if theirs is None:
            out.append("Theme.swift has no `%s`" % token[1:])
        elif theirs != pair:
            out.append("%s is %s / %s here, %s / %s in Theme.swift" % ((token,) + pair + theirs))
    return out


def check_file(path: Path, spec):
    """Returns (errors, one line of facts)."""
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as e:
        return ["cannot read: %s" % e], ""
    size = len(text.encode("utf-8"))
    try:
        doc = json.loads(text)
    except ValueError as e:
        return ["not JSON: %s" % e], "%d bytes" % size
    if not isinstance(doc, dict):
        return ["not a JSON object"], "%d bytes" % size
    if re.search(r'"ty"\s*:\s*5\b', text):
        return ["holds a text layer (ty 5)"], "%d bytes" % size
    checker = Checker(doc, spec).run()
    facts = "%6d bytes  %d x %d  layers %2d  shapes %3d  hero %s" % (
        size, spec["w"], spec["h"], checker.layers, checker.shapes,
        "%g" % checker.hero if checker.hero is not None else "-")
    return checker.errors, facts


def write(path: Path, text: str) -> None:
    """Temp file, then rename; LF line ends on every system."""
    tmp = path.with_name(path.name + ".tmp")
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    tmp.replace(path)


def embed(target: Path, payload: dict) -> None:
    text = target.read_text(encoding="utf-8")
    if text.count(BEGIN) != 1 or text.count(END) != 1 or text.index(BEGIN) > text.index(END):
        raise SystemExit("%s: wants one %s ... %s pair" % (target, BEGIN, END))
    body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).replace("</", "<\\/")
    head, rest = text.split(BEGIN, 1)
    write(target, head + BEGIN + body + END + rest.split(END, 1)[1])


def main() -> int:
    parser = argparse.ArgumentParser(description="Make and check the spotlight and guide Lottie animations.")
    parser.add_argument("--check", action="store_true", help="check the files that are there; write nothing")
    parser.add_argument("--embed", metavar="FILE", type=Path, help="put the animations into this HTML preview")
    args = parser.parse_args()

    failed = False
    for problem in check_theme():
        failed = True
        print("palette: " + problem)

    if not args.check:
        OUT_DIR.mkdir(parents=True, exist_ok=True)
        for name in NAMES:
            write(OUT_DIR / (name + ".json"), render(name))

    for name in NAMES:
        path = OUT_DIR / (name + ".json")
        errors, facts = check_file(path, SPECS[name])
        print("%-22s %s  %s" % (path.name, facts, "FAILED" if errors else "ok"))
        for line in errors:
            failed = True
            print("    " + line)

    if args.embed and not failed:
        wanted = re.search(r"/\*LOTTIE-NAMES:([^*]*)\*/", args.embed.read_text(encoding="utf-8"))
        shown = [n.strip() for n in wanted.group(1).split(",") if n.strip()] if wanted \
            else [n for n in NAMES if n.startswith("spotlight-")]
        unknown = [n for n in shown if n not in SPECS]
        if unknown:
            raise SystemExit("%s asks for %s, which this script does not make" % (args.embed, ", ".join(unknown)))
        embed(args.embed, {name: json.loads((OUT_DIR / (name + ".json")).read_text(encoding="utf-8"))
                           for name in shown})
        print("preview: %s (%s)" % (args.embed, ", ".join(shown)))
    print("FAILED" if failed else "all checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
