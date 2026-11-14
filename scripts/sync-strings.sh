#!/bin/sh
# Collect the app's translatable text into app/Localizable.xcstrings, the way Xcode does: the compiler lists every
# string that SwiftUI or String(localized:) will look up, and xcstringstool adds new keys to the catalog and marks
# keys no longer in the code as stale. Translations stay. Usage: scripts/sync-strings.sh
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CATALOG="$ROOT/app/Localizable.xcstrings"
SCRATCH="$ROOT/app/.build/strings"
command -v xcrun >/dev/null && xcrun --find xcstringstool >/dev/null 2>&1 || {
    echo "xcstringstool not found: install Xcode (xcode-select -s /Applications/Xcode.app)" >&2; exit 1; }
rm -rf "$SCRATCH"        # a clean build, so every file is compiled and listed
mkdir -p "$SCRATCH"
swift build --package-path "$ROOT/app" --scratch-path "$SCRATCH/build" \
    -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$SCRATCH/data" \
    >"$SCRATCH/build.log" 2>&1 || { cat "$SCRATCH/build.log" >&2; exit 1; }
[ -f "$CATALOG" ] || printf '{\n  "sourceLanguage" : "ko",\n  "strings" : {\n  },\n  "version" : "1.0"\n}\n' > "$CATALOG"
xcrun xcstringstool sync "$CATALOG" --stringsdata "$SCRATCH"/data/*.stringsdata
python3 - "$CATALOG" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
keys = d["strings"]
langs = ("en", "ja", "zh-Hans")
missing = [k for k, v in keys.items() if v.get("extractionState") != "stale" and k.strip() and
           any(v.get("localizations", {}).get(l, {}).get("stringUnit", {}).get("state") != "translated" for l in langs)]
stale = [k for k, v in keys.items() if v.get("extractionState") == "stale"]
print(f"{len(keys)} keys, {len(missing)} not translated in every language, {len(stale)} stale")
PY
