#!/bin/sh
# Build AfterTake.app (default <repo>/build/AfterTake.app, a development build: bundle ID com.coden.AfterTake.dev,
# shown as "AfterTake Dev", so it never passes for the shipped com.coden.AfterTake).
# Usage: scripts/build-app.sh [--open] [--no-sync-strings] [--hardened] [--test-hooks] [--out <path.app>]
#                             [--strict-translations]
#   --hardened    sign with a Developer ID identity, the hardened runtime, a timestamp and AFTERTAKE_ENTITLEMENTS
#                 (scripts/package-dmg.sh signs the release itself and does not need this)
#   --test-hooks  keep the debug hooks (AFTERTAKE_SNAPSHOT, AFTERTAKE_OPEN, AFTERTAKE_SCRIPT, ...) in this release build
#   --out <path.app>        build the app there instead (scripts/package-dmg.sh builds into its own temporary folder)
#   --strict-translations   fail when any text is not translated in every language (default: a warning)
# Environment: AFTERTAKE_BUNDLE_ID (com.coden.AfterTake.dev), AFTERTAKE_VERSION (0.1.0), AFTERTAKE_BUILD (1),
#   AFTERTAKE_ENTITLEMENTS (app/Resources/AfterTake.entitlements), AFTERTAKE_SIGN (a signing identity, "-" = ad-hoc),
#   AFTERTAKE_BUNDLED_RELEASE=1 (Info.plist AfterTakeBundledRelease: the app carries its own engine, so a broken engine
#   asks for a reinstall instead of uv), AFTERTAKE_ENABLE_LINK=1 (the iPhone link's local-network and Bonjour keys; off
#   while the iPhone app is not released)
set -eu
OPEN=0
SYNC=1
HARDENED=0
HOOKS=0
STRICT=0
OUT_APP=""
usage() {
    echo "usage: build-app.sh [--open] [--no-sync-strings] [--hardened] [--test-hooks] [--out <path.app>] [--strict-translations]" >&2
    exit 2
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --open) OPEN=1 ;;
        --no-sync-strings) SYNC=0 ;;
        --hardened) HARDENED=1 ;;
        --test-hooks) HOOKS=1 ;;
        --strict-translations) STRICT=1 ;;
        --out) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; OUT_APP="$2"; shift ;;
        *) usage ;;
    esac
    shift
done
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="${AFTERTAKE_BUNDLE_ID:-com.coden.AfterTake.dev}"
VERSION="${AFTERTAKE_VERSION:-0.1.0}"
BUILD="${AFTERTAKE_BUILD:-1}"
ENTITLEMENTS="${AFTERTAKE_ENTITLEMENTS:-$ROOT/app/Resources/AfterTake.entitlements}"
BUNDLED_RELEASE="${AFTERTAKE_BUNDLED_RELEASE:-0}"
ENABLE_LINK="${AFTERTAKE_ENABLE_LINK:-0}"
# Info.plist takes these as they are, so refuse anything that is not a plain identifier or number
case "$BUNDLE_ID" in ''|*[!A-Za-z0-9.-]*|.*|*.) echo "AFTERTAKE_BUNDLE_ID is not a bundle identifier: $BUNDLE_ID" >&2; exit 2 ;; esac
case "$VERSION" in ''|*[!0-9.]*|.*|*.|*..*) echo "AFTERTAKE_VERSION must look like 0.1.0: $VERSION" >&2; exit 2 ;; esac
case "$BUILD" in ''|*[!0-9.]*|.*|*.|*..*) echo "AFTERTAKE_BUILD must be a number like 1 or 1.2: $BUILD" >&2; exit 2 ;; esac
case "$BUNDLED_RELEASE" in 0|1) ;; *) echo "AFTERTAKE_BUNDLED_RELEASE must be 0 or 1: $BUNDLED_RELEASE" >&2; exit 2 ;; esac
case "$ENABLE_LINK" in 0|1) ;; *) echo "AFTERTAKE_ENABLE_LINK must be 0 or 1: $ENABLE_LINK" >&2; exit 2 ;; esac
case "$BUNDLE_ID" in
    *.dev) DISPLAY_NAME="AfterTake Dev" ;;
    *) DISPLAY_NAME="AfterTake" ;;
esac
if [ "$HARDENED" -eq 1 ] && [ ! -f "$ENTITLEMENTS" ]; then
    echo "entitlements not found: $ENTITLEMENTS" >&2; exit 2
fi
# the licence and the notices ship inside every build (the 이용 안내 sheet shows them): refuse to build without them
for doc in LICENSE THIRD_PARTY_NOTICES.md; do
    [ -f "$ROOT/$doc" ] || { echo "missing $ROOT/$doc: the app must carry it" >&2; exit 1; }
done
if [ -n "$OUT_APP" ]; then
    case "$OUT_APP" in *.app) ;; *) echo "--out must end in .app: $OUT_APP" >&2; exit 2 ;; esac
    mkdir -p "$(dirname "$OUT_APP")"
    APP="$(cd "$(dirname "$OUT_APP")" && pwd)/$(basename "$OUT_APP")"
else
    APP="$ROOT/build/AfterTake.app"
fi
if [ "$HOOKS" -eq 1 ]; then
    set -- -Xswiftc -DAFTERTAKE_TESTHOOKS
else
    set --
fi
swift build -c release --package-path "$ROOT/app" "$@"
BIN="$(swift build -c release --package-path "$ROOT/app" "$@" --show-bin-path)/AfterTake"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AfterTake"
# the app icon is drawn in code (scripts/make-icon.swift); draw it if it is missing
[ -f "$ROOT/app/Resources/AppIcon.icns" ] || swift "$ROOT/scripts/make-icon.swift" >/dev/null
[ -d "$ROOT/app/Resources" ] && cp -R "$ROOT/app/Resources/." "$APP/Contents/Resources/"
rm -f "$APP/Contents/Resources/"*.entitlements   # signing input, not a resource
for doc in LICENSE THIRD_PARTY_NOTICES.md; do
    cp "$ROOT/$doc" "$APP/Contents/Resources/$doc"
done
# translations: collect the text the code uses into the String Catalog, warn about anything not translated yet,
# then compile one .lproj per language (Korean, the source, needs only the folder)
xcrun --find xcstringstool >/dev/null 2>&1 || { echo "xcstringstool not found: install Xcode" >&2; exit 1; }
if [ "$SYNC" -eq 1 ]; then
    "$ROOT/scripts/sync-strings.sh" >/dev/null
fi
mkdir -p "$ROOT/app/.build"
if ! python3 -B "$ROOT/scripts/apply-translations.py" --check >/dev/null 2>"$ROOT/app/.build/translations.txt"; then
    if [ "$STRICT" -eq 1 ]; then
        cat "$ROOT/app/.build/translations.txt" >&2
        echo "--strict-translations: some text is not translated (see above)" >&2; exit 1
    fi
    echo "warning: some text is not translated (shown in Korean there): see app/.build/translations.txt" >&2
fi
xcrun xcstringstool compile "$ROOT/app/Localizable.xcstrings" --output-directory "$APP/Contents/Resources" >/dev/null
mkdir -p "$APP/Contents/Resources/ko.lproj"
[ -s "$APP/Contents/Resources/ko.lproj/Localizable.strings" ] || \
    echo "/* Korean is the source language: the keys are the text. */" > "$APP/Contents/Resources/ko.lproj/Localizable.strings"
# the permission prompts in each language (Info.plist holds the English, CFBundleDevelopmentRegion en). The local
# network prompt belongs to the iPhone link: only with AFTERTAKE_ENABLE_LINK=1, while the iPhone app is not released.
write_infoplist_strings() {   # <lproj> <local network text> <microphone text>
    mkdir -p "$APP/Contents/Resources/$1.lproj"
    if [ "$ENABLE_LINK" -eq 1 ]; then
        printf '"NSLocalNetworkUsageDescription" = "%s";\n' "$2" > "$APP/Contents/Resources/$1.lproj/InfoPlist.strings"
    else
        : > "$APP/Contents/Resources/$1.lproj/InfoPlist.strings"
    fi
    printf '"NSMicrophoneUsageDescription" = "%s";\n' "$3" >> "$APP/Contents/Resources/$1.lproj/InfoPlist.strings"
}
write_infoplist_strings ko \
    "Tailscale로 연결한 iPhone AfterTake 앱과 곡, 마커, 수정본을 실시간으로 동기화하기 위해 네트워크 접근이 필요해요." \
    "비트에 목소리나 악기 소리를 녹음하기 위해 마이크 접근이 필요해요."
write_infoplist_strings en \
    "AfterTake needs network access to sync songs, markers and fixes live with the AfterTake iPhone app over Tailscale." \
    "AfterTake needs the microphone to record your voice or an instrument into a beat."
write_infoplist_strings ja \
    "Tailscale で接続した iPhone の AfterTake アプリと曲・マーカー・修正版をリアルタイムで同期するため、ネットワークへのアクセスが必要です。" \
    "ビートに声や楽器の音を録音するため、マイクへのアクセスが必要です。"
write_infoplist_strings zh-Hans \
    "AfterTake 需要访问网络，以便通过 Tailscale 与 iPhone 上的 AfterTake 应用实时同步歌曲、标记和修正版。" \
    "AfterTake 需要使用麦克风，以便将你的人声或乐器录入节拍。"
for l in ko en ja zh-Hans; do
    plutil -lint "$APP/Contents/Resources/$l.lproj/InfoPlist.strings" >/dev/null || {
        echo "InfoPlist.strings for $l is not valid" >&2; exit 1; }
done
LINK_KEYS=""
if [ "$ENABLE_LINK" -eq 1 ]; then
    LINK_KEYS='<key>NSLocalNetworkUsageDescription</key><string>AfterTake needs network access to sync songs, markers and fixes live with the AfterTake iPhone app over Tailscale.</string>
  <key>NSBonjourServices</key><array><string>_aftertake._tcp</string></array>'
fi
RELEASE_KEY=""
[ "$BUNDLED_RELEASE" -eq 1 ] && RELEASE_KEY='<key>AfterTakeBundledRelease</key><true/>'
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>AfterTake</string>
  <key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>AfterTake</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>ko</string><string>en</string><string>ja</string><string>zh-Hans</string></array>
  <key>NSMicrophoneUsageDescription</key><string>AfterTake needs the microphone to record your voice or an instrument into a beat.</string>
  $LINK_KEYS
  $RELEASE_KEY
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null
if [ "$HARDENED" -eq 1 ]; then
    # Developer ID + hardened runtime, as a release is signed (this signs the app shell only; package-dmg.sh
    # also signs the bundled engine inside out before the app)
    IDENTITY="${AFTERTAKE_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Developer ID Application/ {print $2; exit}')}"
    if [ -z "$IDENTITY" ] || [ "$IDENTITY" = "-" ]; then
        echo "--hardened needs a Developer ID Application identity (or AFTERTAKE_SIGN)" >&2; exit 1
    fi
    codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$APP"
    codesign --verify --strict --verbose=2 "$APP"
else
    # A stable identity keeps macOS privacy grants (Desktop folder access) across rebuilds; ad-hoc as fallback.
    IDENTITY="${AFTERTAKE_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')}"
    if [ -n "$IDENTITY" ] && codesign --force --sign "$IDENTITY" "$APP" >/dev/null 2>&1; then
        :
    else
        echo "note: signed ad-hoc (no Apple Development identity found)" >&2
        codesign --force --sign - "$APP" >/dev/null
    fi
fi
echo "$APP"
if [ "$OPEN" -eq 1 ]; then open "$APP"; fi
echo 'Build complete!'
