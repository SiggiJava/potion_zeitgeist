#!/bin/bash
# Builds the starter app for macOS: dist/Potion Zeitgeist.app and, for
# downloading, dist/Potion-Zeitgeist-Mac.zip. Needs a Mac (osacompile, sips,
# iconutil, codesign, ditto); CI builds it on a macOS runner
# (.github/workflows/ci.yml, job mac-starter).
#
# Usage: macos/build-starter.sh [VERSION]
#
# The app is signed ad hoc only, not with an Apple Developer ID, so macOS asks
# once before the first start (see README, "Mac starter app").
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-0.0.0}"
DIST="$ROOT/dist"
APP="$DIST/Potion Zeitgeist.app"
ZIP="$DIST/Potion-Zeitgeist-Mac.zip"
RES="$APP/Contents/Resources"
PLIST="$APP/Contents/Info.plist"

rm -rf "$APP" "$ZIP"
mkdir -p "$DIST"

# The AppleScript applet: a native program for Apple Silicon and Intel that
# runs the script. (An app whose program is a shell script would make Macs
# with Apple Silicon ask to install Rosetta.)
osacompile -o "$APP" "$ROOT/macos/starter/Potion Zeitgeist.applescript"

install -m 755 "$ROOT/macos/starter/potion-zeitgeist.sh" "$RES/potion-zeitgeist.sh"
# The same docker-compose.yml as every other Docker installation.
install -m 644 "$ROOT/docker-compose.yml" "$RES/docker-compose.yml"

# Icon: from the 1024 px PNG, in all sizes macOS uses.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$ROOT/macos/starter/AppIcon.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$ROOT/macos/starter/AppIcon.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RES/applet.icns"
# Newer applets also carry the script icon in an asset catalog; drop it, so
# the icon above is used.
rm -f "$RES/Assets.car"
plutil -remove CFBundleIconName "$PLIST" 2>/dev/null || true
plutil -replace CFBundleIconFile -string applet "$PLIST"

plutil -replace CFBundleIdentifier -string io.github.siggijava.potion-zeitgeist.starter "$PLIST"
plutil -replace CFBundleName -string "Potion Zeitgeist" "$PLIST"
plutil -replace CFBundleDisplayName -string "Potion Zeitgeist" "$PLIST"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -replace CFBundleVersion -string "$VERSION" "$PLIST"
plutil -lint "$PLIST"

# Changing the bundle broke the applet's signature: sign it again, ad hoc.
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
echo "Built $APP ($VERSION) and $ZIP"
