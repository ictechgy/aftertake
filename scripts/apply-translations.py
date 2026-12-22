#!/usr/bin/env python3
"""Write app/translations.py into app/Localizable.xcstrings and check it.

Fails when a key in the catalog has no translation, when a translation is for a key the code no longer uses,
or when a translation's placeholders (%@, %lld, %.1f …, positional or not) differ from its key's.
Usage: scripts/apply-translations.py [--check]   (--check: only report, do not write)
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "app" / "Localizable.xcstrings"
LANGS = ("en", "ja", "zh-Hans")
SPEC = re.compile(r"%(?:(\d+)\$)?[-+ #0]*\d*(?:\.\d+)?(lld|ld|d|@|lf|f)")

sys.path.insert(0, str(ROOT / "app"))
from translations import T  # noqa: E402


def placeholders(s: str) -> list[str]:
    out, n = {}, 0
    for m in SPEC.finditer(s.replace("%%", "")):
        n += 1
        out[int(m.group(1)) if m.group(1) else n] = m.group(2)
    return [out[k] for k in sorted(out)]


def main() -> int:
    check = "--check" in sys.argv
    cat = json.loads(CATALOG.read_text(encoding="utf-8"))
    keys = {k: v for k, v in cat["strings"].items() if v.get("extractionState") != "stale"}
    problems = []
    for k in keys:
        if k not in T:
            problems.append(f"no translation: {k!r}")
    for k, vals in T.items():
        if k not in keys:
            problems.append(f"translation for a key the code no longer has: {k!r}")
            continue
        src = cat["strings"][k].get("localizations", {}).get("ko", {}).get("stringUnit", {}).get("value", k)
        want = placeholders(src)
        for lang, v in zip(LANGS, vals):
            if placeholders(v) != want:
                problems.append(f"{lang} placeholders differ for {k!r}: {placeholders(v)} vs {want}")
        entry = cat["strings"][k]
        if all(v == k for v in vals):
            entry["shouldTranslate"] = False          # symbols and names: the same in every language
            entry.pop("localizations", None)
            continue
        locs = entry.setdefault("localizations", {})
        for lang, v in zip(LANGS, vals):
            locs[lang] = {"stringUnit": {"state": "translated", "value": v}}
    for p in problems:
        print(p, file=sys.stderr)
    if not check and not problems:
        for k in [k for k, v in cat["strings"].items() if v.get("extractionState") == "stale"]:
            del cat["strings"][k]                     # text the code no longer has
        CATALOG.write_bytes((json.dumps(cat, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8"))
    print(f"{len(keys)} keys, {len(T)} translations, {len(problems)} problems")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
