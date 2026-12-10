#!/bin/bash
# Builds LazyRoom.app (and a zip to share) using only the Xcode Command Line Tools.
#   ./build.sh            build into ./build
#   ./build.sh install    also copy into /Applications
set -euo pipefail
cd "$(dirname "$0")"

echo "▸ Compiling (release)…"
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/LazyRoom"

APP=build/LazyRoom.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/LazyRoom"
cp Resources/Info.plist "$APP/Contents/Info.plist"

echo "▸ Drawing icon…"
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
"$BIN" --icon build/icon_1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d build/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "▸ Signing (ad-hoc, hardened runtime, sandboxed)…"
# Hardened runtime: no code injection, no unsigned libraries, no debugger attach.
# Entitlements: the App Sandbox, network access, and the saved-rooms folder only.
codesign --force --sign - --timestamp=none --options runtime \
  --entitlements Resources/LazyRoom.entitlements "$APP"
codesign --verify --strict "$APP"

echo "▸ Zipping for sharing…"
rm -f build/LazyRoom.zip
ditto -c -k --keepParent "$APP" build/LazyRoom.zip

if [[ "${1:-}" == "install" ]]; then
  rm -rf /Applications/LazyRoom.app
  cp -R "$APP" /Applications/
  echo "▸ Installed to /Applications/LazyRoom.app"
fi

echo "✓ Done: $APP  (share build/LazyRoom.zip with housemates)"
