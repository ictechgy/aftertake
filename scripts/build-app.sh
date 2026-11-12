#!/bin/sh
# Build SongStudio.app into <repo>/build. Usage: scripts/build-app.sh [--open]
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
swift build -c release --package-path "$ROOT/app"
BIN="$(swift build -c release --package-path "$ROOT/app" --show-bin-path)/SongStudio"
APP="$ROOT/build/SongStudio.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SongStudio"
cp "$ROOT/app/Resources/"* "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>SongStudio</string>
  <key>CFBundleDisplayName</key><string>SongStudio</string>
  <key>CFBundleIdentifier</key><string>local.songstudio.app</string>
  <key>CFBundleExecutable</key><string>SongStudio</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
</dict></plist>
PLIST
# A stable identity keeps macOS privacy grants (Desktop folder access) across rebuilds; ad-hoc as fallback.
IDENTITY="${SONGSTUDIO_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')}"
codesign --force --sign "${IDENTITY:--}" "$APP" >/dev/null 2>&1 || codesign --force --sign - "$APP"
echo "$APP"
if [ "${1:-}" = "--open" ]; then open "$APP"; fi
