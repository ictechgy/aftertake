#!/usr/bin/env python3
"""Find the WinUI mistakes that compile, pass the core's tests and fail only in a real window.

Each rule is a bug that reached the Windows app once (fixed in 37d031a and f27bedb):

  W01  `{StaticResource AfterTake…Color}` inside ThemeDictionaries. It is looked up once, in whichever theme is on
       at load, so the brush keeps the other theme's colour after a switch. Write the colour itself.
       Checked in every .xaml here and in the ThemeResources.xaml scripts/export-winui-theme.py makes.
  W02  a key of one element's Resources written twice (also through the factory that made the element), or one
       brush given to two keys at once. WinUI throws 0x800F1000 on the second write. `TryAdd` does not throw: it
       leaves the first value and drops the second, so what the line asks for never shows.
       A write is `x.Resources["K"] = …`, `x.Resources.Add("K", …)` or `.TryAdd`, also with named arguments
       (`Add(key: "K", value: …)`, in either order), and the same through a name given to the dictionary in one step
       (`var r = x.Resources;`).
  W03  a `readonly` field that holds a UI element. The views here are rebuilt, and an element that still has its old
       parent cannot be put in the new one (0x800F1000). Make it anew in the build method. Fields that live as long
       as the window and are placed once are listed in PLACED_ONCE, with the reason.
  W04  `Hide()` reached synchronously from the dialog's own Closing event. The event still cancels that close, so the
       first click does nothing. Let the close go through (return before `Cancel = true`), or hide after an await.

The C# is read as text, not compiled: strings and comments are blanked, then methods and statements are split. A rule
that does not fit new code can be told so where it is wrong, on the line itself: `// xaml-safety: W02 <why>`.

Usage: scripts/lint-winui-xaml-safety.py [--check] [--root DIR]
  --check     what CI runs. The answer is the same without it: exit 1 when something is found.
  --root DIR  a checkout other than this one.

Runs on Python 3.9+, standard library only.
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import NamedTuple, Optional

ROOT = Path(__file__).resolve().parent.parent
WINUI = "windows/WinUI"

# W03: elements made with the window and placed once, in its constructor. (file, field): why it is safe.
PLACED_ONCE = {
    ("MainWindow.cs", "_root"): "the window's content for its whole life",
    ("MainWindow.cs", "_contentHost"): "placed in _root once; the views are swapped inside it",
    ("MainWindow.cs", "_updateBadgeHost"): "placed in _root once",
    ("Views/Notices.cs", "_notices"): "placed in _root once",
    ("Input/Shortcuts.cs", "_root"): "a reference to the window's root, never placed",
}

# The WinUI types this app makes. Types that derive from one of them here are found in the source.
ELEMENTS = {
    "UIElement", "FrameworkElement", "Control", "ContentControl", "UserControl", "Page", "Panel", "Grid", "StackPanel", "Canvas",
    "RelativePanel", "Border", "Button", "ToggleButton", "RepeatButton", "HyperlinkButton", "DropDownButton", "SplitButton",
    "AppBarButton", "CheckBox", "RadioButton", "RadioButtons", "ToggleSwitch", "ComboBox", "ListView", "GridView", "ListViewItem",
    "ItemsControl", "ItemsRepeater", "Slider", "TextBlock", "RichTextBlock", "TextBox", "PasswordBox", "AutoSuggestBox", "NumberBox",
    "ProgressBar", "ProgressRing", "ScrollViewer", "ScrollView", "Image", "FontIcon", "SymbolIcon", "ImageIcon", "PathIcon", "IconElement",
    "InfoBar", "InfoBadge", "TeachingTip", "ContentDialog", "Expander", "TabView", "TabViewItem", "NavigationView", "Viewbox", "Frame",
    "Rectangle", "Ellipse", "Line", "Path", "Polyline", "Polygon", "Shape", "CanvasControl", "CanvasAnimatedControl",
    "CanvasVirtualControl", "SwapChainPanel", "ToolTip", "Popup",
}
WAIVER = re.compile(r"//\s*xaml-safety:\s*(W0[1-4])\s+\S")


class Finding(NamedTuple):
    rule: str
    path: str
    line: int
    message: str

    def __str__(self) -> str:
        return f"{self.path}:{self.line}: {self.rule} {self.message}"


# -- reading C# as text -------------------------------------------------------------------------------------------

def blanked(text: str) -> str:
    """The code with comments removed and the inside of strings replaced, every character at its old place. The keys
    of `Resources["…"]` are read from the original text at the same offsets."""
    out = list(text)
    i, n = 0, len(text)

    def blank(a: int, b: int) -> None:
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        c = text[i]
        if text.startswith("//", i):
            end = text.find("\n", i)
            end = n if end < 0 else end
            blank(i, end)
            i = end
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            end = n if end < 0 else end + 2
            blank(i, end)
            i = end
        elif c == "'":
            end = i + 1
            while end < n and text[end] != "'" and text[end] != "\n":
                end += 2 if text[end] == "\\" else 1
            blank(i + 1, end)
            i = end + 1
        elif c == '"':
            quotes = len(text[i:]) - len(text[i:].lstrip('"'))
            before = text[max(0, i - 3):i]
            if quotes >= 3:                                          # """raw"""
                end = text.find('"' * quotes, i + quotes)
                end = n if end < 0 else end
                blank(i + quotes, end)
                i = end + quotes
            elif "@" in re.search(r"[$@]*$", before).group():         # @"verbatim", "" is a quote
                end = i + 1
                while end < n and (text[end] != '"' or text.startswith('""', end)):
                    end += 2 if text.startswith('""', end) else 1
                blank(i + 1, end)
                i = end + 1
            else:                                                     # "text" and $"text {code}"
                holes = "$" in re.search(r"[$@]*$", before).group()
                end, depth = i + 1, 0
                while end < n and text[end] != "\n":
                    if text[end] == "\\" and depth == 0:
                        end += 2
                        continue
                    if holes and text[end] == "{" and not text.startswith("{{", end):
                        depth += 1
                    elif holes and text[end] == "{" and depth == 0:
                        end += 1
                    elif holes and text[end] == "}" and depth > 0:
                        depth -= 1
                    elif text[end] == '"':
                        if depth == 0:
                            break
                        end = text.find('"', end + 1)                 # a string inside a hole
                        if end < 0:
                            end = n
                            break
                    end += 1
                blank(i + 1, end)
                i = end + 1
        else:
            i += 1
    return "".join(out)


PAIRS = {"(": ")", "[": "]", "{": "}"}


def closing(code: str, at: int) -> int:
    """The place of the bracket that closes the one at `at`."""
    stack = []
    for i in range(at, len(code)):
        c = code[i]
        if c in PAIRS:
            stack.append(PAIRS[c])
        elif stack and c == stack[-1]:
            stack.pop()
            if not stack:
                return i
    return len(code) - 1


class Method(NamedTuple):
    name: str
    start: int            # of the body
    end: int
    signature: int


HEAD = re.compile(r"\b([A-Za-z_]\w*)\s*(?:<[\w, ]+>)?\s*\(")
NOT_METHODS = {"if", "for", "foreach", "while", "switch", "catch", "using", "lock", "return", "nameof", "typeof", "new", "when", "fixed",
               "await", "throw", "is", "and", "or", "not", "base", "this", "default", "sizeof", "checked", "unchecked", "in", "out"}


def methods(code: str) -> list[Method]:
    """Methods, constructors and local functions with a body: `Type Name(…) {…}` and `Type Name(…) => …;`."""
    out = []
    for m in HEAD.finditer(code):
        name = m.group(1)
        if name in NOT_METHODS:
            continue
        before = code[:m.start()].rstrip()
        if not before or not (before[-1].isalnum() or before[-1] in "_>]?*)"):          # a call follows `.`, `=`, `(`, `;` …
            continue
        word = re.search(r"([A-Za-z_]\w*)$", before)
        if word and word.group(1) in {"return", "await", "new", "throw", "else", "case", "in", "is", "and", "or", "not", "when", "do", "yield"}:
            continue
        close = closing(code, m.end() - 1)
        rest = code[close + 1:]
        tail = re.match(r"\s*(?::\s*(?:base|this)\s*\()?", rest)
        at = close + 1 + tail.end()
        if ":" in tail.group():
            at = closing(code, at - 1) + 1
        where = re.match(r"\s*(?:where\s+[^{=;]+)?", code[at:])
        at += where.end()
        if code.startswith("{", at):
            out.append(Method(name, at, closing(code, at), m.start()))
        elif code.startswith("=>", at):
            end, depth = at + 2, 0
            while end < len(code) and not (code[end] == ";" and depth == 0):
                depth += (code[end] in "([{") - (code[end] in ")]}")
                end += 1
            out.append(Method(name, at + 2, end, m.start()))
    return out


class Statement(NamedTuple):
    kind: str             # simple, block, if, loop, try
    start: int
    end: int
    condition: tuple      # (start, end) of an if's condition
    bodies: tuple         # the statements inside, one tuple per branch


def skip(code: str, i: int, end: int) -> int:
    while i < end and code[i].isspace():
        i += 1
    return i


def statement(code: str, i: int, end: int) -> Statement:
    i = skip(code, i, end)
    if code.startswith("{", i):
        close = min(closing(code, i), end)
        return Statement("block", i, close + 1, (), (tuple(statements(code, i + 1, close)),))
    word = re.match(r"(if|while|for|foreach|using|lock|switch|try|else|catch|finally|do)\b", code[i:end])
    kind = word.group(1) if word else ""
    if kind == "if":
        a = code.index("(", i)
        b = closing(code, a)
        yes = statement(code, b + 1, end)
        bodies, stop = [(yes,)], yes.end
        after = skip(code, stop, end)
        if re.match(r"else\b", code[after:end]):
            no = statement(code, after + 4, end)
            bodies.append((no,))
            stop = no.end
        return Statement("if", i, stop, (a + 1, b), tuple(bodies))
    if kind in {"while", "for", "foreach", "using", "lock", "switch"}:
        a = code.find("(", i, end)
        head = code[i:a] if a >= 0 else ""
        if a >= 0 and head.strip() == kind:
            inner = statement(code, closing(code, a) + 1, end)
            return Statement("loop", i, inner.end, (), ((inner,),))
    if kind in {"try", "do", "finally"} or kind == "catch":
        at = i + len(kind)
        if kind == "catch":
            brace = code.index("{", at)
            at = brace
        inner = statement(code, at, end)
        bodies, stop = [(inner,)], inner.end
        after = skip(code, stop, end)
        if kind in {"try", "catch"} and re.match(r"(catch|finally)\b", code[after:end]):
            more = statement(code, after, end)
            bodies.append((more,))
            stop = more.end
        return Statement("try", i, stop, (), tuple(bodies))
    j, depth = i, 0
    while j < end:
        c = code[j]
        if c == ";" and depth == 0:
            j += 1
            break
        if c in PAIRS:
            j = closing(code, j)
        j += 1
    return Statement("simple", i, max(j, i + 1), (), ())


def statements(code: str, start: int, end: int) -> list[Statement]:
    out, i = [], skip(code, start, end)
    while i < end:
        s = statement(code, i, end)
        out.append(s)
        i = skip(code, max(s.end, i + 1), end)
    return out


def split_top(text: str, operator: str) -> list[str]:
    parts, depth, last, i = [], 0, 0, 0
    while i < len(text):
        c = text[i]
        depth += (c in "([{") - (c in ")]}")
        if depth == 0 and text.startswith(operator, i):
            parts.append(text[last:i])
            i += len(operator)
            last = i
            continue
        i += 1
    return parts + [text[last:]]


# -- the rules ----------------------------------------------------------------------------------------------------

class Source(NamedTuple):
    path: str             # inside windows/WinUI
    text: str
    code: str

    def line(self, at: int) -> int:
        return self.text.count("\n", 0, at) + 1

    def waived(self, rule: str, at: int) -> bool:
        a = self.text.rfind("\n", 0, at) + 1
        b = self.text.find("\n", at)
        m = WAIVER.search(self.text[a:len(self.text) if b < 0 else b])
        return bool(m and m.group(1) == rule)


STATIC_COLOR = re.compile(r"\{\s*StaticResource\s+(?:ResourceKey\s*=\s*)?(AfterTake\w*Color)\s*\}")


def w01(path: str, xaml: str) -> list[Finding]:
    out = []
    try:
        tree = ET.fromstring(xaml)
    except ET.ParseError as e:
        return [Finding("W01", path, e.position[0], f"not readable as XML: {e}")]
    places: dict[str, list[int]] = {}                                 # ElementTree keeps no line numbers
    for m in re.finditer(r"StaticResource[^>}]*?\b(AfterTake\w*Color)\b", xaml):
        places.setdefault(m.group(1), []).append(xaml.count("\n", 0, m.start()) + 1)
    for holder in tree.iter():
        if not holder.tag.endswith("ThemeDictionaries"):
            continue
        for el in holder.iter():
            keys = [m.group(1) for v in list(el.attrib.values()) + [el.text or ""] for m in STATIC_COLOR.finditer(v)]
            if el.tag.rpartition("}")[2] == "StaticResource" and re.fullmatch(r"AfterTake\w*Color", el.get("ResourceKey", "")):
                keys.append(el.get("ResourceKey"))
            for key in keys:
                lines = places.get(key) or [1]
                out.append(Finding("W01", path, lines.pop(0) if len(lines) > 1 else lines[0],
                                   f"{key} is a StaticResource inside ThemeDictionaries: it keeps one theme's colour after a "
                                   "switch. Write the colour itself."))
    return out


# x.Resources[ … or r[ …, and x.Resources.Add( … or r.TryAdd( …: whose dictionary, and which kind of write
WRITE = re.compile(r"(?<![\w.])(?:this\s*\.\s*)?([A-Za-z_]\w*)\s*(\[|\.\s*(Add|TryAdd)\s*\()"
                   r"|\b([A-Za-z_]\w*)\s*\.\s*Resources\s*(\[|\.\s*(Add|TryAdd)\s*\()")
STRING, KEY = re.compile(r'\s*"'), re.compile(r'\s*key\s*:\s*"')
# var r = x.Resources;  (or any other value: then r is that no longer)
NAMED = re.compile(r"(?<![\w.])([A-Za-z_]\w*)\s*=(?![=>])\s*(?:(?:this\s*\.\s*)?([A-Za-z_]\w*)\s*\.\s*Resources\s*;)?")
MADE_BY = re.compile(r"\b(?:var|[A-Z]\w*)\s+([A-Za-z_]\w*)\s*=\s*(?:\w+\s*\.\s*)?([A-Z]\w*)\s*\(")


def w02(source: Source) -> list[Finding]:
    text, code = source.text, source.code
    found = methods(code)
    inside = {m: [o for o in found if m.start < o.signature and o.end <= m.end] for m in found}

    def literal(opens: re.Pattern, at: int, end: int) -> Optional[str]:
        m = opens.match(code, at, end)
        return text[m.end():text.index(chr(34), m.end())] if m else None

    def writes(m: Method) -> list[tuple]:
        """(variable, key, place, shared, call) of every write in the method itself, not in the functions it contains.
        `call` is "", "Add" or "TryAdd"."""
        def here(at: int) -> bool:
            return not any(o.start <= at <= o.end for o in inside[m])
        named = [(n.start(), n.group(1), n.group(2)) for n in NAMED.finditer(code, m.start, m.end + 1) if here(n.start())]

        def element(w: re.Match) -> Optional[str]:
            """Whose Resources: the name before `.Resources`, or the one a dictionary's own name was last taken from."""
            if w.group(4):
                return w.group(4)
            return next((of for at, name, of in reversed(named) if at < w.start() and name == w.group(1)), None)

        out = []
        for w in WRITE.finditer(code, m.start, m.end + 1):
            variable, call = element(w), w.group(3) or w.group(6) or ""
            if variable is None or not here(w.start()):
                continue
            opens = w.end() - 1
            closes = closing(code, opens)
            if call:
                at, key = w.end(), None
                for number, argument in enumerate(split_top(code[w.end():closes], ",")):
                    if key is None:
                        key = literal(KEY, at, closes) or (literal(STRING, at, closes) if number == 0 else None)
                    at += len(argument) + 1
                shared = False
            else:
                key = literal(STRING, w.end(), closes)
                rest = re.compile(r"\]\s*=(?![=>])\s*").match(code, closes)
                if not rest:
                    continue                                          # read, not written
                after = WRITE.match(code, rest.end())
                shared = after is not None and after.group(0).endswith("[") and element(after) is not None
            if key is not None:
                out.append((variable, key, w.start(), shared, call))
        return out

    own = {m: writes(m) for m in found}
    made = {m: {v.group(1): v.group(2) for v in MADE_BY.finditer(code, m.start, m.end + 1)} for m in found}
    by_name: dict[str, set[str]] = {}
    for _ in range(len(found) + 1):                                   # a factory may start from another factory
        before = {k: set(v) for k, v in by_name.items()}
        for m in found:
            keys = by_name.setdefault(m.name, set())
            body = code[m.start:m.end + 1]
            for returned in re.findall(r"\breturn\s+([A-Za-z_]\w*)\s*;", body):
                keys |= {key for variable, key, *_ in own[m] if variable == returned}
                keys |= by_name.get(made[m].get(returned, ""), set())
            call = re.match(r"\s*(?:\w+\s*\.\s*)?([A-Z]\w*)\s*\(", body)          # => OtherFactory(…)
            if call and not body.startswith("{"):
                keys |= by_name.get(call.group(1), set())
        if by_name == before:
            break

    out = []
    for m in found:
        seen: dict[tuple, int] = {}
        for variable, key, at, shared, call in own[m]:
            # A new element of the same name starts over.
            made_at = max((v.start() for v in re.finditer(r"\b(?:var|[A-Z]\w*)\s+" + variable + r"\s*=", code[m.start:at])), default=-1)
            before = seen.get((variable, key))
            if source.waived("W02", at):
                continue
            where = f'{variable}.Resources["{key}"]'
            if before is not None and before > m.start + made_at:
                first = f"first on line {source.line(before)}"
                out.append(Finding("W02", source.path, source.line(at), f"{where} is written again ({first})." if call != "TryAdd" else
                                   f"TryAdd leaves {where} as it is ({first}): this value is dropped and never shows."))
            elif key in by_name.get(made[m].get(variable, ""), set()):
                maker = f"{made[m][variable]}()"
                out.append(Finding("W02", source.path, source.line(at), (f"{where} was already written by {maker}. " if call != "TryAdd" else
                                                                        f"TryAdd leaves {where} as {maker} wrote it: this value is dropped and never shows. ")
                                   + "Give the factory the brush instead."))
            if shared:
                out.append(Finding("W02", source.path, source.line(at), f'one value is given to {variable}.Resources["{key}"] and the key after it. '
                                                                       "Give each key its own."))
            seen[(variable, key)] = at
    # Resources = { ["key"] = …, ["key"] = … } in an initializer
    for w in re.finditer(r"\bResources\s*=\s*(?:new\s+ResourceDictionary\s*(?:\(\s*\))?\s*)?\{", code):
        a, b = w.end() - 1, closing(code, w.end() - 1)
        keys: dict[str, int] = {}
        for k in re.finditer(r'\[\s*"', code[a:b]):
            at = a + k.end()
            key = text[at:text.index('"', at)]
            if key in keys and not source.waived("W02", at):
                out.append(Finding("W02", source.path, source.line(at), f'Resources["{key}"] is written again (first on line {source.line(keys[key])}).'))
            keys.setdefault(key, at)
    return out


def element_types(sources: list[Source]) -> set[str]:
    bases = {}
    for s in sources:
        for m in re.finditer(r"\bclass\s+(\w+)(?:\s*\([^)]*\))?\s*:\s*([\w.]+)", s.code):
            bases[m.group(1)] = m.group(2).rpartition(".")[2]
    types, more = set(ELEMENTS), True
    while more:
        new = {name for name, base in bases.items() if base in types} - types
        types |= new
        more = bool(new)
    return types


def w03(sources: list[Source], placed_once: dict) -> list[Finding]:
    types = element_types(sources)
    out, used = [], set()
    field = re.compile(r"\breadonly\s+([\w.]+)(\[\])?\??\s+(?=(\w+))")
    for s in sources:
        for m in field.finditer(s.code):
            if m.group(1).rpartition(".")[2] not in types:
                continue
            # `readonly Border _a = new(), _b = new();`: the declaration may go on over initializers
            end, depth = m.start(3), 0
            while end < len(s.code) and not (s.code[end] == ";" and depth == 0):
                depth += (s.code[end] in "([{") - (s.code[end] in ")]}")
                end += 1
            for part in split_top(s.code[m.start(3):end], ","):
                name = re.match(r"\s*(\w+)", part)
                if not name:
                    continue
                if (s.path, name.group(1)) in placed_once:
                    used.add((s.path, name.group(1)))
                elif not s.waived("W03", m.start()):
                    out.append(Finding("W03", s.path, s.line(m.start()), f"{name.group(1)} is a readonly {m.group(1)}: a view built again would put the "
                                                                        "same element in a second parent. Make it in the build method, or list it in PLACED_ONCE with the reason."))
        for m in re.finditer(r"\b([\w.]+)\??\s+(\w+)\s*\{\s*get;\s*\}", s.code):
            if m.group(1).rpartition(".")[2] in types and (s.path, m.group(2)) not in placed_once and not s.waived("W03", m.start()) \
                    and not re.search(r"\babstract\b|\binterface\b", s.code[s.code.rfind("\n", 0, m.start()) + 1:m.start()]) \
                    and not in_interface(s.code, m.start()):
                out.append(Finding("W03", s.path, s.line(m.start()), f"{m.group(2)} is a get-only {m.group(1)}: the same as a readonly field."))
    present = {s.path for s in sources}
    for path, name in sorted(placed_once):
        if path in present and (path, name) not in used:
            out.append(Finding("W03", path, 1, f"{name} is in PLACED_ONCE but is no readonly element here any more. Take it off the list."))
    return out


def in_interface(code: str, at: int) -> bool:
    heads = [m for m in re.finditer(r"\b(class|interface|struct|record)\s+\w+[^{;]*\{", code[:at])]
    around = [m for m in heads if closing(code, m.end() - 1) > at]
    return bool(around) and around[-1].group(1) == "interface"


def w04(source: Source) -> list[Finding]:
    code = source.code
    known: dict[str, list[Method]] = {}
    for m in methods(code):
        known.setdefault(m.name, []).append(m)
    out = []
    for sub in re.finditer(r"\b([A-Za-z_]\w*)\s*\.\s*Closing\s*\+=\s*", code):
        dialog, at = sub.group(1), sub.end()
        rest = code[at:]
        lam = re.match(r"(?:async\s+)?(?:\(\s*(\w+)?[^)]*\)|(\w+))\s*=>\s*", rest)
        names = {dialog}
        if lam:
            names |= {n for n in lam.groups() if n and n != "_"}
            start = at + lam.end()
            if code.startswith("{", start):
                body = (start + 1, closing(code, start))
            else:
                s = statement(code, start, len(code))
                body = (s.start, s.end)
        else:
            name = re.match(r"(\w+)\s*;", rest)
            handler = known.get(name.group(1), []) if name else []
            if not handler:
                continue
            body = (handler[0].start + 1, handler[0].end)
            first = re.search(r"\(\s*[\w.]+\s+(\w+)", code[handler[0].signature:handler[0].start])
            names |= {first.group(1)} if first else set()
        for place, condition in reaches_hide(code, body, names, known, set()):
            if source.waived("W04", place):
                continue
            if condition and guarded(code, body, condition):
                continue
            why = f" when {condition}" if condition else ""
            out.append(Finding("W04", source.path, source.line(place), f"{dialog}.Hide() is reached inside {dialog}.Closing{why}: the event still cancels that "
                                                                      "close, so the first click does nothing. Return before Cancel = true, or hide after an await."))
    return out


def reaches_hide(code: str, body: tuple, names: set, known: dict, visited: set) -> list[tuple]:
    """(place of the call in this body, condition or "") for every way to Hide() without waiting for anything first."""
    out: list[tuple] = []

    def calls(a: int, b: int, condition: str) -> None:
        text = code[a:b]
        later = [(m.start(), closing(text, m.end() - 1)) for m in re.finditer(r"\bTryEnqueue\s*\(", text)]
        # a lambda that is only handed over does not run here
        for m in re.finditer(r"=>\s*(\{)?", text):
            later.append((m.start(), closing(text, m.end() - 1) if m.group(1) else m.end() + len(re.match(r"[^,;)]*", text[m.end():]).group())))
        for m in re.finditer(r"\b(?:(\w+)\s*\.\s*)?(\w+)\s*\(", text):
            if any(x <= m.start() <= y for x, y in later):
                continue
            receiver, name = m.group(1), m.group(2)
            waited = re.search(r"\bawait\b", text[:m.start()])
            if waited and text[waited.end():m.start()].strip(" (") != "":          # `await Name(`: Name itself starts at once
                continue
            if name == "Hide" and (receiver in names or receiver == "this"):
                out.append((a + m.start(), condition))
            elif receiver is None and name in known and name not in visited:
                for method in known[name]:
                    if method.start <= a <= method.end:
                        continue
                    start = method.start + 1 if code[method.start] == "{" else method.start
                    for _, inner in reaches_hide(code, (start, method.end), names, known, visited | {name}):
                        out.append((a + m.start(), " and ".join(x for x in (condition, inner) if x)))

    def walk(items, condition: str) -> bool:
        """Follows the statements in order; True when what comes after them always runs after an await."""
        for s in items:
            if s.kind == "simple":
                local = re.match(r"(?:static\s+)?(?:async\s+)?[\w<>\[\]?.]+\s+\w+\s*\([^;]*?\)\s*(\{|=>)", code[s.start:s.end])
                if local:
                    continue                                          # a local function: counted where it is called
                calls(s.start, s.end, condition)
                own = re.sub(r"=>\s*\{.*\}", "", code[s.start:s.end], flags=re.S)
                if re.search(r"\bawait\b", own):
                    return True
            elif s.kind == "if":
                test = code[s.condition[0]:s.condition[1]]
                extra = ""
                if re.search(r"\bawait\b", test):
                    early = []
                    for part in split_top(test, "||"):
                        if re.search(r"\bawait\b", part):
                            break
                        early.append(" ".join(part.split()))
                    if not early:
                        return True
                    extra = " || ".join(early)
                else:
                    calls(s.condition[0], s.condition[1], condition)
                waits = [walk(b, " and ".join(x for x in (condition, extra) if x)) for b in s.bodies]
                if extra == "" and len(waits) == 2 and all(waits):
                    return True
            elif s.kind == "block":
                if walk(s.bodies[0], condition):
                    return True
            else:
                waits = [walk(b, condition) for b in s.bodies]
                if s.kind == "try" and waits[0]:
                    return True
        return False

    walk(statements(code, body[0], body[1]), "")
    return out


def guarded(code: str, body: tuple, condition: str) -> bool:
    """The handler lets the close through by itself, before it cancels, in the very case that would hide at once."""
    for s in statements(code, body[0], body[1]):
        if re.search(r"\.\s*Cancel\s*=\s*true\b", code[s.start:s.end]) and s.kind != "if":
            return False
        if s.kind != "if":
            continue
        inside = code[s.bodies[0][0].start:s.bodies[0][0].end]
        if re.search(r"\breturn\s*;", inside) and not re.search(r"\.\s*Cancel\s*=\s*true\b", inside):
            tests = [" ".join(t.split()) for t in split_top(code[s.condition[0]:s.condition[1]], "&&")]
            if any(c in tests for c in condition.split(" || ")):
                return True
    return False


# -- running them -------------------------------------------------------------------------------------------------

def read_sources(root: Path) -> list[Source]:
    base = root / WINUI
    out = []
    for path in sorted(base.rglob("*.cs")):
        inside = path.relative_to(base).as_posix()
        if inside.startswith(("Core/", "Core.Tests/")) or {"bin", "obj"} & set(path.relative_to(base).parts):
            continue
        text = path.read_text(encoding="utf-8-sig")
        out.append(Source(inside, text, blanked(text)))
    return out


def read_xaml(root: Path) -> list[tuple]:
    base = root / WINUI
    out = [(p.relative_to(base).as_posix(), p.read_text(encoding="utf-8-sig")) for p in sorted(base.rglob("*.xaml"))
           if not {"bin", "obj", "Core.Tests"} & set(p.relative_to(base).parts)]
    maker = root / "scripts" / "export-winui-theme.py"
    if maker.exists():
        # Themes/ThemeResources.xaml is made on every build and not kept in git: check what would be made now.
        with tempfile.TemporaryDirectory(prefix="aftertake-xaml-") as tmp:
            made = Path(tmp) / "ThemeResources.xaml"
            subprocess.run([sys.executable, str(maker), "--out", str(made)], check=True, stdout=subprocess.DEVNULL, timeout=60)
            out = [x for x in out if x[0] != "Themes/ThemeResources.xaml"]
            out.append(("Themes/ThemeResources.xaml (made by scripts/export-winui-theme.py)", made.read_text(encoding="utf-8")))
    return out


def check(root: Path, placed_once: Optional[dict] = None) -> tuple[list[Finding], int, int]:
    sources, xaml = read_sources(root), read_xaml(root)
    if not sources or not xaml:
        raise SystemExit(f"nothing to check under {root / WINUI}")
    findings = [f for path, text in xaml for f in w01(path, text)]
    for s in sources:
        findings += w02(s) + w04(s)
    findings += w03(sources, PLACED_ONCE if placed_once is None else placed_once)
    return sorted(findings, key=lambda f: (f.rule, f.path, f.line)), len(sources), len(xaml)


def main() -> int:
    ap = argparse.ArgumentParser(description="WinUI mistakes that only a real window shows.")
    ap.add_argument("--check", action="store_true", help="what CI runs (the same without it)")
    ap.add_argument("--root", type=Path, default=ROOT)
    args = ap.parse_args()
    findings, cs, xaml = check(args.root)
    for f in findings:
        print(f"{WINUI}/{f}")
    print(f"WinUI XAML safety: {cs} C# files, {xaml} XAML files, {len(findings)} findings (W01 to W04)")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
