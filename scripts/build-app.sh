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
#   while the iPhone app is not released), AFTERTAKE_SPARKLE_FEED_URL + AFTERTAKE_SPARKLE_PUBLIC_KEY (both, or neither:
#   the https appcast and the Base64 EdDSA public key from scripts/make-appcast.sh --init-key; with both, Info.plist gets
#   SUFeedURL, SUPublicEDKey, a daily automatic check and SUEnableSystemProfile false; without them the app's
#   업데이트 확인… opens the releases page and Sparkle never starts)
# Sparkle.framework (MIT) is always embedded in Contents/Frameworks and signed inside out before the app.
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
SPARKLE_FEED_URL="${AFTERTAKE_SPARKLE_FEED_URL:-}"
SPARKLE_PUBLIC_KEY="${AFTERTAKE_SPARKLE_PUBLIC_KEY:-}"
# Sparkle's documentation example; a bundle carrying it was never given the real key
SPARKLE_PLACEHOLDER_KEY="pfIShU4dEXqPd5ObYNfDBiQWcXozk7estwzTnF9BamQ="
if [ -n "$SPARKLE_PUBLIC_KEY" ] && [ -z "$SPARKLE_FEED_URL" ]; then
    echo "AFTERTAKE_SPARKLE_PUBLIC_KEY needs AFTERTAKE_SPARKLE_FEED_URL too" >&2; exit 2
fi
if [ -n "$SPARKLE_PUBLIC_KEY" ]; then
    case "$SPARKLE_FEED_URL" in
        https://?*) ;;
        *) echo "AFTERTAKE_SPARKLE_FEED_URL must be an https URL: $SPARKLE_FEED_URL" >&2; exit 2 ;;
    esac
    case "$SPARKLE_FEED_URL" in
        *[!A-Za-z0-9._~:/?#@%=+,-]*) echo "AFTERTAKE_SPARKLE_FEED_URL has characters a plist cannot take as they are" >&2; exit 2 ;;
    esac
    # Base64 (standard alphabet, padded) for exactly 32 bytes, not the documented placeholder, not one byte repeated
    if [ "${#SPARKLE_PUBLIC_KEY}" -ne 44 ] || [ "$SPARKLE_PUBLIC_KEY" = "$SPARKLE_PLACEHOLDER_KEY" ] \
        || ! printf '%s' "$SPARKLE_PUBLIC_KEY" | grep -Eq '^[A-Za-z0-9+/]{43}=$' \
        || [ "$(printf '%s' "$SPARKLE_PUBLIC_KEY" | base64 --decode 2>/dev/null | wc -c | tr -d ' ')" != 32 ] \
        || [ "$(printf '%s' "$SPARKLE_PUBLIC_KEY" | base64 --decode 2>/dev/null | od -An -v -tx1 | tr -s ' \n' '\n' | grep . | sort -u | wc -l | tr -d ' ')" -lt 2 ]; then
        echo "AFTERTAKE_SPARKLE_PUBLIC_KEY is not a 32-byte Base64 EdDSA public key (scripts/make-appcast.sh --init-key prints it)" >&2
        exit 2
    fi
fi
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
EXE="$APP/Contents/MacOS/AfterTake"
# Sparkle 2 (MIT): SwiftPM links AfterTake against @rpath/Sparkle.framework/Versions/B/Sparkle. The bundle carries the
# framework in Contents/Frameworks and finds it there through @executable_path/../Frameworks, never in a build folder.
BIN_DIR="$(dirname "$BIN")"
SPARKLE_SRC=""
for cand in "$BIN_DIR/Sparkle.framework" "$BIN_DIR/PackageFrameworks/Sparkle.framework" \
    "$ROOT/app/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"; do
    if [ -f "$cand/Versions/B/Sparkle" ]; then SPARKLE_SRC="$cand"; break; fi
done
[ -n "$SPARKLE_SRC" ] || { echo "Sparkle.framework not found next to $BIN (swift package resolve)" >&2; exit 1; }
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_SRC" "$APP/Contents/Frameworks/Sparkle.framework"
SPARKLE_FW="$APP/Contents/Frameworks/Sparkle.framework"
# inside out: the XPC services, the installer tool and app, then the framework itself
SPARKLE_PARTS="Versions/B/XPCServices/Downloader.xpc Versions/B/XPCServices/Installer.xpc Versions/B/Autoupdate Versions/B/Updater.app"
for part in Versions/B/Sparkle $SPARKLE_PARTS; do
    [ -e "$SPARKLE_FW/$part" ] || { echo "Sparkle.framework has no $part" >&2; exit 1; }
done
rpaths() { otool -l "$1" | sed -n 's/^ *path \(.*\) (offset [0-9]*)$/\1/p'; }
otool -L "$EXE" | grep -q '@rpath/Sparkle.framework/Versions/B/Sparkle ' || {
    echo "AfterTake does not link @rpath/Sparkle.framework/Versions/B/Sparkle" >&2; exit 1; }
# drop the search paths that point into this checkout, so the shipped app can never load a build folder's copy
rpaths "$EXE" | while IFS= read -r rp; do
    case "$rp" in
        "$ROOT"/*|*/.build/*) install_name_tool -delete_rpath "$rp" "$EXE" 2>/dev/null ;;
    esac
done
rpaths "$EXE" | grep -qx '@executable_path/../Frameworks' || \
    install_name_tool -add_rpath '@executable_path/../Frameworks' "$EXE" 2>/dev/null
rpaths "$EXE" | grep -qx '@executable_path/../Frameworks' || { echo "could not add the Frameworks rpath" >&2; exit 1; }
if rpaths "$EXE" | grep -q -e "$ROOT" -e '/\.build/'; then
    echo "AfterTake still searches the build folder for frameworks" >&2; exit 1
fi
# sign_sparkle <identity> [codesign options...]: each part, then the framework (no entitlements of the app's)
sign_sparkle() {
    sp_id="$1"; shift
    for part in $SPARKLE_PARTS; do
        codesign --force "$@" --sign "$sp_id" "$SPARKLE_FW/$part" || return 1
    done
    codesign --force "$@" --sign "$sp_id" "$SPARKLE_FW" || return 1
}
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
# Sparkle: only with both a feed and a valid key (checked above); otherwise nothing, and the app never starts Sparkle
SPARKLE_KEYS=""
if [ -n "$SPARKLE_PUBLIC_KEY" ]; then
    SPARKLE_KEYS="<key>SUFeedURL</key><string>$SPARKLE_FEED_URL</string>
  <key>SUPublicEDKey</key><string>$SPARKLE_PUBLIC_KEY</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  <key>SUEnableSystemProfile</key><false/>"
fi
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
  $SPARKLE_KEYS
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
    sign_sparkle "$IDENTITY" --options runtime --timestamp || { echo "could not sign Sparkle.framework" >&2; exit 1; }
    codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$APP"
    codesign --verify --strict --verbose=2 "$APP"
else
    # A stable identity keeps macOS privacy grants (Desktop folder access) across rebuilds; ad-hoc as fallback.
    IDENTITY="${AFTERTAKE_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')}"
    if [ -n "$IDENTITY" ] && sign_sparkle "$IDENTITY" >/dev/null 2>&1 \
        && codesign --force --sign "$IDENTITY" "$APP" >/dev/null 2>&1; then
        :
    else
        echo "note: signed ad-hoc (no Apple Development identity found)" >&2
        sign_sparkle - >/dev/null 2>&1 || { echo "could not sign Sparkle.framework" >&2; exit 1; }
        codesign --force --sign - "$APP" >/dev/null
    fi
fi
codesign --verify --deep --strict "$APP" >/dev/null 2>&1 || {
    codesign --verify --deep --strict --verbose=2 "$APP" >&2; echo "the app's signature does not verify" >&2; exit 1; }
otool -L "$EXE" | grep -q '@rpath/Sparkle.framework/Versions/B/Sparkle ' || { echo "Sparkle link changed" >&2; exit 1; }
echo "$APP"
if [ "$OPEN" -eq 1 ]; then open "$APP"; fi
echo 'Build complete!'
