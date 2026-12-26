#!/bin/bash
# Sparkle 2 appcast for AfterTake's GitHub releases (the app checks
# https://github.com/ictechgy/aftertake/releases/latest/download/appcast.xml, so appcast.xml is uploaded to every
# release beside its DMG). Uses Sparkle's own tools: generate_keys, sign_update, generate_appcast, from the SwiftPM
# artifact (app/.build/artifacts/sparkle/Sparkle/bin after `swift package --package-path app resolve`) or --sparkle-bin.
#
# Usage: scripts/make-appcast.sh --init-key [--account NAME] [--sparkle-bin DIR]
#        scripts/make-appcast.sh --dmg PATH --download-url-prefix URL --out FILE.xml
#                                --release-notes FILE.md|.html|.txt [--account NAME] [--ed-key-file FILE]
#                                [--sparkle-bin DIR] [--allow-no-release-notes]
#        scripts/make-appcast.sh --archives-dir DIR --download-url-prefix URL [--out FILE.xml]
#                                [--account NAME] [--ed-key-file FILE] [--sparkle-bin DIR]
#   --init-key             make the EdDSA key pair once (or find the one already there). The private key stays in the
#                          login keychain: this script never prints, exports or writes it. Prints only the public key,
#                          the value for scripts/package-dmg.sh --sparkle-public-key (AFTERTAKE_SPARKLE_PUBLIC_KEY).
#   --dmg PATH             the notarized, stapled DMG of one release (package-dmg.sh --notarize): it is copied into a
#                          scratch folder with the current --out appcast (so earlier releases stay listed), signed by
#                          generate_appcast with the keychain's key, and the new appcast written to --out
#   --archives-dir DIR     Sparkle's directory mode: every DMG/ZIP in DIR (and DIR/appcast.xml) as generate_appcast
#                          does it; the appcast is copied to --out when given
#   --download-url-prefix  where the DMG is downloaded from, e.g.
#                          https://github.com/ictechgy/aftertake/releases/download/v0.1.0/
#   --release-notes FILE   release notes (.md, .html or .txt) shown in the update window; required for --dmg
#   --allow-no-release-notes  test-only: allow --dmg without --release-notes
#   --account NAME         the keychain account of the key (default: Sparkle's ed25519)
#   --ed-key-file FILE     read the private key from FILE instead of the keychain (CI; "-" reads standard input)
#   --sparkle-bin DIR      the folder holding Sparkle's generate_keys, sign_update and generate_appcast
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE=""
DMG=""
ARCHIVES=""
PREFIX=""
OUT=""
NOTES=""
ALLOW_NO_NOTES=0
ACCOUNT=""
KEY_FILE=""
SPARKLE_BIN="${SPARKLE_BIN:-$ROOT/app/.build/artifacts/sparkle/Sparkle/bin}"

usage() { awk '/^# Usage:/ {f = 1} /^set -euo/ {exit} f {sub(/^# ?/, ""); print}' "$0" >&2; exit 2; }
die() { echo "make-appcast: $*" >&2; exit 1; }
need_value() { [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "make-appcast: $1 needs a value" >&2; exit 2; }; }
set_mode() { [ -z "$MODE" ] || [ "$MODE" = "$1" ] || { echo "make-appcast: --init-key, --dmg and --archives-dir are separate modes" >&2; exit 2; }; MODE="$1"; }
while [ "$#" -gt 0 ]; do
    case "$1" in
        --init-key) set_mode init; shift ;;
        --dmg) need_value "$@"; set_mode dmg; DMG="$2"; shift 2 ;;
        --archives-dir) need_value "$@"; set_mode dir; ARCHIVES="$2"; shift 2 ;;
        --download-url-prefix) need_value "$@"; PREFIX="$2"; shift 2 ;;
        --out) need_value "$@"; OUT="$2"; shift 2 ;;
        --release-notes) need_value "$@"; NOTES="$2"; shift 2 ;;
        --allow-no-release-notes) ALLOW_NO_NOTES=1; shift ;;
        --account) need_value "$@"; ACCOUNT="$2"; shift 2 ;;
        --ed-key-file) need_value "$@"; KEY_FILE="$2"; shift 2 ;;
        --sparkle-bin) need_value "$@"; SPARKLE_BIN="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "make-appcast: unknown option $1" >&2; usage ;;
    esac
done
[ -n "$MODE" ] || usage
[ -z "$NOTES" ] || [ "$ALLOW_NO_NOTES" -eq 0 ] || die "--release-notes and --allow-no-release-notes cannot be used together"
[ "$MODE" = dmg ] || [ "$ALLOW_NO_NOTES" -eq 0 ] || die "--allow-no-release-notes is only for --dmg"

tool() {   # <name>: Sparkle's tool, or a clear refusal
    local t="$SPARKLE_BIN/$1"
    [ -x "$t" ] || die "Sparkle's $1 not found in $SPARKLE_BIN (run: swift package --package-path app resolve, or pass --sparkle-bin)"
    printf '%s\n' "$t"
}
account_args=()
[ -z "$ACCOUNT" ] || account_args=(--account "$ACCOUNT")

if [ "$MODE" = init ]; then
    [ -z "$KEY_FILE$DMG$ARCHIVES$PREFIX$OUT$NOTES" ] || die "--init-key takes only --account and --sparkle-bin"
    GEN="$(tool generate_keys)"
    # the first run makes the pair and saves the private key in the login keychain (macOS may ask to allow it); a
    # later run finds it and changes nothing. Its own output is dropped: only the public key is printed below.
    "$GEN" ${account_args[@]+"${account_args[@]}"} >/dev/null 2>&1 \
        || die "generate_keys could not make or find the key (allow the keychain access it asks for, then run again)"
    PUBLIC="$("$GEN" ${account_args[@]+"${account_args[@]}"} -p 2>/dev/null | tr -d '[:space:]')"
    printf '%s' "$PUBLIC" | grep -Eq '^[A-Za-z0-9+/]{43}=$' || die "generate_keys -p did not print a 32-byte Base64 public key"
    echo "Sparkle EdDSA public key (safe to share; the private key stays in the login keychain):"
    echo "$PUBLIC"
    echo
    echo "Next: scripts/package-dmg.sh ... --sparkle-public-key $PUBLIC --notarize --keychain-profile <profile>"
    echo "Back the private key up once with Keychain Access (item \"Private key for signing Sparkle updates\"): losing it"
    echo "means a release can no longer update the copies already installed."
    exit 0
fi

[ -n "$PREFIX" ] || die "--download-url-prefix is needed (e.g. https://github.com/ictechgy/aftertake/releases/download/v0.1.0/)"
case "$PREFIX" in https://?*) ;; *) die "--download-url-prefix must be an https URL: $PREFIX" ;; esac
case "$PREFIX" in */) ;; *) PREFIX="$PREFIX/" ;; esac
[ -z "$KEY_FILE" ] || [ "$KEY_FILE" = - ] || [ -f "$KEY_FILE" ] || die "--ed-key-file: no such file: $KEY_FILE"
key_args=()
[ -z "$KEY_FILE" ] || key_args=(--ed-key-file "$KEY_FILE")
APPCAST_TOOL="$(tool generate_appcast)"

WORK=""
MNT=""
cleanup() {
    if [ -n "$MNT" ]; then
        hdiutil detach "$MNT" -force >/dev/null 2>&1 || true
    fi
    [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT

SYS_PY="/usr/bin/python3"
[ -x "$SYS_PY" ] || SYS_PY="$(command -v python3 || true)"
[ -n "$SYS_PY" ] || die "python3 not found"

if [ "$MODE" = dmg ]; then
    [ -n "$OUT" ] || die "--dmg needs --out FILE.xml"
    [ -f "$DMG" ] || die "--dmg: no such file: $DMG"
    case "$DMG" in *.dmg) ;; *) die "--dmg must be a .dmg: $DMG" ;; esac
    case "$OUT" in *.xml) ;; *) die "--out must end in .xml: $OUT" ;; esac
    if [ -n "$NOTES" ]; then
        [ -f "$NOTES" ] || die "--release-notes: no such file: $NOTES"
        case "$NOTES" in
            *.md|*.html|*.txt) ;;
            *) die "--release-notes must be .md, .html or .txt: $NOTES" ;;
        esac
        "$SYS_PY" -I -c 'import pathlib, sys, unicodedata
p = pathlib.Path(sys.argv[1])
try:
    text = p.read_text(encoding="utf-8-sig")
except UnicodeDecodeError:
    sys.exit("make-appcast: --release-notes must be valid UTF-8: " + str(p))
if not "".join(c for c in text if not c.isspace() and unicodedata.category(c) != "Cf"):
    sys.exit("make-appcast: --release-notes is empty: " + str(p))
' "$NOTES"
    elif [ "$ALLOW_NO_NOTES" -ne 1 ]; then
        die "--dmg needs --release-notes FILE.md|.html|.txt (or --allow-no-release-notes for a test run)"
    fi
    # Sparkle installs only what Gatekeeper would open: refuse a DMG whose signature does not verify
    codesign --verify --strict "$DMG" 2>/dev/null || die "the DMG's signature does not verify: $DMG"
    if ! xcrun stapler validate "$DMG" >/dev/null 2>&1; then
        echo "warning: $DMG carries no notarization ticket: notarize it (package-dmg.sh --notarize) before publishing" >&2
    fi
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/aftertake-appcast.XXXXXX")"
    MNT="$WORK/mnt"
    mkdir -p "$MNT"
    hdiutil attach "$DMG" -mountpoint "$MNT" -readonly -nobrowse -noverify -noautoopen >/dev/null 2>&1 \
        || die "could not mount DMG to inspect app bundle: $DMG"
    DMG_BUILD="$("$SYS_PY" -I -c 'import pathlib, plistlib, sys
mnt = pathlib.Path(sys.argv[1])
apps = [p for p in sorted(mnt.iterdir()) if p.suffix == ".app" and not p.name.startswith(".") and (p / "Contents/Info.plist").is_file()]
if len(apps) != 1:
    sys.exit(f"make-appcast: expected 1 .app in DMG, found {len(apps)}")
with open(apps[0] / "Contents/Info.plist", "rb") as fh:
    info = plistlib.load(fh)
ver = str(info.get("CFBundleVersion") or "").strip()
if not ver:
    sys.exit("make-appcast: .app Info.plist lacks CFBundleVersion")
print(ver)
' "$MNT")"
    hdiutil detach "$MNT" -force >/dev/null 2>&1 || true
    MNT=""
    ARCHIVES="$WORK/archives"
    mkdir -p "$ARCHIVES"
    cp "$DMG" "$ARCHIVES/"
    [ -z "$NOTES" ] || cp "$NOTES" "$ARCHIVES/$(basename "$DMG" .dmg).${NOTES##*.}"
    # Preserve existing items and targeting (channel, rollout, pubDate); remove only a stale notes link on this build.
    if [ -f "$OUT" ]; then
        "$SYS_PY" -I -c 'import shutil, sys, xml.etree.ElementTree as ET
src, dst, target_url, dmg_build = sys.argv[1:5]
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)
ET.register_namespace("dc", "http://purl.org/dc/elements/1.1/")
tree = ET.parse(src)
channel = tree.getroot().find("channel")
if channel is None:
    sys.exit("make-appcast: existing appcast has no <channel>: " + src)
def item_build(it):
    enc = it.find("enclosure")
    if enc is not None:
        v = enc.attrib.get(f"{{{SPARKLE}}}version") or enc.attrib.get("version")
        if v and v.strip():
            return v.strip()
    el = it.find(f"{{{SPARKLE}}}version")
    return el.text.strip() if el is not None and el.text and el.text.strip() else ""
def item_url(it):
    enc = it.find("enclosure")
    return enc.attrib.get("url", "") if enc is not None else ""
matches = [it for it in channel.findall("item") if item_build(it) == dmg_build or item_url(it) == target_url]
if len(matches) > 1:
    sys.exit(f"make-appcast: existing appcast has {len(matches)} ambiguous items matching build {dmg_build} or {target_url}")
if len(matches) == 1:
    target = matches[0]
    existing_build = item_build(target)
    if existing_build and existing_build != dmg_build:
        sys.exit(f"make-appcast: existing appcast maps {target_url} to build {existing_build}, not {dmg_build}")
    links = [ch for ch in list(target) if ch.tag.split("}", 1)[-1] == "releaseNotesLink"]
    if links:
        for ch in links:
            target.remove(ch)
        tree.write(dst, encoding="utf-8", xml_declaration=True)
    else:
        shutil.copy2(src, dst)
else:
    shutil.copy2(src, dst)
' "$OUT" "$ARCHIVES/appcast.xml" "${PREFIX}$(basename "$DMG")" "$DMG_BUILD"
    fi
else
    [ -d "$ARCHIVES" ] || die "--archives-dir: no such folder: $ARCHIVES"
    [ -z "$NOTES" ] || die "--release-notes is for --dmg; in directory mode put <archive name>.md beside each archive"
fi

"$APPCAST_TOOL" ${account_args[@]+"${account_args[@]}"} ${key_args[@]+"${key_args[@]}"} \
    --embed-release-notes \
    --download-url-prefix "$PREFIX" --link "https://github.com/ictechgy/aftertake" "$ARCHIVES" \
    || die "generate_appcast failed"
RESULT="$ARCHIVES/appcast.xml"
[ -s "$RESULT" ] || die "generate_appcast wrote no appcast.xml in $ARCHIVES"
xmllint --noout "$RESULT" 2>/dev/null || die "the appcast is not well-formed XML"
# generate_appcast leaves an item unsigned (silently, or with a "does not match" warning) when the app's SUPublicEDKey is
# missing or is not this private key's public half
grep -q 'sparkle:edSignature=' "$RESULT" || die "the appcast has no EdDSA signature: the app's SUPublicEDKey must be the public half of the private key used here (build the DMG with --sparkle-public-key from --init-key; a DMG built without one cannot be signed), and the key must be in the keychain or given with --ed-key-file"
grep -qF "url=\"$PREFIX" "$RESULT" || die "the appcast's enclosure does not point under $PREFIX"
if [ "$MODE" = dmg ]; then
    # Verify exact (target URL, build), embedded notes, zero releaseNotesLink, and the EdDSA signature on this DMG.
    SIGN_TOOL="$(tool sign_update)"
    DMG_NAME="$(basename "$DMG")"
    TARGET_URL="${PREFIX}${DMG_NAME}"
    SIG="$("$SYS_PY" -I -c 'import sys, unicodedata, xml.etree.ElementTree as ET
result, target_url, dmg_build, require_notes = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
root = ET.parse(result).getroot()
channel = root.find("channel")
if channel is None:
    sys.exit("make-appcast: appcast has no <channel>")
def item_build(it):
    enc = it.find("enclosure")
    if enc is not None:
        v = enc.attrib.get(f"{{{SPARKLE}}}version") or enc.attrib.get("version")
        if v and v.strip():
            return v.strip()
    el = it.find(f"{{{SPARKLE}}}version")
    return el.text.strip() if el is not None and el.text and el.text.strip() else ""
def item_url(it):
    enc = it.find("enclosure")
    return enc.attrib.get("url", "") if enc is not None else ""
matches = [it for it in channel.findall("item") if item_url(it) == target_url and item_build(it) == dmg_build]
if len(matches) != 1:
    sys.exit(f"make-appcast: expected exactly 1 appcast <item> for {target_url} (build {dmg_build}), found {len(matches)}")
matched = matches[0]
for child in matched:
    if child.tag.split("}", 1)[-1] == "releaseNotesLink":
        sys.exit(f"make-appcast: appcast item for {target_url} (build {dmg_build}) links to an external releaseNotesLink instead of embedding notes")
if require_notes:
    desc = matched.find("description")
    text = desc.text if desc is not None and desc.text is not None else ""
    if not "".join(c for c in text if not c.isspace() and unicodedata.category(c) != "Cf"):
        sys.exit(f"make-appcast: appcast item for {target_url} (build {dmg_build}) has no embedded <description> release notes")
enc = matched.find("enclosure")
sig = (enc.attrib.get(f"{{{SPARKLE}}}edSignature") or "").strip() if enc is not None else ""
if not sig:
    sys.exit(f"make-appcast: appcast has no signed enclosure for {target_url} (build {dmg_build})")
print(sig)
' "$RESULT" "$TARGET_URL" "$DMG_BUILD" "$([ "$ALLOW_NO_NOTES" -eq 1 ] && echo 0 || echo 1)")"
    if [ "$KEY_FILE" != - ]; then
        "$SIGN_TOOL" ${account_args[@]+"${account_args[@]}"} ${key_args[@]+"${key_args[@]}"} --verify "$DMG" "$SIG" \
            >/dev/null 2>&1 || die "the EdDSA signature in the appcast does not verify against $DMG"
        echo "sign_update --verify: the appcast's signature matches $DMG_NAME"
    fi
fi
if [ -n "$OUT" ]; then
    mkdir -p "$(dirname "$OUT")"
    cp "$RESULT" "$OUT.tmp.$$" && mv -f "$OUT.tmp.$$" "$OUT"
    RESULT="$OUT"
fi
ITEMS="$(grep -c '<item>' "$RESULT" || true)"
echo "appcast: $RESULT ($ITEMS item(s), EdDSA-signed enclosures under $PREFIX)"
if [ "$MODE" = dmg ] && [ "$ALLOW_NO_NOTES" -eq 1 ]; then
    echo "warning: --allow-no-release-notes: test-only appcast without release notes (do not publish)" >&2
else
    echo "Upload it to the GitHub release as appcast.xml beside the DMG; the app reads"
    echo "https://github.com/ictechgy/aftertake/releases/latest/download/appcast.xml"
fi
