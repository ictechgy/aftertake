#!/usr/bin/env python3
"""Make the four onboarding animations and check them.

Writes app/Resources/Lottie/onboarding-{mark,compare,save,stems}.json: plain Bodymovin/Lottie 5.7.14 shape
animations (320 x 140, 60 fps, 210 frames = a 3.5 s loop, a `hero` marker on the settled frame). No text
layers, no images, no gradients, no masks: shape layers with rectangles, ellipses, paths, trim paths, fills
and strokes only, so the app's own small player (UI/Common/LottieView.swift) and any other Lottie player
draw the same thing.

Colours: every fill and stroke carries AfterTake's light colour in `c` and the name of its Theme token in
`nm` ("@waveNow", "@markTone", ...). The app reads the name and draws the light or the dark colour; other
players ignore it and draw the light one. A soft tint is the token at a low `o`, never a new colour.

How the files are built so that every player agrees:
  * a paint sits in a group of its own with the geometry it paints (geometry, trim, paint, transform),
    so nothing depends on how a player orders a fill and a stroke that share a group;
  * a spring is three keyframes (40 % -> 112 % -> 100 %), never an easing curve that leaves 0...1;
  * nothing is scaled to zero, and only paths are trimmed (players start a rectangle at different corners);
  * every animated value ends where it began, so frame 210 is frame 0.

Usage: scripts/generate-onboarding-lottie.py [--check] [--embed FILE]
  --check        check the files that are there; write nothing.
  --embed FILE   also put the four animations into an HTML preview, between its
                 /*LOTTIE-PAYLOAD-BEGIN*/ and /*LOTTIE-PAYLOAD-END*/ marks.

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

VERSION, FR, OP, W, H = "5.7.14", 60, 210, 320, 140
SAFE = (16.0, 12.0, 304.0, 128.0)  # all artwork stays inside: x0, y0, x1, y1
HOLD = 42  # frames (0.7 s) the settled picture stays still from the hero frame on
NAMES = ("onboarding-mark", "onboarding-compare", "onboarding-save", "onboarding-stems")
BEGIN, END = "/*LOTTIE-PAYLOAD-BEGIN*/", "/*LOTTIE-PAYLOAD-END*/"

# Theme.swift's tokens: light, dark. The dark value is only checked against Theme.swift here.
TOKENS = {
    "@canvas": ("ECEEF2", "17181C"), "@surface": ("E6E9EF", "1D1F24"), "@lane": ("FFFFFF", "101114"),
    "@well": ("E5E8EE", "262930"), "@hairline": ("DDE0E7", "292C35"), "@edge": ("C7CCD6", "3D414E"),
    "@ink": ("171A21", "F1F3F7"), "@primaryInk": ("FFFFFF", "17181C"), "@sub": ("5C6473", "8D94A3"),
    "@faint": ("AEB5C2", "4B5261"), "@wave": ("AEBFE8", "3F5487"), "@waveNow": ("3B63C8", "80A0F4"),
    "@waveFill": ("E9EFFD", "232B40"), "@waveEdge": ("A7BCE9", "405891"), "@markTone": ("D45249", "FF7C72"),
    "@markInk": ("FFFFFF", "17181C"), "@dim": ("8A919E", "8A919E"), "@hud": ("1C1C1E", "3A3A3C"),
    "@hudInk": ("F4F5F8", "F4F5F8"),
}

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


def card(nm, x0, y0, x1, y1, r, fill_token, stroke_token, sw=1.0, dash=None, lc=2):
    """A rounded card and its edge, the edge drawn inside the card's bounds. Returns [fill, edge]."""
    c, size = ((x0 + x1) / 2, (y0 + y1) / 2), (x1 - x0, y1 - y0)
    out = []
    if fill_token:
        out.append(filled(nm + " fill", [rc(c, size, r)], fill_token))
    if stroke_token:
        inner = rc(c, (size[0] - sw, size[1] - sw), r - sw / 2)
        out.append(stroked(nm + " edge", [inner], stroke_token, sw, dash=dash, lc=lc))
    return out


def bar(x, cy, h, w=4.0):
    """One bar of a waveform: a vertical capsule. `h` may be an Anim of heights."""
    if isinstance(h, Anim):
        size = Anim(*[(f[0], (w, f[1])) + tuple(f[2:]) for f in h.frames])
    else:
        size = (w, h)
    return rc((x, cy), size, w / 2)


def bars(nm, xs, cy, hs, token, w=4.0, **transform):
    """A row of bars under one fill."""
    return filled(nm, [bar(x, cy, h, w) for x, h in zip(xs, hs)], token, **transform)


def spread(x0, x1, n):
    return [x0 + (x1 - x0) * k / (n - 1) for k in range(n)]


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


def comp(nm, layers, hero):
    """The animation; `layers` are written bottom-up."""
    ordered = list(reversed(layers))
    for n, item in enumerate(ordered):
        item["ind"] = n + 1
    return {"v": VERSION, "fr": FR, "ip": 0, "op": OP, "w": W, "h": H, "nm": nm, "ddd": 0, "assets": [],
            "layers": ordered, "markers": [{"tm": hero, "cm": "hero", "dr": 0}]}


def pop(t, lo=40, over=112, up=11, settle=8):
    """A badge popping in at frame t: scale keyframes with a gentle overshoot (opacity is keyed apart)."""
    return [(t, (lo, lo), "out"), (t + up, (over, over), "inout"), (t + up + settle, (100, 100))]


# ---------------------------------------------------------------------------------------------------------
# 1. Mark a spot: a pointer drags across the rough part of the waveform; a marker is left there.

def scene_mark():
    hero, cy = 135, 82
    xs = spread(42, 278, 26)
    hs = [8, 14, 22, 16, 26, 34, 24, 30, 20, 12, 18, 28, 22, 16, 44, 12, 50, 18, 46, 10, 20, 28, 18, 24, 14, 8]
    rough = range(14, 20)
    # The span runs from halfway before the first rough bar to halfway after the last one.
    left, right1 = (xs[13] + xs[14]) / 2, (xs[19] + xs[20]) / 2
    right0 = left + 6                                    # its right edge as the press begins
    press, drag0, drag1, release, fade0, fade1 = 42, 54, 102, 104, 182, 202
    py = 87.0                                            # the pointer rides just under the centre line

    def span_box(right):
        return ((left + right) / 2, cy), (right - left, 62)

    (c0, s0), (c1, s1) = span_box(right0), span_box(right1)
    span_p = Anim((drag0, c0, "inout"), (drag1, c1, "lin"), (204, c1, "lin"), (OP, c0))
    span_s = Anim((drag0, s0, "inout"), (drag1, s1, "lin"), (204, s1, "lin"), (OP, s0))
    span = layer("span", [
        filled("span tint", [rc(span_p, span_s, 6)], "@markTone", o=16),
        stroked("span edge", [rc(span_p, span_s, 6)], "@markTone", 1.25),
    ], o=Anim((press + 2, 0, "out"), (press + 8, 100, "lin"), (fade0, 100, "inout"), (fade1, 0)))

    # A bar turns coral as the span's edge passes it.
    def passed(x):
        for half in range(2 * drag0, 2 * drag1 + 1):
            t = half / 2
            edge = right0 + (right1 - right0) * bezier_y(EASE["inout"], (t - drag0) / (drag1 - drag0))
            if edge >= x - 2:
                return int(round(t))
        return drag1

    coral = []
    for n in rough:
        t = passed(xs[n])
        coral.append(filled("rough bar %d" % (n + 1), [bar(xs[n], cy, hs[n])], "@markTone",
                            o=Anim((t - 2, 0, "out"), (t + 6, 100, "lin"), (fade0, 100, "inout"), (fade1, 0))))

    pointer = layer("pointer", [
        filled("pointer dot", [el((0, 0), (14, 14))], "@ink", o=92),
        stroked("pointer rim", [el((0, 0), (14, 14))], "@primaryInk", 1.5),
    ], p=Anim((14, (146, 112), "out"), (40, (right0 - 2, py), "lin"), (drag0, (right0 - 2, py), "inout"),
              (drag1, (right1 - 2, py), "lin"), (112, (right1 - 2, py), "inout"), (132, (240, 104), "lin"),
              (204, (240, 104), "lin"), (OP, (146, 112))),
       s=Anim((press, (100, 100), "soft"), (press + 6, (84, 84), "lin"), (release, (84, 84), "out"),
              (release + 7, (100, 100))),
       o=Anim((14, 0, "out"), (24, 100, "lin"), (114, 100, "soft"), (130, 0)))

    ring = layer("press ring", [
        stroked("ring", [el((0, 0), Anim((press + 2, (14, 14), "out"), (press + 24, (34, 34), "lin"),
                                         (204, (34, 34), "lin"), (OP, (14, 14))))], "@ink", 1.25),
    ], p=(right0 - 2, py), o=Anim((press + 2, 0, "lin"), (press + 4, 45, "out"), (press + 24, 0)))

    mid = (left + right1) / 2
    stem = layer("marker stem", [
        stroked("stem", [sh([(mid, 51), (mid, 35)])], "@markTone", 1.5,
                trim=tm(e=Anim((release, 0, "out"), (release + 10, 100, "lin"), (204, 100, "lin"), (OP, 0)))),
    ], o=Anim((release, 0, "lin"), (release + 2, 100, "lin"), (fade0, 100, "inout"), (fade1, 0)))

    flag = layer("marker", [
        filled("flag", [rc((mid, 26), (32, 16), 8)], "@markTone"),
        filled("flag dot", [el((mid - 7.5, 26), (4.5, 4.5))], "@markInk"),
        filled("flag bar", [rc((mid + 3.5, 26), (11, 3), 1.5)], "@markInk"),
    ], p=(mid, 34), a=(mid, 34),
       s=Anim(*(pop(110) + [(fade0, (100, 100), "inout"), (fade1, (92, 92), "lin"), (204, (92, 92), "lin"),
                            (OP, (40, 40))])),
       o=Anim((110, 0, "out"), (116, 100, "lin"), (fade0, 100, "inout"), (fade1 - 2, 0)))

    return comp("onboarding-mark", [
        layer("waveform card", card("card", 24, 44, 296, 120, 12, "@lane", "@edge")),
        span,
        layer("waveform", [bars("bars", xs, cy, hs, "@wave")]),
        layer("rough bars", coral),
        stem, flag, ring, pointer,
    ], hero)


# ---------------------------------------------------------------------------------------------------------
# 2. Compare: the switch goes from the original to the fixed version, the waveform calms, the pick is made.

def scene_compare():
    hero, cy = 145, 72
    slide0, slide1, back0, back1 = 60, 84, 188, 208
    ax, bx, sy = 136.0, 184.0, 25.0                      # the two cells of the switch

    def glyph(cx, hs, tokens):
        return [filled("glyph bar", [bar(cx + dx, sy, h, 2)], token)
                for dx, h, token in zip((-4.5, 0, 4.5), hs, tokens)]

    a_hs, b_hs = (5, 10, 4), (6, 9, 6)
    thumb = layer("thumb", [
        filled("thumb face", [rc((0, 0), (46, 16), 8)], "@lane"),
        stroked("thumb edge", [rc((0, 0), (45, 15), 7.5)], "@edge", 1),
    ], p=Anim((slide0, (ax, sy), "inout"), (slide1, (bx, sy), "lin"), (back0, (bx, sy), "inout"),
              (back1, (ax, sy))))

    def pulses(*starts):
        frames = []
        for t in starts:
            frames += [(t, 0, "out"), (t + 8, 90, "soft")]
        return Anim(*(frames + [(starts[-1] + 24, 0)]))

    def ripple(nm, cx, mid, token, first):
        return layer(nm, [
            stroked("near arc", [arc_path(cx, sy, 15.5, mid - 30, mid + 30)], token, 1.5,
                    o=pulses(first, first + 24)),
            stroked("far arc", [arc_path(cx, sy, 20, mid - 26, mid + 26)], token, 1.5,
                    o=pulses(first + 6, first + 30)),
        ])

    # The waveform: rough with a spike in the original, even in the fixed version.
    xs = spread(44, 276, 24)
    rough = [10, 18, 12, 26, 14, 22, 30, 16, 24, 12, 20, 14, 40, 8, 44, 10, 26, 14, 30, 18, 22, 12, 16, 8]
    calm = [8, 12, 16, 20, 24, 22, 26, 30, 28, 32, 30, 34, 32, 34, 30, 32, 28, 30, 26, 22, 24, 18, 14, 10]
    spike = (12, 13, 14)

    def morph(n):
        go, ret = int(round(62 + 0.9 * n)), int(round(back0 + 0.3 * n))
        return Anim((go, rough[n], "inout"), (go + 26, calm[n], "lin"), (ret, calm[n], "inout"),
                    (ret + 14, rough[n]))

    def wave(nm, token, which, **kw):
        return layer(nm, [bars("bars", [xs[n] for n in which], cy, [morph(n) for n in which], token)], **kw)

    every = range(len(xs))
    choose = layer("choose button", [
        filled("button", [rc((266, 116), (60, 22), 11)], "@ink"),
        filled("label", [rc((266, 116), (20, 3), 1.5)], "@primaryInk",
               o=Anim((116, 60, "soft"), (123, 0, "lin"), (194, 0, "inout"), (back1, 60))),
        stroked("check", [check_path(266, 116, 11)], "@primaryInk", 2,
                trim=tm(e=Anim((122, 0, "out"), (140, 100, "lin"), (202, 100, "lin"), (back1, 0))),
                o=Anim((120, 0, "lin"), (122, 100, "lin"), (back0, 100, "inout"), (200, 0))),
    ], p=(266, 116), a=(266, 116),
       s=Anim((116, (100, 100), "soft"), (121, (93, 93), "out"), (128, (104, 104), "inout"), (135, (100, 100))))

    return comp("onboarding-compare", [
        ripple("ripple original", 121, 180, "@wave", 4),
        ripple("ripple fixed", 199, 0, "@waveNow", 84),
        layer("switch", card("groove", 110, 14, 210, 36, 11, "@well", "@hairline")),
        thumb,
        layer("glyphs", glyph(ax, a_hs, ["@faint"] * 3) + glyph(bx, b_hs, ["@faint"] * 3)),
        layer("glyph original", glyph(ax, a_hs, ("@sub", "@markTone", "@sub")),
              o=Anim((slide0, 100, "inout"), (slide0 + 16, 0, "lin"), (back0 + 2, 0, "inout"), (back1, 100))),
        layer("glyph fixed", glyph(bx, b_hs, ["@waveNow"] * 3),
              o=Anim((slide0 + 8, 0, "inout"), (slide1, 100, "lin"), (back0, 100, "inout"), (back0 + 14, 0))),
        layer("waveform card", card("card", 24, 44, 296, 100, 12, "@lane", "@edge")),
        wave("waveform original", "@wave", every),
        wave("waveform spike", "@markTone", spike,
             o=Anim((62, 100, "inout"), (84, 0, "lin"), (192, 0, "inout"), (back1, 100))),
        wave("waveform fixed", "@waveNow", every,
             o=Anim((66, 0, "inout"), (100, 100, "lin"), (back0, 100, "inout"), (204, 0))),
        choose,
    ], hero)


# ---------------------------------------------------------------------------------------------------------
# 3. Save: the original stays as it is; the chosen fixes travel into a new file.

def scene_save():
    hero, cy = 145, 70
    back0 = 188
    lx = spread(40, 100, 7)
    rx = spread(220, 280, 7)
    left_hs = [14, 30, 18, 38, 12, 28, 16]
    right_hs = [16, 24, 30, 34, 30, 24, 16]

    sx, sy2 = 35.5, 44.0   # the shield: the original is kept
    shield = sh([(sx - 4.5, sy2 - 4.4), (sx, sy2 - 5.6), (sx + 4.5, sy2 - 4.4), (sx + 4.5, sy2 + 0.4),
                 (sx, sy2 + 5.6), (sx - 4.5, sy2 + 0.4)],
                i=[(0, 0), (-1.6, 0.5), (0, 0), (0, 0), (2.6, -1.4), (0, 2.8)],
                o=[(1.6, -0.5), (0, 0), (0, 0), (0, 2.8), (-2.6, -1.4), (0, 0)], closed=True)
    original = layer("original", card("card", 22, 30, 118, 110, 12, "@lane", "@edge") + [
        bars("bars", lx, cy + 4, left_hs, "@wave"),
        stroked("kept", [shield], "@sub", 1.25),
    ])

    track_y, x0, x1 = float(cy), 126.0, 188.0
    arrow = sh([(190, track_y - 5), (195, track_y), (190, track_y + 5)])
    track = layer("track", [
        stroked("dashes", [sh([(x0, track_y), (x1, track_y)])], "@faint", 1.5, dash=(2, 4), lc=1),
        stroked("arrow", [arrow], "@faint", 1.5),
    ])

    # Two fixes glide to the new file; the line is drawn behind the second one.
    go1, go2, glide = 42, 52, 32
    start1, start2, inside = 156.0, 136.0, 214.0

    def second_x(t):
        return start2 + (inside - start2) * bezier_y(EASE["inout"], min(1.0, max(0.0, (t - go2) / glide)))

    drawn = []
    for t in range(go2, go2 + glide + 1, 4):
        e = min(100.0, max(0.0, (second_x(t) - 4 - x0) / (x1 - x0) * 100))
        drawn.append((t, round(e, 2), "lin"))
        if e >= 100:
            break
    drawn += [(204, 100, "lin"), (OP, drawn[0][1])]
    flow = layer("flow", [
        stroked("line", [sh([(x0, track_y), (x1, track_y)])], "@waveNow", 1.5, trim=tm(e=Anim(*drawn))),
        stroked("arrow", [arrow], "@waveNow", 1.5,
                o=Anim((go2 + glide - 8, 0, "out"), (go2 + glide + 4, 100, "lin"), (204, 100, "lin"), (OP, 0))),
    ], o=Anim((go2 - 2, 0, "lin"), (go2 + 1, 100, "lin"), (back0, 100, "inout"), (202, 0)))

    def fix(nm, start, born, go):
        return layer(nm, [
            filled("badge", [el((0, 0), (16, 16))], "@waveNow"),
            stroked("badge check", [check_path(0, 0, 7.5)], "@primaryInk", 1.5),
        ], p=Anim((go, (start, track_y), "inout"), (go + glide, (inside, track_y), "lin"),
              (204, (inside, track_y), "lin"), (OP, (start, track_y))),
           s=Anim(*(pop(born, over=114, up=9, settle=7) + [(204, (100, 100), "lin"), (OP, (40, 40))])),
           o=Anim((born, 0, "out"), (born + 6, 100, "lin"), (go + glide - 10, 100, "soft"), (go + glide, 0)))

    slot = layer("new file slot", card("slot", 202, 30, 298, 110, 12, "@lane", "@edge", dash=(3, 3), lc=1))
    saved_edge = layer("new file edge", card("edge", 202, 30, 298, 110, 12, None, "@waveNow", sw=1.5),
                       o=Anim((70, 0, "out"), (88, 100, "lin"), (back0, 100, "inout"), (204, 0)))
    grow = [Anim((74 + 3 * n, 4, "out"), (94 + 3 * n, h, "lin"), (204, h, "lin"), (OP, 4))
            for n, h in enumerate(right_hs)]
    saved_bars = layer("new file bars", [bars("bars", rx, cy + 4, grow, "@waveNow")],
                       o=Anim((72, 0, "lin"), (78, 100, "lin"), (back0, 100, "inout"), (202, 0)))

    bx, by = 290.0, 37.0
    done = layer("saved", [
        filled("halo", [el((bx, by), (23, 23))], "@canvas"),
        filled("disc", [el((bx, by), (20, 20))], "@waveNow"),
        stroked("check", [check_path(bx, by, 9.5)], "@primaryInk", 2,
                trim=tm(e=Anim((112, 0, "out"), (128, 100, "lin"), (204, 100, "lin"), (OP, 0)))),
    ], p=(bx, by), a=(bx, by),
       s=Anim(*(pop(106, over=114) + [(back0, (100, 100), "inout"), (202, (88, 88), "lin"), (204, (88, 88), "lin"),
                                     (OP, (40, 40))])),
       o=Anim((106, 0, "out"), (112, 100, "lin"), (back0, 100, "inout"), (200, 0)))

    return comp("onboarding-save", [
        original, track, flow,
        fix("fix 2", start2, 20, go2), fix("fix 1", start1, 14, go1),
        slot, saved_edge, saved_bars, done,
    ], hero)


# ---------------------------------------------------------------------------------------------------------
# 4. Stems: the rail's stems tile brings two lanes, and the line above them is dragged to share the room.

def scene_stems():
    """A small AfterTake window: a tile on the left rail brings the stem lanes, and the line under the zoomed lane is
    dragged to share the room. The same picture as `spotlight-stage`, for the help sheet's size."""
    hero = 134
    tap, grab, drop = 30, 84, 108
    back0, gone = 180, 192                       # the lanes go; the zoomed lane takes its room back until OP
    rail_x, edge, x0, x1 = 36.0, 55.0, 63.0, 297.0
    tile_ys = (29.0, 54.0, 79.0, 104.0)
    mid_x, wide = (x0 + x1) / 2, x1 - x0

    frame = layer("window", card("window", 16, 12, 304, 128, 11, "@lane", "@edge") + [
        stroked("rail line", [sh([(edge, 13), (edge, 127)])], "@hairline", 1.0, lc=1)])

    # The rail's four tiles: detail, spectrum, stems, lyrics.
    def glyph(n, token, o=100):
        x, y = rail_x, tile_ys[n]
        if n == 0:
            paths, w = [rc((x, y), (10, 3.4), 1.5), sh([(x - 2.4, y - 4.2), (x, y - 6.4), (x + 2.4, y - 4.2)]),
                        sh([(x - 2.4, y + 4.2), (x, y + 6.4), (x + 2.4, y + 4.2)])], 1.2
        elif n == 1:
            paths, w = [sh([(x - 6.4, y + 0.5), (x - 3.3, y + 0.5), (x - 1.3, y - 5), (x + 1.5, y + 5),
                            (x + 3.3, y + 0.5), (x + 6.4, y + 0.5)])], 1.2
        elif n == 2:
            paths, w = [sh([(x, y - 5.6), (x + 6, y - 2.5), (x, y + 0.6), (x - 6, y - 2.5)], closed=True),
                        sh([(x - 6, y + 0.6), (x, y + 3.7), (x + 6, y + 0.6)]),
                        sh([(x - 6, y + 3.6), (x, y + 6.7), (x + 6, y + 3.6)])], 1.1
        else:
            paths, w = [sh([(x - 5.5, y - 4), (x + 5.5, y - 4)]), sh([(x - 5.5, y), (x + 3.2, y)]),
                        sh([(x - 5.5, y + 4), (x + 4.5, y + 4)])], 1.3
        return stroked("glyph %d" % (n + 1), paths, token, w, o=o)

    def tile(n):
        box = [rc((rail_x, tile_ys[n]), (27, 21), 6)]
        return [filled("tile %d" % (n + 1), box, "@waveFill"), stroked("tile %d edge" % (n + 1), box, "@waveEdge", 1.0),
                glyph(n, "@waveNow")]

    fade = [(tap + 1, 0, "soft"), (tap + 8, 100, "lin"), (back0, 100, "inout"), (gone, 0)]
    rail = layer("rail", tile(0) + [glyph(1, "@dim"), glyph(3, "@dim"),
                                    glyph(2, "@dim", o=Anim(*[(f[0], 100 - f[1]) + tuple(f[2:]) for f in fade]))])
    lit = layer("rail stems", tile(2), o=Anim(*fade))

    # The whole song, its markers and the lens on it.
    song_hs = [4, 6, 9, 5, 7, 11, 8, 13, 15, 10, 14, 16, 9, 12, 7, 5, 8, 10, 6, 9, 13, 16, 12, 15, 17, 11, 14, 16, 10, 13,
               7, 9, 12, 8, 5, 7, 4, 3]
    song = layer("song", [
        filled("well", [rc((mid_x, 31), (wide, 22), 5)], "@waveFill"),
        bars("bars", spread(x0 + 5, x1 - 5, len(song_hs)), 31, song_hs, "@wave", w=2.4),
        filled("spans", [rc((118, 31), (12, 22), 0), rc((210, 31), (16, 22), 0)], "@markTone", o=20),
        stroked("lens", [rc((193, 31), (66, 18), 3.5)], "@waveNow", 1.25),
        filled("dots", [el((112, 25.5), (5, 5)), el((202, 25.5), (5, 5))], "@markTone"),
    ])

    def stretch(frames, whole):
        """Keyframes (frame, top, bottom, ease) as a lane's position and size, and the transform that stretches what
        was drawn for `whole` with it. They end where they began."""
        first = frames[0]
        frames = frames + [(OP, first[1], first[2])]
        pos = [(f[0], (mid_x, (f[1] + f[2]) / 2)) + tuple(f[3:]) for f in frames]
        size = [(f[0], (wide, f[2] - f[1])) + tuple(f[3:]) for f in frames]
        part = [(f[0], (100, 100 * (f[2] - f[1]) / (whole[1] - whole[0]))) + tuple(f[3:]) for f in frames]
        return Anim(*pos), Anim(*size), {"p": Anim(*pos), "a": (mid_x, sum(whole) / 2), "s": Anim(*part)}

    pos, size, move = stretch([(tap + 4, 48, 120, "soft"), (tap + 24, 48, 80, "lin"), (grab + 2, 48, 80, "inout"),
                               (drop, 48, 90, "lin"), (back0 + 4, 48, 90, "inout")], (48, 80))
    zoom_hs = [9, 14, 11, 18, 23, 15, 20, 26, 12, 9, 15, 22, 27, 19, 24, 28, 17, 12, 8, 13, 19, 25, 21, 27, 16, 11, 18, 24,
               14, 20, 12, 8]
    zoom = layer("zoom", [
        filled("well", [rc(pos, size, 5)], "@waveFill"),
        filled("span", [rc((181, 64), (38, 32), 0)], "@markTone", o=18, **move),
        bars("bars", spread(x0 + 7, x1 - 7, len(zoom_hs)), 64, zoom_hs, "@waveNow", w=3.4, **move),
    ])

    voice = [1.8, 4, 8, 11, 9, 6, 3, 1.8, 1.8, 3, 7, 10, 12, 9, 7, 4, 1.8, 1.8, 1.8, 5, 9, 12, 10, 7, 9, 5, 3, 1.8, 1.8, 4, 8, 11,
             8, 5, 2.5, 1.8]
    drums = [12, 6, 3, 1.8] * 9

    def stem(n, token, hs, tops):
        (t0, b0), (t1, b1) = tops
        y, t = (t0 + b0) / 2, tap + 13 + 5 * n
        pos, size, move = stretch([(grab + 2, t0, b0, "inout"), (drop, t1, b1, "lin"), (gone + 2, t1, b1, "inout")], (t0, b0))
        ride = {"p": move["p"], "a": move["a"]}
        sign = [filled("mic", [rc((x0 + 9, y - 1.4), (3.6, 6.4), 1.8)], token, **ride),
                stroked("mic stand", [sh([(x0 + 5.8, y - 0.4), (x0 + 9, y + 3), (x0 + 12.2, y - 0.4)],
                                         i=[(0, 0), (-1.8, 0), (0, 1.8)], o=[(0, 1.8), (1.8, 0), (0, 0)])], token, 1.1, **ride)] \
            if n == 0 else [stroked("drum", [el((x0 + 9, y), (7.5, 7.5)), el((x0 + 9, y), (2.8, 2.8))], token, 1.1, **ride)]
        return layer(("vocal", "drums")[n] + " lane", [filled("well", [rc(pos, size, 4.5)], "@well")] + sign + [
            bars("bars", spread(x0 + 22, x1 - 7, len(hs)), y, hs, token, w=2.2, **move)],
            p=Anim((t, (0, 6), "out"), (t + 14, (0, 0), "lin"), (gone + 2, (0, 0), "lin"), (OP, (0, 6))),
            o=Anim((t, 0, "out"), (t + 10, 100, "lin"), (back0, 100, "inout"), (gone, 0)))

    lanes = [stem(0, "@waveNow", voice, ((86, 101), (96, 106))), stem(1, "@dim", drums, ((105, 120), (110, 120)))]

    gy0, gy1 = 83.0, 93.0                        # the line between the lanes, before and after the drag
    at = Anim((grab + 2, (mid_x, gy0), "inout"), (drop, (mid_x, gy1), "lin"), (gone + 2, (mid_x, gy1), "lin"), (OP, (mid_x, gy0)))
    grip = layer("grip", [
        stroked("line", [sh([(x0 + 2, gy0), (x1 - 2, gy0)])], "@waveNow", 1.5,
                o=Anim((grab - 2, 0, "out"), (grab + 4, 100, "lin"), (drop + 2, 100, "inout"), (drop + 14, 0))),
        filled("grip", [rc((mid_x, gy0), (26, 3.2), 1.6)], "@waveNow"),
    ], p=at, a=(mid_x, gy0), o=Anim((tap + 24, 0, "out"), (tap + 34, 100, "lin"), (back0, 100, "inout"), (gone, 0)))

    ring = layer("tap ring", [stroked("ring", [el((rail_x, tile_ys[2]), Anim(
        (tap, (8, 8), "out"), (tap + 20, (25, 25), "lin"), (204, (25, 25), "lin"), (OP, (8, 8))))], "@waveNow", 1.6)],
        o=Anim((tap, 0, "lin"), (tap + 3, 85, "out"), (tap + 20, 0)))

    arrow = sh([(0, 0), (0, 16.2), (3.7, 12.7), (6.3, 18.8), (8.9, 17.7), (6.3, 11.8), (11.5, 11.8)], closed=True)
    hand = layer("pointer", [
        stroked("pointer edge", [arrow], "@canvas", 4.5), filled("pointer", [arrow], "@ink"),
        stroked("pointer rim", [arrow], "@ink", 1.0),
    ], p=Anim((8, (72, 98), "out"), (tap - 4, (rail_x, tile_ys[2]), "lin"), (tap + 16, (rail_x, tile_ys[2]), "inout"),
              (grab - 6, (mid_x, gy0), "lin"), (grab + 2, (mid_x, gy0), "inout"), (drop, (mid_x, gy1), "lin"),
              (drop + 6, (mid_x, gy1), "soft"), (hero - 2, (mid_x + 18, gy1 + 11), "lin"), (204, (mid_x + 18, gy1 + 11), "lin"),
              (OP, (72, 98))),
       s=Anim((tap, (100, 100), "soft"), (tap + 4, (84, 84), "out"), (tap + 12, (100, 100), "lin"),
              (grab - 4, (100, 100), "soft"), (grab + 1, (84, 84), "lin"), (drop, (84, 84), "out"), (drop + 8, (100, 100))),
       o=Anim((8, 0, "out"), (16, 100, "lin"), (back0, 100, "inout"), (gone, 0)))

    return comp("onboarding-stems", [frame, rail, lit, song, zoom] + lanes + [grip, ring, hand], hero)


SCENES = {"onboarding-mark": scene_mark, "onboarding-compare": scene_compare,
          "onboarding-save": scene_save, "onboarding-stems": scene_stems}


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
# The check. It reads a file as any player would and knows nothing about how the scenes were built.

GEOMETRY, PAINTS = {"rc", "el", "sh"}, {"fl", "st"}
SHAPE_TYPES = GEOMETRY | PAINTS | {"gr", "tm", "tr"}


def is_num(x) -> bool:
    return isinstance(x, (int, float)) and not isinstance(x, bool) and math.isfinite(x)


class Checker:
    def __init__(self, doc):
        self.doc, self.errors = doc, []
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
        doc = self.doc
        for key, want in (("v", VERSION), ("ddd", 0), ("fr", FR), ("ip", 0), ("op", OP), ("w", W), ("h", H)):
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
            if not isinstance(item, dict) or item.get("ty") not in (3, 4):
                self.err(where, "layer type %r is not supported (3 null, 4 shape)"
                         % (item.get("ty") if isinstance(item, dict) else None))
                continue
            ind = item.get("ind")
            if not isinstance(ind, int) or ind in inds:
                self.err(where, "`ind` must be a whole number used once")
            else:
                inds[ind] = item
            for key in ("ip", "op", "st"):
                if not is_num(item.get(key)):
                    self.err(where, "`%s` is missing" % key)
            if isinstance(item.get("ks"), dict):
                self.transform(item["ks"], where + " ks")
            else:
                self.err(where, "no `ks`")
            if item["ty"] == 4:
                self.items(item.get("shapes"), where + " shapes", top=True)
        for item in inds.values():
            seen, cursor = set(), item
            while cursor is not None and cursor.get("parent") is not None:
                parent = cursor["parent"]
                if parent not in inds:
                    self.err("layer %r" % item.get("nm"), "parent %r does not exist" % (parent,))
                    break
                if parent in seen:
                    self.err("layer %r" % item.get("nm"), "parents form a ring")
                    break
                seen.add(parent)
                cursor = inds[parent]
        markers = doc.get("markers")
        heroes = [m for m in markers if isinstance(m, dict) and m.get("cm") == "hero"] \
            if isinstance(markers, list) else []
        if len(heroes) != 1 or not is_num(heroes[0].get("tm")) or not 0 <= heroes[0]["tm"] < doc.get("op", 0):
            self.err("markers", "wants one `hero` marker with 0 <= tm < op")
        else:
            self.hero = heroes[0]["tm"]
        if not self.errors:
            self.bounds(inds)
            self.settled(inds)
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

    def layer_matrix(self, item, inds, frame):
        m = self.matrix(item["ks"], frame)
        if item.get("parent") is not None:
            m = self.mul(self.layer_matrix(inds[item["parent"]], inds, frame), m)
        return m

    def drawn(self, inds, frame):
        """Bounding boxes (in the frame's own space) of everything painted at a frame."""
        boxes = []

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

        def walk(items, m, alpha, where):
            last = items[-1] if items and items[-1].get("ty") == "tr" else None
            if last:
                m = self.mul(m, self.matrix(last, frame))
                alpha *= self.at(last.get("o"), frame, (100,))[0] / 100
            if alpha <= 0.004:
                return
            shapes, trimmed_away = [], False
            for n, item in enumerate(items):
                ty = item["ty"]
                if ty == "gr":
                    walk(item["it"], m, alpha, "%s / %s" % (where, item.get("nm")))
                elif ty in GEOMETRY:
                    shapes.append(geometry_box(item))
                elif ty == "tm":
                    s, e = self.at(item["s"], frame, (0,))[0], self.at(item["e"], frame, (100,))[0]
                    trimmed_away = abs(e - s) < 1e-6
                elif ty in PAINTS and not trimmed_away:
                    if alpha * self.at(item["o"], frame, (100,))[0] / 100 <= 0.004:
                        continue
                    grow = self.at(item["w"], frame, (0,))[0] / 2 if ty == "st" else 0
                    for x0, y0, x1, y1 in shapes:
                        corners = [(x0 - grow, y0 - grow), (x1 + grow, y0 - grow),
                                   (x0 - grow, y1 + grow), (x1 + grow, y1 + grow)]
                        pts = [(m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]) for x, y in corners]
                        boxes.append((min(q[0] for q in pts), min(q[1] for q in pts),
                                      max(q[0] for q in pts), max(q[1] for q in pts), where))

        for item in self.doc["layers"]:
            if item["ty"] != 4 or not item["ip"] <= frame < item["op"]:
                continue
            alpha = self.at(item["ks"].get("o"), frame, (100,))[0] / 100
            walk(item["shapes"], self.layer_matrix(item, inds, frame), alpha, item.get("nm"))
        return boxes

    def bounds(self, inds):
        worst = {}
        for frame in range(int(self.doc["op"])):
            for x0, y0, x1, y1, where in self.drawn(inds, frame):
                over = max(SAFE[0] - x0, SAFE[1] - y0, x1 - SAFE[2], y1 - SAFE[3])
                if over > 1e-6 and over > worst.get(where, (0,))[0]:
                    worst[where] = (over, frame)
        for where, (over, frame) in sorted(worst.items()):
            self.err("safe area", "%r leaves x %g...%g, y %g...%g by %.2f at frame %d"
                     % ((where, SAFE[0], SAFE[2], SAFE[1], SAFE[3], over, frame)))

    def settled(self, inds):
        """Nothing moves for HOLD frames from the hero frame on."""
        def snapshot(frame):
            return [tuple(round(x, 3) for x in box[:4]) for box in self.drawn(inds, frame)]

        def values(node, frame, out):
            if isinstance(node, dict):
                if node.get("a") == 1 and isinstance(node.get("k"), list) and "s" in node["k"][0] \
                        and isinstance(node["k"][0]["s"], list) and is_num(node["k"][0]["s"][0]):
                    out.append(tuple(round(x, 3) for x in self.at(node, frame, ())))
                for v in node.values():
                    values(v, frame, out)
            elif isinstance(node, list):
                for v in node:
                    values(v, frame, out)
            return out

        still = values(self.doc["layers"], self.hero, [])
        for frame in range(int(self.hero) + 1, int(self.hero) + HOLD + 1):
            if frame >= self.doc["op"] or values(self.doc["layers"], frame, []) != still \
                    or snapshot(frame) != snapshot(self.hero):
                self.err("hold", "the picture moves at frame %d, within %d frames of the hero frame %g"
                         % (frame, HOLD, self.hero))
                break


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


def check_file(path: Path):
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
    checker = Checker(doc).run()
    facts = "%6d bytes  layers %2d  shapes %3d  hero %s" % (size, checker.layers, checker.shapes,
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
    parser = argparse.ArgumentParser(description="Make and check the onboarding Lottie animations.")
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
        errors, facts = check_file(path)
        print("%-24s %s  %s" % (path.name, facts, "FAILED" if errors else "ok"))
        for line in errors:
            failed = True
            print("    " + line)

    if args.embed and not failed:
        embed(args.embed, {name: json.loads((OUT_DIR / (name + ".json")).read_text(encoding="utf-8"))
                           for name in NAMES})
        print("preview: %s" % args.embed)
    print("FAILED" if failed else "all checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
