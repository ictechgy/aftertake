#!/usr/bin/env python3
"""Make the Windows app's icon and tile images from the Mac app's icon.

Reads app/Resources/AppIcon.icns (never writes it; scripts/make-icon.swift draws it) and writes, into
windows/WinUI/Assets/:

    AppIcon.ico                                        16, 24, 32, 48, 64, 128 and 256 px, each a PNG
    StoreLogo.png                                      50 x 50
    Square44x44Logo.png                                44 x 44
    Square44x44Logo.scale-200.png                      88 x 88
    Square44x44Logo.targetsize-24_altform-unplated.png 24 x 24
    Square44x44Logo.targetsize-48_altform-unplated.png 48 x 48
    Square150x150Logo.png                              150 x 150
    Square150x150Logo.scale-200.png                    300 x 300
    LockScreenLogo.scale-200.png                       48 x 48
    Wide310x150Logo.scale-200.png                      620 x 300, the 256 px icon in the middle
    SplashScreen.scale-200.png                         1240 x 600, the 300 px icon in the middle

the names and sizes a WinUI 3 project's Package.appxmanifest and AfterTake.csproj (ApplicationIcon) ask for.

make-icon.swift draws two pictures: five bars and a wider marker at 16 and 32 px, seven bars above. A size is
taken from the drawing it belongs to, never from the other one: exact where the .icns has that size (16 from
`ic04`, 32 from `ic11`, 64 `ic12`, 128 `ic07`, 256 `ic08`/`ic13`, 512 `ic09`/`ic14`), else made smaller from
the 32 px drawing (24 px) or from a large drawing at least twice its size (48 px from 128, 150 and 300 px
from 512). Making smaller averages each pixel's area with premultiplied alpha, so the clear pixels around
the plate (black with alpha 0 in the file) never darken its edge.

Usage: scripts/export-winui-icons.py [--check] [--out DIR] [--icns PATH]
  --out DIR    where to write (default windows/WinUI/Assets)
  --icns PATH  another .icns (tests)
  --check      make everything in a temp folder and report: the .icns read, the .ico's 7 sizes, every PNG's
               signature, size and visible pixels, the wide and splash images centred. Writes nothing here.

Runs on the Python a Mac or a CI runner already has (3.9+), standard library only (zlib, struct): no Pillow,
Xcode or Swift, so it gives the same bytes on macOS and on windows-latest.
"""
from __future__ import annotations

import argparse
import functools
import math
import os
import struct
import sys
import tempfile
import zlib
from itertools import accumulate
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ICNS = ROOT / "app" / "Resources" / "AppIcon.icns"
OUT = ROOT / "windows" / "WinUI" / "Assets"

PNG_SIG = b"\x89PNG\r\n\x1a\n"
# icns chunk type -> pixel size (PNG or "ARGB" + Apple's run-length planes); older bitmap types are skipped
SIZES = {"ic04": 16, "icp4": 16, "ic05": 32, "icp5": 32, "ic11": 32, "ic12": 64, "ic07": 128, "ic13": 256,
         "ic08": 256, "ic14": 512, "ic09": 512, "ic10": 1024}
SMALL_MAX = 32               # make-icon.swift: `size <= 32 ? small : large`
LARGE_SOURCES = (64, 128, 256, 512)     # 1024 only when nothing smaller is there (slow to decode here)
ICO_SIZES = (16, 24, 32, 48, 64, 128, 256)
# file name -> (canvas width, canvas height, icon side)
PNGS = {
    "StoreLogo.png": (50, 50, 50),
    "Square44x44Logo.png": (44, 44, 44),
    "Square44x44Logo.scale-200.png": (88, 88, 88),
    "Square44x44Logo.targetsize-24_altform-unplated.png": (24, 24, 24),
    "Square44x44Logo.targetsize-48_altform-unplated.png": (48, 48, 48),
    "Square150x150Logo.png": (150, 150, 150),
    "Square150x150Logo.scale-200.png": (300, 300, 300),
    "LockScreenLogo.scale-200.png": (48, 48, 48),
    "Wide310x150Logo.scale-200.png": (620, 300, 256),
    "SplashScreen.scale-200.png": (1240, 600, 300),
}


class Problem(Exception):
    pass


class Image:
    """8-bit RGBA, straight (not premultiplied) alpha, rows top to bottom."""

    __slots__ = ("width", "height", "rgba")

    def __init__(self, width: int, height: int, rgba: bytes | bytearray | None = None):
        self.width, self.height = width, height
        self.rgba = bytearray(width * height * 4) if rgba is None else bytearray(rgba)
        if len(self.rgba) != width * height * 4:
            raise Problem(f"{width}x{height} image with {len(self.rgba)} bytes")

    def pixel(self, x: int, y: int) -> tuple[int, int, int, int]:
        i = (y * self.width + x) * 4
        return tuple(self.rgba[i:i + 4])

    def alpha(self) -> bytes:
        return bytes(self.rgba[3::4])

    def visible(self) -> int:
        """How many pixels are not fully clear."""
        return len(self.alpha()) - self.alpha().count(0)

    def bbox(self) -> tuple[int, int, int, int] | None:
        """(left, top, right, bottom), right and bottom exclusive, of the pixels that are not fully clear."""
        a, w = self.alpha(), self.width
        rows = [y for y in range(self.height) if a[y * w:(y + 1) * w].count(0) != w]
        if not rows:
            return None
        cols = [x for x in range(w) if any(a[y * w + x] for y in rows)]
        return cols[0], rows[0], cols[-1] + 1, rows[-1] + 1


# -- icns ---------------------------------------------------------------------------------------------
def read_icns(data: bytes) -> dict[str, bytes]:
    """The chunks of an .icns file, type -> data (the 8-byte chunk headers taken off)."""
    if data[:4] != b"icns" or len(data) < 8:
        raise Problem("not an .icns file")
    total = struct.unpack(">I", data[4:8])[0]
    if total != len(data):
        raise Problem(f".icns says {total} bytes, the file has {len(data)}")
    chunks, pos = {}, 8
    while pos < total:
        if pos + 8 > total:
            raise Problem(f".icns chunk header cut off at {pos}")
        kind, length = data[pos:pos + 4], struct.unpack(">I", data[pos + 4:pos + 8])[0]
        if length < 8 or pos + length > total:
            raise Problem(f".icns chunk {kind!r} at {pos} has length {length}")
        chunks[kind.decode("latin-1")] = data[pos + 8:pos + length]
        pos += length
    return chunks


def unpack_icns_rle(data: bytes, size: int) -> bytearray:
    """Apple's run-length scheme for the ARGB and it32 planes (PackBits with other counts): a byte below 0x80
    is followed by that many plus one bytes as they are; from 0x80 up, the next byte repeats (byte - 125)
    times. Exactly `size` bytes, else Problem."""
    out, pos = bytearray(), 0
    while len(out) < size:
        if pos >= len(data):
            raise Problem(f"ARGB data ends after {len(out)} of {size} bytes")
        n = data[pos]
        if n < 0x80:
            out += data[pos + 1:pos + 2 + n]
            if pos + 2 + n > len(data):
                raise Problem("ARGB literal run cut off")
            pos += n + 2
        else:
            if pos + 1 >= len(data):
                raise Problem("ARGB repeat run cut off")
            out += bytes([data[pos + 1]]) * (n - 125)
            pos += 2
    if len(out) != size:
        raise Problem(f"ARGB data unpacks to {len(out)} bytes, not {size}")
    return out


def decode_argb(data: bytes, side: int) -> Image:
    """An `ic04`/`ic05` chunk: b"ARGB", then the A, R, G and B planes (side x side bytes each), run-length
    packed one after another."""
    if data[:4] != b"ARGB":
        raise Problem("ARGB chunk without its b'ARGB' header")
    n = side * side
    planes = unpack_icns_rle(data[4:], 4 * n)
    img = Image(side, side)
    img.rgba[3::4] = planes[0:n]
    img.rgba[0::4] = planes[n:2 * n]
    img.rgba[1::4] = planes[2 * n:3 * n]
    img.rgba[2::4] = planes[3 * n:4 * n]
    return img


# -- PNG ----------------------------------------------------------------------------------------------
@functools.lru_cache(maxsize=None)
def _masks(nbytes: int) -> tuple[int, int]:
    h = int.from_bytes(b"\x80" * nbytes, "big")
    return h, int.from_bytes(b"\x7f" * nbytes, "big")


def _add_bytes(a: bytes, b: bytes) -> bytes:
    """(a + b) mod 256, byte by byte."""
    h, low = _masks(len(a))
    x, y = int.from_bytes(a, "big"), int.from_bytes(b, "big")
    return (((x & low) + (y & low)) ^ ((x ^ y) & h)).to_bytes(len(a), "big")


def _sub_bytes(a: bytes, b: bytes) -> bytes:
    """(a - b) mod 256, byte by byte."""
    h, low = _masks(len(a))
    x, y = int.from_bytes(a, "big"), int.from_bytes(b, "big")
    return (((x | h) - (y & low)) ^ ((x ^ y ^ h) & h)).to_bytes(len(a), "big")


_BYTE = (255).__and__


def _unfilter(kind: int, line: bytes, prev: bytes, bpp: int) -> bytes:
    if kind == 0:
        return line
    if kind == 1:                                       # Sub: a running sum in each of the bpp lanes
        row = bytearray(len(line))
        for c in range(bpp):
            row[c::bpp] = bytes(map(_BYTE, accumulate(line[c::bpp])))
        return bytes(row)
    if kind == 2:                                       # Up
        return _add_bytes(line, prev)
    row = bytearray(line)
    if kind == 3:                                       # Average
        for i in range(len(row)):
            left = row[i - bpp] if i >= bpp else 0
            row[i] = (row[i] + ((left + prev[i]) >> 1)) & 255
        return bytes(row)
    if kind == 4:                                       # Paeth
        for i in range(len(row)):
            a = row[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            p = a + b - c
            pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
            row[i] = (row[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        return bytes(row)
    raise Problem(f"PNG filter type {kind}")


def png_chunks(data: bytes) -> list[tuple[bytes, bytes]]:
    """[(type, body)] of a PNG, every CRC checked."""
    if data[:8] != PNG_SIG:
        raise Problem("not a PNG (signature)")
    out, pos = [], 8
    while pos < len(data):
        if pos + 12 > len(data):
            raise Problem("PNG chunk cut off")
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        if len(body) != length or pos + 12 + length > len(data):
            raise Problem(f"PNG chunk {kind!r} cut off")
        crc = struct.unpack(">I", data[pos + 8 + length:pos + 12 + length])[0]
        if zlib.crc32(kind + body) & 0xFFFFFFFF != crc:
            raise Problem(f"PNG chunk {kind!r}: bad CRC")
        out.append((kind, body))
        pos += 12 + length
        if kind == b"IEND":
            break
    if not out or out[0][0] != b"IHDR" or out[-1][0] != b"IEND":
        raise Problem("PNG without IHDR first and IEND last")
    return out


def png_size(data: bytes) -> tuple[int, int]:
    """(width, height) from the IHDR chunk, after the signature and that chunk's CRC are checked."""
    if data[:8] != PNG_SIG or data[12:16] != b"IHDR":
        raise Problem("not a PNG (signature or IHDR)")
    length = struct.unpack(">I", data[8:12])[0]
    body = data[16:16 + length]
    if length != 13 or zlib.crc32(b"IHDR" + body) & 0xFFFFFFFF != struct.unpack(">I", data[29:33])[0]:
        raise Problem("PNG IHDR is damaged")
    return struct.unpack(">II", body[:8])


@functools.lru_cache(maxsize=64)
def png_decode(data: bytes) -> Image:
    """Any non-interlaced PNG of bit depth 8 or 16 (grey, grey + alpha, RGB, RGBA, palette), as RGBA8."""
    chunks = png_chunks(data)
    width, height, depth, color, comp, filt, interlace = struct.unpack(">IIBBBBB", chunks[0][1])
    if comp != 0 or filt != 0:
        raise Problem("PNG with an unknown compression or filter method")
    if interlace:
        raise Problem("interlaced PNG: not supported")
    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(color)
    if channels is None or depth not in (8, 16) or (color == 3 and depth != 8):
        raise Problem(f"PNG colour type {color} at {depth} bits: not supported")
    plte = b"".join(body for kind, body in chunks if kind == b"PLTE")
    trns = b"".join(body for kind, body in chunks if kind == b"tRNS")
    raw = zlib.decompress(b"".join(body for kind, body in chunks if kind == b"IDAT"))
    bpp = channels * depth // 8
    stride = width * bpp
    if len(raw) != height * (stride + 1):
        raise Problem(f"PNG data is {len(raw)} bytes, {height * (stride + 1)} expected")
    rows, prev = [], bytes(stride)
    for y in range(height):
        start = y * (stride + 1)
        prev = _unfilter(raw[start], raw[start + 1:start + 1 + stride], prev, bpp)
        rows.append(prev)
    pix = b"".join(rows)
    if depth == 16:                                     # the high byte of each sample
        pix = pix[0::2]
    n = width * height
    img = Image(width, height)
    if color == 6:
        img.rgba[:] = pix
    elif color == 2:
        for c in range(3):
            img.rgba[c::4] = pix[c::3]
        img.rgba[3::4] = b"\xff" * n
    elif color == 4:
        for c in range(3):
            img.rgba[c::4] = pix[0::2]
        img.rgba[3::4] = pix[1::2]
    elif color == 0:
        for c in range(3):
            img.rgba[c::4] = pix
        img.rgba[3::4] = b"\xff" * n
    else:                                               # palette
        if len(plte) % 3:
            raise Problem("PNG palette is damaged")
        table = [plte[i:i + 3] + (trns[i // 3:i // 3 + 1] or b"\xff") for i in range(0, len(plte), 3)]
        if max(pix, default=0) >= len(table):
            raise Problem("PNG pixel outside its palette")
        img.rgba[:] = b"".join(table[i] for i in pix)
    return img


def _chunk(kind: bytes, body: bytes) -> bytes:
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)


def png_encode(img: Image) -> bytes:
    """RGBA8 PNG. Each row gets the filter (None, Sub or Up) that packs smallest; the same image always gives
    the same bytes."""
    stride, bpp = img.width * 4, 4
    out, prev, zero = [], bytes(stride), bytes(stride)
    for y in range(img.height):
        row = bytes(img.rgba[y * stride:(y + 1) * stride])
        if row == zero:
            out.append(b"\x00" + row)
        else:
            tries = [(0, row), (1, _sub_bytes(row, bytes(bpp) + row[:-bpp])), (2, _sub_bytes(row, prev))]
            kind, best = min(tries, key=lambda t: (len(zlib.compress(t[1], 1)), t[0]))
            out.append(bytes([kind]) + best)
        prev = row
    ihdr = struct.pack(">IIBBBBB", img.width, img.height, 8, 6, 0, 0, 0)
    return PNG_SIG + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", zlib.compress(b"".join(out), 9)) + _chunk(b"IEND", b"")


# -- resizing ------------------------------------------------------------------------------------------
def _area_weights(src: int, dst: int) -> list[list[tuple[int, float]]]:
    """For each output pixel, the input pixels it covers and how much of it each one is (they add up to 1)."""
    scale = src / dst
    out = []
    for i in range(dst):
        a, b = i * scale, (i + 1) * scale
        ws = []
        for j in range(int(a), min(src, math.ceil(b))):
            w = min(b, j + 1) - max(a, j)
            if w > 1e-9:
                ws.append((j, w / scale))
        out.append(ws)
    return out


def resize(img: Image, width: int, height: int) -> Image:
    """Smaller (or the same) by area averaging on premultiplied alpha, back to straight alpha."""
    if (width, height) == (img.width, img.height):
        return Image(width, height, img.rgba)
    if width > img.width or height > img.height:
        raise Problem(f"{img.width}x{img.height} would have to grow to {width}x{height}")
    w0, h0, src = img.width, img.height, img.rgba
    # premultiplied floats, 4 per pixel
    pre = [0.0] * (w0 * h0 * 4)
    for i in range(0, len(src), 4):
        a = src[i + 3]
        if a:
            f = a / 255.0
            pre[i], pre[i + 1], pre[i + 2], pre[i + 3] = src[i] * f, src[i + 1] * f, src[i + 2] * f, float(a)
    xs, ys = _area_weights(w0, width), _area_weights(h0, height)
    mid = [0.0] * (width * h0 * 4)                    # across
    for y in range(h0):
        base, obase = y * w0 * 4, y * width * 4
        for x, ws in enumerate(xs):
            r = g = b = a = 0.0
            for j, w in ws:
                k = base + j * 4
                r += pre[k] * w
                g += pre[k + 1] * w
                b += pre[k + 2] * w
                a += pre[k + 3] * w
            o = obase + x * 4
            mid[o], mid[o + 1], mid[o + 2], mid[o + 3] = r, g, b, a
    out = Image(width, height)
    rgba, row = out.rgba, width * 4
    for y, ws in enumerate(ys):                         # down, then back to straight alpha
        for x in range(width):
            r = g = b = a = 0.0
            for j, w in ws:
                k = j * row + x * 4
                r += mid[k] * w
                g += mid[k + 1] * w
                b += mid[k + 2] * w
                a += mid[k + 3] * w
            alpha = min(255, int(a + 0.5))
            if alpha == 0:
                continue
            o = y * row + x * 4
            f = 255.0 / a
            rgba[o] = min(255, int(r * f + 0.5))
            rgba[o + 1] = min(255, int(g * f + 0.5))
            rgba[o + 2] = min(255, int(b * f + 0.5))
            rgba[o + 3] = alpha
    return out


def centred(img: Image, width: int, height: int) -> Image:
    """`img` in the middle of a clear canvas (any odd pixel goes to the right and bottom margin)."""
    if img.width > width or img.height > height:
        raise Problem(f"{img.width}x{img.height} does not fit on {width}x{height}")
    out = Image(width, height)
    left, top = (width - img.width) // 2, (height - img.height) // 2
    for y in range(img.height):
        o = ((top + y) * width + left) * 4
        out.rgba[o:o + img.width * 4] = img.rgba[y * img.width * 4:(y + 1) * img.width * 4]
    return out


# -- the icon at each size -------------------------------------------------------------------------------
class Icon:
    """The drawings an .icns holds, by size and by layout (five bars up to 32 px, seven above)."""

    def __init__(self, data: bytes):
        self.chunks = read_icns(data)
        self.by_size: dict[int, list[str]] = {}
        for kind in SIZES:                              # the order of SIZES: ic04 before icp4, ic11 before ic05
            body = self.chunks.get(kind)
            if body is not None and (body[:8] == PNG_SIG or body[:4] == b"ARGB"):
                self.by_size.setdefault(SIZES[kind], []).append(kind)

    def problems(self) -> list[str]:
        """Each drawing this script may use decodes at its stated size."""
        out = []
        for size, kinds in sorted(self.by_size.items()):
            for kind in kinds:
                body = self.chunks[kind]
                try:
                    got = png_size(body) if body[:8] == PNG_SIG else (decode_argb(body, size).width,) * 2
                except Problem as e:
                    out.append(f"{kind}: {e}")
                    continue
                if tuple(got) != (size, size):
                    out.append(f"{kind}: {got[0]}x{got[1]}, not {size}x{size}")
        for need in (16, 32):
            if need not in self.by_size:
                out.append(f"no {need} px drawing (ic04/ic11) in the .icns")
        if not any(s in self.by_size for s in LARGE_SOURCES):
            out.append("no large drawing (64 to 512 px) in the .icns")
        return out

    def exact(self, size: int) -> Image | None:
        for kind in self.by_size.get(size, []):
            body = self.chunks[kind]
            img = png_decode(body) if body[:8] == PNG_SIG else decode_argb(body, size)
            if (img.width, img.height) == (size, size):
                return img
        return None

    def source_for(self, size: int) -> int:
        """Which drawing `size` is made from: itself, else (up to 32 px) the 32 px one, else the smallest large
        one at least twice its size, else the largest."""
        if size in self.by_size and (size <= SMALL_MAX or size in LARGE_SOURCES or size == 1024):
            return size
        if size <= SMALL_MAX:
            if 32 not in self.by_size:
                raise Problem("no 32 px drawing to make the small sizes from")
            return 32
        large = [s for s in LARGE_SOURCES if s in self.by_size] or [s for s in (1024,) if s in self.by_size]
        if not large:
            raise Problem("no large drawing in the .icns")
        return next((s for s in large if s >= 2 * size), large[-1])

    @functools.lru_cache(maxsize=None)
    def at(self, size: int) -> Image:
        src = self.source_for(size)
        img = self.exact(src)
        if img is None:
            raise Problem(f"the {src} px drawing does not decode")
        return img if src == size else resize(img, size, size)


def ico_encode(images: list[tuple[int, bytes]]) -> bytes:
    """An .ico whose entries are PNGs (Windows Vista and later read them at every size)."""
    head = struct.pack("<HHH", 0, 1, len(images))
    offset, entries, bodies = 6 + 16 * len(images), [], []
    for size, png in images:
        side = 0 if size >= 256 else size
        entries.append(struct.pack("<BBBBHHII", side, side, 0, 0, 1, 32, len(png), offset))
        bodies.append(png)
        offset += len(png)
    return head + b"".join(entries) + b"".join(bodies)


def ico_entries(data: bytes) -> list[tuple[int, int, bytes]]:
    """[(width, height, image bytes)] of an .ico, from its directory (0 there means 256)."""
    if len(data) < 6:
        raise Problem("not an .ico (too short)")
    reserved, kind, count = struct.unpack("<HHH", data[:6])
    if reserved != 0 or kind != 1 or count == 0:
        raise Problem("not an .ico (header)")
    out = []
    for i in range(count):
        e = data[6 + 16 * i:22 + 16 * i]
        if len(e) != 16:
            raise Problem(".ico directory cut off")
        w, h, _colors, _res, _planes, _bits, size, offset = struct.unpack("<BBBBHHII", e)
        body = data[offset:offset + size]
        if len(body) != size:
            raise Problem(f".ico entry {i} lies outside the file")
        out.append((w or 256, h or 256, body))
    return out


# -- making and checking --------------------------------------------------------------------------------
def build(icon: Icon) -> dict[str, bytes]:
    """File name -> bytes, for everything this script writes."""
    files = {"AppIcon.ico": ico_encode([(s, png_encode(icon.at(s))) for s in ICO_SIZES])}
    for name, (w, h, side) in PNGS.items():
        img = icon.at(side)
        files[name] = png_encode(img if (w, h) == (side, side) else centred(img, w, h))
    return files


def _plate_problems(name: str, img: Image, box: tuple[int, int, int, int]) -> list[str]:
    """The white plate is whole: a pixel inside it, left of the bars, is opaque and light."""
    left, top, right, bottom = box
    side = right - left
    x, y = left + int(side * 0.15), top + side // 2
    r, g, b, a = img.pixel(x, y)
    if a < 250 or min(r, g, b) < 200:
        return [f"{name}: the plate at ({x}, {y}) is rgba({r}, {g}, {b}, {a}), not opaque and light"]
    return []


def verify(folder: Path) -> list[str]:
    """Read back what was written, as Windows would."""
    problems = []
    ico = folder / "AppIcon.ico"
    try:
        entries = ico_entries(ico.read_bytes())
    except (OSError, Problem) as e:
        return [f"AppIcon.ico: {e}"]
    sizes = [(w, h) for w, h, _ in entries]
    if sizes != [(s, s) for s in ICO_SIZES]:
        problems.append(f"AppIcon.ico holds {sizes}, not {list(ICO_SIZES)}")
    for w, h, body in entries:
        try:
            if png_size(body) != (w, h):
                problems.append(f"AppIcon.ico {w} px: its PNG is {png_size(body)}")
            img = png_decode(body)
            if not img.visible():
                problems.append(f"AppIcon.ico {w} px: nothing visible")
            else:
                problems += _plate_problems(f"AppIcon.ico {w} px", img, (0, 0, w, h))
        except Problem as e:
            problems.append(f"AppIcon.ico {w} px: {e}")
    for name, (w, h, side) in PNGS.items():
        path = folder / name
        try:
            data = path.read_bytes()
            if data[:8] != PNG_SIG:
                problems.append(f"{name}: no PNG signature")
                continue
            if png_size(data) != (w, h):
                problems.append(f"{name}: {png_size(data)}, not {(w, h)}")
                continue
            img = png_decode(data)
        except (OSError, Problem) as e:
            problems.append(f"{name}: {e}")
            continue
        box = img.bbox()
        if box is None:
            problems.append(f"{name}: nothing visible")
            continue
        left, top = (w - side) // 2, (h - side) // 2
        frame = (left, top, left + side, top + side)
        if not (frame[0] <= box[0] and frame[1] <= box[1] and box[2] <= frame[2] and box[3] <= frame[3]):
            problems.append(f"{name}: visible pixels {box} outside the icon's square {frame}")
        if (w, h) != (side, side):
            # the drawing is symmetric left to right; up and down its shadow falls below the plate and the
            # marker rises above it, so there the square is centred and the drawing only nearly so
            margins = (box[0], w - box[2], box[1], h - box[3])
            if abs(margins[0] - margins[1]) > 1 or abs(margins[2] - margins[3]) > side * 0.05 + 1 or min(margins) <= 0:
                problems.append(f"{name}: icon not centred on a clear canvas (margins l/r/t/b {margins})")
        problems += _plate_problems(name, img, frame)
    return problems


def write(folder: Path, files: dict[str, bytes]) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    for name, data in files.items():
        fd, tmp = tempfile.mkstemp(prefix=f".{name}.", suffix=".tmp", dir=folder)
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            if os.name != "nt":
                os.chmod(tmp, 0o644)                    # mkstemp makes it 0600
            os.replace(tmp, folder / name)
        except BaseException:
            Path(tmp).unlink(missing_ok=True)
            raise


def main(argv: list[str]) -> int:
    for stream in (sys.stdout, sys.stderr):     # a Hangul path on a cp1252 console is printed, not a crash
        try:
            stream.reconfigure(errors="backslashreplace")
        except (AttributeError, ValueError):
            pass
    ap = argparse.ArgumentParser(prog="export-winui-icons.py", description=__doc__.split("\n\n")[0])
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--out", type=Path, default=OUT)
    ap.add_argument("--icns", type=Path, default=ICNS)
    args = ap.parse_args(argv)
    icon = Icon(args.icns.read_bytes())
    problems = icon.problems()
    if problems:
        for p in problems:
            print(p, file=sys.stderr)
        return 1
    files = build(icon)
    with tempfile.TemporaryDirectory(prefix="aftertake-icons-") as tmp:
        target = Path(tmp) if args.check else args.out.resolve()
        write(target, files)
        problems += verify(target)
    for p in problems:
        print(p, file=sys.stderr)
    where = "checked in a temp folder, nothing written" if args.check else f"written to {args.out.resolve()}"
    made = {s: icon.source_for(s) for s in sorted(set(ICO_SIZES) | {v[2] for v in PNGS.values()})}
    print(f"AppIcon.ico ({', '.join(map(str, ICO_SIZES))} px) + {len(PNGS)} PNGs from {args.icns.name} "
          f"({len(icon.by_size)} sizes in it), {len(problems)} problems; {where}")
    print("made from: " + ", ".join(f"{s}<-{src}" if s != src else f"{s}" for s, src in made.items()))
    print(", ".join(f"{name} {len(data):,} B" for name, data in files.items()))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
