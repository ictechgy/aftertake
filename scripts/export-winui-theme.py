#!/usr/bin/env python3
"""Make the Windows app's colours from the Mac app's.

Reads app/Sources/AfterTake/UI/Theme.swift (never writes it): every colour token there has a light and a
dark value,

    static let canvas = dyn(0xFFFFFF, 0x1C1C1E)                    light, dark
    static let selection = dyn(0x1C1C1E, 0xF2F2F7, alpha: 0.08)    one alpha for both
    static let hud = dyn(0x1C1C1E, 0.95, 0x3A3A3C, 0.97)           an alpha each
    static let bg = canvas                                         another name for a token

and writes windows/WinUI/Themes/ThemeResources.xaml: a WinUI 3 ResourceDictionary whose ThemeDictionaries
`Light` and `Dark` hold, for each token, a Color and a SolidColorBrush

    <Color x:Key="AfterTakeCanvasColor">#FFFFFFFF</Color>
    <SolidColorBrush x:Key="AfterTakeCanvasBrush" Color="#FFFFFFFF" />

to be used as `{ThemeResource AfterTakeCanvasBrush}`. The corner radii (`Theme.Radius`) are written once,
outside the theme dictionaries, as CornerRadius and as plain numbers.

Usage: scripts/export-winui-theme.py [--check] [--out FILE]
  --check   parse and make the XAML in a temp folder and report: every token of Theme.swift read, both
            themes complete, valid XML. Writes nothing here.

Runs on Python 3.9+, standard library only.
"""
from __future__ import annotations

import re
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
THEME = ROOT / "app" / "Sources" / "AfterTake" / "UI" / "Theme.swift"
IOS_THEME = ROOT / "ios" / "Sources" / "AfterTakeiOS" / "UI" / "StudioTheme.swift"
WINUI_DIR = ROOT / "windows" / "WinUI"
OUT = WINUI_DIR / "Themes" / "ThemeResources.xaml"
PREFIX = "AfterTake"
XAML = "http://schemas.microsoft.com/winfx/2006/xaml/presentation"
X = "http://schemas.microsoft.com/winfx/2006/xaml"

# 0bde36c baseline: existing exported names must never vanish silently.
BASELINE_COLOR_TOKENS = {
    "canvas", "surface", "elevated", "elevatedLow", "well", "rail", "hairline", "glowEdge", "clear", "edge",
    "shadow", "wellShade", "hud", "hudInk", "lane", "panel", "line2", "button", "selected", "soft",
    "bg", "line", "segOn", "groove", "ink", "primaryInk", "sub", "faint", "wave", "waveNow",
    "groupLine", "textButton", "waveFill", "waveEdge", "candidate", "fixed", "heardWave", "heardFill",
    "heardEdge", "heardInk", "heardText", "dim", "dimFill", "dimEdge", "markTone", "markInk",
    "markSoft", "diff", "cycle", "cycleInk", "loop", "selection", "playhead", "lyricInk", "lyricBar",
    "lyricNow", "specLabel", "accent", "accentText", "keyWhite", "keyBlack", "keyInk", "caution",
}
BASELINE_RADII = {"card", "tile", "control", "cell"}
CONSUMER_KEY = re.compile(r"\bAfterTake[A-Z][A-Za-z0-9]*(?:Brush|Color)\b")
IOS_LET = re.compile(r"^        static let (\w+)\s*=\s*(.+?)\s*(?://.*)?$")

HEX = r"0x([0-9A-Fa-f]{6})"
NUM = r"([0-9]*\.?[0-9]+)"
LET = re.compile(r"^    static let (\w+)(?::\s*\w+)?\s*=\s*(.+?)\s*(?://.*)?$")
FORMS = [
    (re.compile(rf"^dyn\({HEX},\s*{HEX}\)$"), lambda m: (m[1], 1.0, m[2], 1.0)),
    (re.compile(rf"^dyn\({HEX},\s*{HEX},\s*alpha:\s*{NUM}\)$"), lambda m: (m[1], float(m[3]), m[2], float(m[3]))),
    (re.compile(rf"^dyn\({HEX},\s*{NUM},\s*{HEX},\s*{NUM}\)$"), lambda m: (m[1], float(m[2]), m[3], float(m[4]))),
]
RADIUS = re.compile(r"^        static let (\w+): CGFloat = ([0-9]*\.?[0-9]+)\b")


def theme_body(source: str) -> list[str]:
    """The lines inside `enum Theme { ... }`."""
    lines = source.splitlines()
    start = next((i for i, line in enumerate(lines) if re.match(r"^enum Theme\s*\{", line)), None)
    if start is None:
        raise SystemExit("no `enum Theme {` in Theme.swift")
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("}")), None)
    if end is None:
        raise SystemExit("`enum Theme` does not end")
    return lines[start + 1:end]


def parse(source: str) -> tuple[list, dict, list[str]]:
    """([(name, light_hex, light_alpha, dark_hex, dark_alpha)] in file order, {radius: value}, problems)."""
    tokens, by_name, radii, problems = [], {}, {}, []
    in_radius = False
    for line in theme_body(source):
        if re.match(r"^    enum Radius\s*\{", line):
            in_radius = True
            continue
        if in_radius:
            m = RADIUS.match(line)
            if m:
                radii[m[1]] = float(m[2])
            elif line.startswith("    }"):
                in_radius = False
            continue
        m = LET.match(line)
        if not m:
            if re.match(r"^    (private |fileprivate )?static (let|var) ", line):
                problems.append(f"a token this script cannot read: {line.strip()}")
            continue
        name, value = m[1], m[2]
        parsed = next((make(fm) for form, make in FORMS for fm in [form.match(value)] if fm), None)
        if parsed is None and re.fullmatch(r"\w+", value):
            if value in by_name:
                parsed = by_name[value]                        # another name for a token above it
            else:
                problems.append(f"{name} = {value}: no token named {value} above it")
                continue
        if parsed is None:
            problems.append(f"a token this script cannot read: {line.strip()}")
            continue
        if name in by_name:
            problems.append(f"{name} is defined twice")
            continue
        by_name[name] = parsed
        tokens.append((name,) + parsed)
    return tokens, radii, problems


def argb(hex6: str, alpha: float) -> str:
    return "#{:02X}{}".format(max(0, min(255, round(alpha * 255))), hex6.upper())


def pascal(name: str) -> str:
    return name[0].upper() + name[1:]


def number(v: float) -> str:
    return str(int(v)) if v == int(v) else repr(v)


def xaml(tokens: list, radii: dict) -> str:
    out = ['<?xml version="1.0" encoding="utf-8"?>',
           "<!-- Made by scripts/export-winui-theme.py from app/Sources/AfterTake/UI/Theme.swift. Do not edit: change",
           "     Theme.swift and run the script again. Use the brushes as {ThemeResource AfterTakeCanvasBrush}. -->",
           f'<ResourceDictionary xmlns="{XAML}"', f'                    xmlns:x="{X}">', "  <ResourceDictionary.ThemeDictionaries>"]
    for theme, pick in (("Light", lambda t: argb(t[1], t[2])), ("Dark", lambda t: argb(t[3], t[4]))):
        out.append(f'    <ResourceDictionary x:Key="{theme}">')
        for token in tokens:
            key = PREFIX + pascal(token[0])
            out.append(f'      <Color x:Key="{key}Color">{pick(token)}</Color>')
            out.append(f'      <SolidColorBrush x:Key="{key}Brush" Color="{pick(token)}" />')
        out.append("    </ResourceDictionary>")
    out.append("  </ResourceDictionary.ThemeDictionaries>")
    for name, value in radii.items():
        key = f"{PREFIX}Radius{pascal(name)}"
        out.append(f'  <CornerRadius x:Key="{key}">{number(value)}</CornerRadius>')
        out.append(f'  <x:Double x:Key="{key}Value">{number(value)}</x:Double>')
    out.append("</ResourceDictionary>")
    return "\n".join(out) + "\n"


def verify(path: Path, tokens: list, radii: dict) -> list[str]:
    """Reads the XAML back as a build would: valid XML, both themes there with the same keys, every colour a
    #AARRGGBB, every brush pointing at a colour of its own dictionary."""
    problems = []
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as e:
        return [f"{path.name} is not valid XML: {e}"]
    if root.tag != f"{{{XAML}}}ResourceDictionary":
        problems.append(f"the root is {root.tag}, not a ResourceDictionary")
    key = f"{{{X}}}Key"
    themes = {d.get(key): d for d in root.findall(f"{{{XAML}}}ResourceDictionary.ThemeDictionaries/{{{XAML}}}ResourceDictionary")}
    if sorted(themes) != ["Dark", "Light"]:
        problems.append(f"theme dictionaries: {sorted(themes)}, not Light and Dark")
    want = {f"{PREFIX}{pascal(t[0])}{kind}" for t in tokens for kind in ("Color", "Brush")}
    seen = {}
    for theme, d in themes.items():
        keys = [child.get(key) for child in d]
        if len(keys) != len(set(keys)):
            problems.append(f"{theme}: a key is there twice")
        if set(keys) != want:
            problems.append(f"{theme}: {len(want - set(keys))} keys missing, {len(set(keys) - want)} unexpected")
        colours = {c.get(key): c.text for c in d.findall(f"{{{XAML}}}Color")}
        for name, value in colours.items():
            if not re.fullmatch(r"#[0-9A-F]{8}", value or ""):
                problems.append(f"{theme}: {name} is {value!r}, not #AARRGGBB")
        for brush in d.findall(f"{{{XAML}}}SolidColorBrush"):
            brush_key = brush.get(key) or ""
            color_key = brush_key[:-5] + "Color" if brush_key.endswith("Brush") else ""
            if color_key not in colours or brush.get("Color") != colours[color_key]:
                problems.append(f"{theme}: {brush_key} does not match its own colour")
        seen[theme] = colours
    for token in tokens:
        name = f"{PREFIX}{pascal(token[0])}Color"
        if seen.get("Light", {}).get(name) != argb(token[1], token[2]) or seen.get("Dark", {}).get(name) != argb(token[3], token[4]):
            problems.append(f"{name} was not written as parsed")
    radius_keys = {el.get(key) for el in root.findall(f"{{{XAML}}}CornerRadius")}
    if radius_keys != {f"{PREFIX}Radius{pascal(n)}" for n in radii}:
        problems.append("the corner radii were not all written")
    return problems


def check_baseline(tokens: list, radii: dict) -> list[str]:
    problems = []
    names = {t[0] for t in tokens}
    missing_colors = sorted(BASELINE_COLOR_TOKENS - names)
    if missing_colors:
        problems.append(f"Theme.swift dropped baseline color tokens: {', '.join(missing_colors)}")
    missing_radii = sorted(BASELINE_RADII - set(radii))
    if missing_radii:
        problems.append(f"Theme.swift dropped baseline radii: {', '.join(missing_radii)}")
    return problems


def check_winui_consumers(tokens: list) -> list[str]:
    want = {f"{PREFIX}{pascal(t[0])}{kind}" for t in tokens for kind in ("Color", "Brush")}
    problems = []
    if not WINUI_DIR.exists():
        return problems
    for path in sorted(WINUI_DIR.rglob("*")):
        if path.suffix not in (".cs", ".xaml") or path == OUT:
            continue
        if any(part in ("bin", "obj") for part in path.parts):
            continue
        for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            for key in CONSUMER_KEY.findall(line):
                if key not in want:
                    problems.append(f"{path.relative_to(ROOT)}:{lineno}: unknown theme key {key}")
            if path.suffix == ".cs" and "AfterTakeGlowEdgeBrush" in line and "Background" in line:
                problems.append(f"{path.relative_to(ROOT)}:{lineno}: AfterTakeGlowEdgeBrush used as Background (use AfterTakeClearBrush)")
    return problems


def check_clear_token(tokens: list) -> list[str]:
    by_name = {t[0]: t for t in tokens}
    clear = by_name.get("clear")
    if clear is None:
        return ["Theme.swift is missing `clear` token"]
    if clear[2] != 0.0 or clear[4] != 0.0:
        return [f"Theme.clear must have 0 alpha in both themes (got light={clear[2]}, dark={clear[4]})"]
    return []


def check_ios_parity(tokens: list) -> list[str]:
    problems = []
    if not IOS_THEME.exists():
        return problems
    mac_by_name = {t[0]: t[1:] for t in tokens}
    lines = IOS_THEME.read_text(encoding="utf-8").splitlines()
    start = next((i for i, line in enumerate(lines) if re.match(r"^    enum UI\s*\{", line)), None)
    if start is None:
        return ["no `enum UI {` in StudioTheme.swift"]
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("    }")), None)
    if end is None:
        return ["`enum UI` does not end in StudioTheme.swift"]
    for line in lines[start + 1:end]:
        m = IOS_LET.match(line)
        if not m:
            continue
        name, value = m[1], m[2]
        parsed = next((make(fm) for form, make in FORMS for fm in [form.match(value)] if fm), None)
        if parsed is None:
            problems.append(f"StudioTheme.UI.{name}: cannot parse {value!r}")
            continue
        if name not in mac_by_name:
            problems.append(f"StudioTheme.UI.{name} has no matching token in Theme.swift")
            continue
        if parsed != mac_by_name[name]:
            problems.append(f"StudioTheme.UI.{name} {parsed} != Theme.{name} {mac_by_name[name]}")
    return problems


def main(argv: list[str]) -> int:
    check = "--check" in argv
    out = OUT
    if "--out" in argv:
        out = Path(argv[argv.index("--out") + 1]).resolve()
    source = THEME.read_text(encoding="utf-8")
    tokens, radii, problems = parse(source)
    problems += check_baseline(tokens, radii) + check_clear_token(tokens) + check_winui_consumers(tokens) + check_ios_parity(tokens)
    # every `dyn(` in the file is a token that was read (none hides in a form this script does not know)
    calls = len(re.findall(r"=\s*dyn\(", source))
    direct = sum(1 for line in theme_body(source) if re.match(r"^    static let \w+\s*=\s*dyn\(", line))
    read = sum(1 for line in theme_body(source) if (m := LET.match(line)) and m[2].startswith("dyn("))
    if not (calls == direct == read) or not tokens:
        problems.append(f"Theme.swift has {calls} dyn(...) colours, {direct} of them tokens of Theme, {read} read")
    if not radii:
        problems.append("no corner radii (Theme.Radius) were read")
    with tempfile.TemporaryDirectory(prefix="aftertake-theme-") as tmp:
        target = Path(tmp) / out.name if check else out
        target.parent.mkdir(parents=True, exist_ok=True)
        with open(target, "w", encoding="utf-8", newline="\n") as f:
            f.write(xaml(tokens, radii))
        problems += verify(target, tokens, radii)
        size = target.stat().st_size
    for p in problems:
        print(p, file=sys.stderr)
    aliases = len(tokens) - read
    translucent = sum(1 for t in tokens if t[2] != 1.0 or t[4] != 1.0)
    where = "checked in a temp folder, nothing written" if check else f"written to {out}"
    print(f"{len(tokens)} colour tokens ({aliases} of them other names, {translucent} translucent) x Light and Dark, "
          f"{len(radii)} radii, {len(problems)} problems; {where}")
    print(f"{out.name} {size:,} B")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
