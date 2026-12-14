#!/usr/bin/env python3
"""Make the Windows app's string resources from the Mac app's catalogue.

Reads app/Localizable.xcstrings (never writes it) and windows/i18n/extra.py (text only Windows shows), and
writes, for ko-KR, en-US, ja-JP and zh-Hans:

    windows/WinUI/Strings/<locale>/Resources.resw     what WinUI 3 loads (ResourceLoader)
    windows/WinUI/Strings/strings.manifest.json       key -> resource name and arguments

A resource is named `S_` + the first 12 hex digits of the SHA-1 of its key (the Korean sentence): the same
key gives the same name on every run and on every machine, and a name never contains a dot (WinUI reads
`Name.Property` as a property of a control).

Placeholders become .NET composite formats, numbered by argument:

    %@  %lld  %d      {0}             %.1f   {0:F1}          %%   %
    %1$@ %2$lld       {0} {1}         %+.2f  {0:+0.00;-0.00}  { }  {{ }}

so the app says `string.Format(culture, loader.GetString(name), args)`. A text without placeholders is
written as it is (`"format": false` in the manifest: show it without string.Format).

Usage: scripts/export-winui-strings.py [--check] [--out DIR]
  --check   make everything in a temp folder and report: all four languages complete, valid XML, no Hangul
            in a text that is not Korean, the same arguments in every language. Writes nothing here.

Runs on the Python a Mac or a CI runner already has (3.9+), standard library only.
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
import re
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "app" / "Localizable.xcstrings"
EXTRA = ROOT / "windows" / "i18n" / "extra.py"
OUT = ROOT / "windows" / "WinUI" / "Strings"
# catalogue language -> WinUI resource folder
LOCALES = {"ko": "ko-KR", "en": "en-US", "ja": "ja-JP", "zh-Hans": "zh-Hans"}
LANGS = ("en", "ja", "zh-Hans")
# the same placeholders scripts/apply-translations.py accepts
SPEC = re.compile(r"%(?:(\d+)\$)?([-+ #0]*)(\d*)(?:\.(\d+))?(lld|ld|d|@|lf|f)")
HANGUL = re.compile(r"[ᄀ-ᇿ㄰-㆏가-힣]")
# characters XML 1.0 cannot hold
BAD_XML = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f￾￿]")
KINDS = {"@": "string", "lld": "int", "ld": "int", "d": "int", "lf": "float", "f": "float"}


class Problem(Exception):
    pass


def resource_name(key: str) -> str:
    return "S_" + hashlib.sha1(key.encode("utf-8")).hexdigest()[:12]


def arguments(text: str) -> list[str]:
    """The kind of each argument, by position: ["string", "int"]. `%%` is a percent sign, not an argument."""
    found, n = {}, 0
    for m in SPEC.finditer(text.replace("%%", "")):
        n += 1
        found[int(m.group(1)) if m.group(1) else n] = KINDS[m.group(5)]
    if sorted(found) != list(range(1, len(found) + 1)):
        raise Problem(f"arguments are not numbered 1..n in {text!r}")
    return [found[i] for i in sorted(found)]


def _net_item(index: int, flags: str, width: str, precision: str | None, conv: str) -> str:
    kind = KINDS[conv]
    if set(flags) - set("+0") or (kind == "string" and (flags or width or precision is not None)):
        raise Problem(f"no .NET form for %{flags}{width}{'.' + precision if precision is not None else ''}{conv}")
    spec = ""
    if kind == "float":
        zeros = "0" + ("." + "0" * int(precision) if precision != "0" else "") if precision is not None else "0.000000"
        if "+" in flags:
            spec = f":+{zeros};-{zeros}"
        else:
            spec = f":F{precision if precision is not None else 6}"
    elif kind == "int":
        if precision is not None:
            raise Problem(f"a precision on an integer: %.{precision}{conv}")
        if "+" in flags:
            spec = ":+0;-0"
        elif "0" in flags and width:
            spec = f":D{int(width)}"
    align = f",{int(width)}" if width and not ("0" in flags and kind == "int") else ""
    return "{" + str(index) + align + spec + "}"


def to_net(text: str) -> str:
    """A printf-style text as a .NET composite format string."""
    out, at, n = [], 0, 0
    literal = lambda s: s.replace("{", "{{").replace("}", "}}")          # noqa: E731
    while at < len(text):
        if text.startswith("%%", at):
            out.append("%")
            at += 2
            continue
        m = SPEC.match(text, at)
        if not m:
            out.append(literal(text[at]))
            at += 1
            continue
        n += 1
        index = (int(m.group(1)) if m.group(1) else n) - 1
        out.append(_net_item(index, m.group(2), m.group(3), m.group(4), m.group(5)))
        at = m.end()
    return "".join(out)


NET_ITEM = re.compile(r"\{(\d+)(?:,-?\d+)?(?::[^{}]*)?\}")


def net_arguments(text: str) -> list[int]:
    """The argument numbers a .NET format string uses, sorted and without repeats."""
    return sorted({int(m.group(1)) for m in NET_ITEM.finditer(text.replace("{{", "").replace("}}", ""))})


def load_extra(path: Path) -> dict:
    if not path.exists():
        return {}
    spec = importlib.util.spec_from_file_location("aftertake_windows_extra", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return dict(module.T)


def collect(catalog: dict, extra: dict) -> tuple[dict, list[str]]:
    """{key: {"ko": .., "en": .., "ja": .., "zh-Hans": ..}} in the catalogue's (printf) form, and what is wrong."""
    problems, table = [], {}
    if catalog.get("sourceLanguage") != "ko":
        problems.append(f"the catalogue's source language is {catalog.get('sourceLanguage')!r}, not 'ko'")
    for key, entry in catalog["strings"].items():
        if entry.get("extractionState") == "stale":
            continue                                           # text the code no longer has
        locs = entry.get("localizations") or {}
        value = lambda lang: (locs.get(lang) or {}).get("stringUnit", {}).get("value")      # noqa: E731
        if any("variations" in (locs.get(lang) or {}) for lang in locs):
            problems.append(f"plural or device variations are not handled: {key!r}")
            continue
        row = {"ko": value("ko") if value("ko") is not None else key}
        for lang in LANGS:
            v = value(lang)
            if v is None:
                if locs and any(value(other) is not None for other in LANGS):
                    problems.append(f"no {lang} text: {key!r}")
                    continue
                v = key                                        # a symbol or a name: the same in every language
            row[lang] = v
        table[key] = row
    for key, vals in extra.items():
        if key in table:
            problems.append(f"windows/i18n/extra.py repeats a key of the catalogue: {key!r}")
            continue
        if not (isinstance(vals, (tuple, list)) and len(vals) == len(LANGS) and all(isinstance(v, str) for v in vals)):
            problems.append(f"windows/i18n/extra.py: {key!r} needs (en, ja, zh-Hans)")
            continue
        table[key] = dict(zip(("ko",) + LANGS, (key,) + tuple(vals)))
    return table, problems


def build(table: dict) -> tuple[dict, dict, list[str]]:
    """(per-locale {name: .NET text}, manifest, problems)."""
    problems: list[str] = []
    per_locale = {folder: {} for folder in LOCALES.values()}
    strings, names = {}, {}
    for key in sorted(table):
        row = table[key]
        if len(row) != len(LOCALES):
            continue                                           # already reported as incomplete
        name = resource_name(key)
        if name in names:
            problems.append(f"two keys share the name {name}: {names[name]!r} and {key!r}")
            continue
        names[name] = key
        try:
            # the key is the Swift interpolation; an explicit Korean text may put it in positional form
            want = arguments(row["ko"])
            if arguments(key) != want:
                problems.append(f"ko arguments differ from the key's for {key!r}: {want} vs {arguments(key)}")
            formatted = bool(want)
            for lang, folder in LOCALES.items():
                text = row[lang]
                if arguments(text) != want:
                    problems.append(f"{lang} arguments differ for {key!r}: {arguments(text)} vs {want}")
                if lang != "ko" and HANGUL.search(text) and text != row["ko"]:
                    problems.append(f"Hangul in the {lang} text of {key!r}: {text!r}")
                if BAD_XML.search(text):
                    problems.append(f"a character XML cannot hold in the {lang} text of {key!r}")
                net = to_net(text) if formatted else text
                if formatted and net_arguments(net) != list(range(len(want))):
                    problems.append(f"{lang} .NET arguments are not 0..{len(want) - 1} for {key!r}: {net!r}")
                per_locale[folder][name] = net
        except Problem as e:
            problems.append(f"{key!r}: {e}")
            continue
        strings[key] = {"name": name, "format": formatted, "args": want}
    manifest = {
        "schema_version": 1,
        "about": "Made by scripts/export-winui-strings.py from app/Localizable.xcstrings and windows/i18n/extra.py. "
                 "name = 'S_' + sha1(key)[:12]. format: true means string.Format with args (0-based), false means show as it is.",
        "source_language": "ko",
        "locales": LOCALES,
        "count": len(strings),
        "strings": strings,
    }
    return per_locale, manifest, problems


RESW_HEAD = """<?xml version="1.0" encoding="utf-8"?>
<!-- Made by scripts/export-winui-strings.py from app/Localizable.xcstrings. Do not edit: change the catalogue
     (through app/translations.py) or windows/i18n/extra.py and run the script again. -->
<root>
  <resheader name="resmimetype">
    <value>text/microsoft-resx</value>
  </resheader>
  <resheader name="version">
    <value>2.0</value>
  </resheader>
  <resheader name="reader">
    <value>System.Resources.ResXResourceReader, System.Windows.Forms, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b77a5c561934e089</value>
  </resheader>
  <resheader name="writer">
    <value>System.Resources.ResXResourceWriter, System.Windows.Forms, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b77a5c561934e089</value>
  </resheader>
"""


def resw(values: dict, keys: dict) -> str:
    """One Resources.resw. `keys`: name -> the Korean key, written as the comment a translator sees."""
    parts = [RESW_HEAD]
    for name in sorted(values):
        parts.append(f'  <data name="{name}" xml:space="preserve">\n'
                     f"    <value>{escape(values[name])}</value>\n"
                     f"    <comment>{escape(keys[name])}</comment>\n"
                     "  </data>\n")
    parts.append("</root>\n")
    return "".join(parts)


def write_text(path: Path, text: str) -> None:
    """UTF-8 with LF on every system (Path.write_text has no `newline` before Python 3.10)."""
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def write(out: Path, per_locale: dict, manifest: dict) -> list[Path]:
    keys = {v["name"]: k for k, v in manifest["strings"].items()}
    written = []
    for folder, values in per_locale.items():
        path = out / folder / "Resources.resw"
        path.parent.mkdir(parents=True, exist_ok=True)
        write_text(path, resw(values, keys))
        written.append(path)
    path = out / "strings.manifest.json"
    write_text(path, json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n")
    written.append(path)
    return written


def verify(out: Path, manifest: dict) -> list[str]:
    """Reads back what was written, as WinUI's build would: valid XML, the same names in every language, and
    every text's arguments the ones the manifest promises."""
    problems = []
    names = {v["name"]: (k, v) for k, v in manifest["strings"].items()}
    saved = json.loads((out / "strings.manifest.json").read_text(encoding="utf-8"))
    if saved != manifest:
        problems.append("strings.manifest.json does not read back as it was written")
    for lang, folder in LOCALES.items():
        path = out / folder / "Resources.resw"
        try:
            root = ET.parse(path).getroot()
        except ET.ParseError as e:
            problems.append(f"{folder}/Resources.resw is not valid XML: {e}")
            continue
        if root.tag != "root" or root.find("resheader[@name='resmimetype']/value").text != "text/microsoft-resx":
            problems.append(f"{folder}/Resources.resw is not a resx file")
        found = {}
        for data in root.findall("data"):
            name, value = data.get("name"), data.find("value")
            if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name or ""):
                problems.append(f"{folder}: {name!r} is not a resource name")
            if name in found:
                problems.append(f"{folder}: {name} is there twice")
            if data.get("{http://www.w3.org/XML/1998/namespace}space") != "preserve":
                problems.append(f"{folder}: {name} would lose its spaces")
            found[name] = value.text or "" if value is not None else None
        if set(found) != set(names):
            missing, more = sorted(set(names) - set(found)), sorted(set(found) - set(names))
            problems.append(f"{folder}: {len(missing)} names missing, {len(more)} not in the manifest")
        for name, text in found.items():
            if name not in names or text is None:
                continue
            key, info = names[name]
            if info["format"] and net_arguments(text) != list(range(len(info["args"]))):
                problems.append(f"{folder}: {key!r} uses arguments {net_arguments(text)}, the manifest says {len(info['args'])}")
            if lang != "ko" and HANGUL.search(text) and text != key:
                problems.append(f"{folder}: Hangul in {text!r}")
    return problems


def self_check() -> list[str]:
    """The converter on forms whose answer is known, so a change to it that breaks one is caught by --check."""
    known = [
        ("%@", "{0}"), ("%lld절", "{0}절"), ("%@에만: %@", "{0}에만: {1}"), ("%2$@ of %1$@", "{1} of {0}"),
        ("%.1f dB", "{0:F1} dB"), ("%.0f%%", "{0:F0}%"), ("%+.2f초", "{0:+0.00;-0.00}초"), ("%+.0f", "{0:+0;-0}"),
        ("%f", "{0:F6}"), ("%d / %ld", "{0} / {1}"), ("%02d:%02d", "{0:D2}:{1:D2}"), ("%+d", "{0:+0;-0}"),
        ("{%@}", "{{{0}}}"), ("100%% %@", "100% {0}"), ("%1$@ %1$@", "{0} {0}"), ("%5.1f", "{0,5:F1}"),
    ]
    problems = [f"converter: {src!r} gives {to_net(src)!r}, not {want!r}" for src, want in known if to_net(src) != want]
    if arguments("%2$lld개 중 %1$@") != ["string", "int"] or net_arguments("{{0}} {1:F1} {0}") != [0, 1]:
        problems.append("converter: arguments are read wrongly")
    for bad in ("%#x", "%-5@", "%.2d", "%3$@ %1$@"):
        try:
            arguments(bad), to_net(bad)
        except Problem:
            continue
        if SPEC.search(bad):
            problems.append(f"converter: {bad!r} should be refused")
    return problems


def main(argv: list[str]) -> int:
    check = "--check" in argv
    out = OUT
    if "--out" in argv:
        out = Path(argv[argv.index("--out") + 1]).resolve()
    catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
    table, problems = collect(catalog, load_extra(EXTRA))
    per_locale, manifest, more = build(table)
    problems += more + self_check()
    with tempfile.TemporaryDirectory(prefix="aftertake-resw-") as tmp:
        target = Path(tmp) if check else out
        written = write(target, per_locale, manifest)
        problems += verify(target, manifest)
        sizes = ", ".join(f"{p.parent.name if p.suffix == '.resw' else p.name} {p.stat().st_size:,} B" for p in written)
    for p in problems:
        print(p, file=sys.stderr)
    formatted = sum(1 for v in manifest["strings"].values() if v["format"])
    where = "checked in a temp folder, nothing written" if check else f"written to {out}"
    print(f"{manifest['count']} strings x {len(LOCALES)} languages ({formatted} with arguments), {len(problems)} problems; {where}")
    print(sizes)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
