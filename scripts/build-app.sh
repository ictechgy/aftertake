#!/bin/sh
# Build AfterTake.app into <repo>/build. Usage: scripts/build-app.sh [--open]
set -eu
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
# translations: collect the text the code uses into the String Catalog, warn about anything not translated yet,
# then compile one .lproj per language (Korean, the source, needs only the folder)
xcrun --find xcstringstool >/dev/null 2>&1 || { echo "xcstringstool not found: install Xcode" >&2; exit 1; }
"$ROOT/scripts/sync-strings.sh" >/dev/null
python3 "$ROOT/scripts/apply-translations.py" --check >/dev/null 2>"$ROOT/app/.build/translations.txt" || {
    echo "warning: some text is not translated (shown in Korean there): see app/.build/translations.txt" >&2; }
xcrun xcstringstool compile "$ROOT/app/Localizable.xcstrings" --output-directory "$APP/Contents/Resources" >/dev/null
mkdir -p "$APP/Contents/Resources/ko.lproj"
[ -s "$APP/Contents/Resources/ko.lproj/Localizable.strings" ] || \
    echo "/* Korean is the source language: the keys are the text. */" > "$APP/Contents/Resources/ko.lproj/Localizable.strings"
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
</dict></plist>
PLIST
# A stable identity keeps macOS privacy grants (Desktop folder access) across rebuilds; ad-hoc as fallback.
IDENTITY="${AFTERTAKE_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')}"
codesign --force --sign "${IDENTITY:--}" "$APP" >/dev/null 2>&1 || codesign --force --sign - "$APP"
echo "$APP"
if [ "${1:-}" = "--open" ]; then open "$APP"; fi
