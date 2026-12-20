#!/bin/sh
# Build AfterTake.app into <repo>/build. Usage: scripts/build-app.sh [--open] [--no-sync-strings]
set -eu
OPEN=0
SYNC=1
for arg in "$@"; do
    case "$arg" in
        --open) OPEN=1 ;;
        --no-sync-strings) SYNC=0 ;;
        *) echo "usage: build-app.sh [--open] [--no-sync-strings]" >&2; exit 2 ;;
    esac
done
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
swift build -c release --package-path "$ROOT/app"
BIN="$(swift build -c release --package-path "$ROOT/app" --show-bin-path)/AfterTake"
APP="$ROOT/build/AfterTake.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AfterTake"
# the app icon is drawn in code (scripts/make-icon.swift); draw it if it is missing
[ -f "$ROOT/app/Resources/AppIcon.icns" ] || swift "$ROOT/scripts/make-icon.swift" >/dev/null
[ -d "$ROOT/app/Resources" ] && cp -R "$ROOT/app/Resources/." "$APP/Contents/Resources/"
for doc in LICENSE THIRD_PARTY_NOTICES.md; do
    [ -f "$ROOT/$doc" ] && cp "$ROOT/$doc" "$APP/Contents/Resources/$doc"
done
# translations: collect the text the code uses into the String Catalog, warn about anything not translated yet,
# then compile one .lproj per language (Korean, the source, needs only the folder)
xcrun --find xcstringstool >/dev/null 2>&1 || { echo "xcstringstool not found: install Xcode" >&2; exit 1; }
if [ "$SYNC" -eq 1 ]; then
    "$ROOT/scripts/sync-strings.sh" >/dev/null
fi
python3 -B "$ROOT/scripts/apply-translations.py" --check >/dev/null 2>"$ROOT/app/.build/translations.txt" || {
    echo "warning: some text is not translated (shown in Korean there): see app/.build/translations.txt" >&2; }
xcrun xcstringstool compile "$ROOT/app/Localizable.xcstrings" --output-directory "$APP/Contents/Resources" >/dev/null
mkdir -p "$APP/Contents/Resources/ko.lproj"
[ -s "$APP/Contents/Resources/ko.lproj/Localizable.strings" ] || \
    echo "/* Korean is the source language: the keys are the text. */" > "$APP/Contents/Resources/ko.lproj/Localizable.strings"
# the permission prompts in each language (Info.plist holds the English, CFBundleDevelopmentRegion en)
write_infoplist_strings() {   # <lproj> <local network text> <microphone text>
    mkdir -p "$APP/Contents/Resources/$1.lproj"
    printf '"NSLocalNetworkUsageDescription" = "%s";\n"NSMicrophoneUsageDescription" = "%s";\n' "$2" "$3" \
        > "$APP/Contents/Resources/$1.lproj/InfoPlist.strings"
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
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>AfterTake</string>
  <key>CFBundleDisplayName</key><string>AfterTake</string>
  <key>CFBundleIdentifier</key><string>local.aftertake.app</string>
  <key>CFBundleExecutable</key><string>AfterTake</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>ko</string><string>en</string><string>ja</string><string>zh-Hans</string></array>
  <key>NSLocalNetworkUsageDescription</key><string>AfterTake needs network access to sync songs, markers and fixes live with the AfterTake iPhone app over Tailscale.</string>
  <key>NSMicrophoneUsageDescription</key><string>AfterTake needs the microphone to record your voice or an instrument into a beat.</string>
  <key>NSBonjourServices</key><array><string>_aftertake._tcp</string></array>
</dict></plist>
PLIST
# A stable identity keeps macOS privacy grants (Desktop folder access) across rebuilds; ad-hoc as fallback.
IDENTITY="${AFTERTAKE_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')}"
if [ -n "$IDENTITY" ] && codesign --force --sign "$IDENTITY" "$APP" >/dev/null 2>&1; then
    :
else
    echo "note: signed ad-hoc (no Apple Development identity found)" >&2
    codesign --force --sign - "$APP" >/dev/null
fi
echo "$APP"
if [ "$OPEN" -eq 1 ]; then open "$APP"; fi
echo 'Build complete!'
