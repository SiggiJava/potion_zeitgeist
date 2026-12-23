#!/usr/bin/env bash
# Builds "Potion Zeitgeist.app" and its download zip from the runtimes of
# both architectures (macos/build-runtime.sh, run on an Apple silicon and on
# an Intel Mac): joins them into one universal runtime, compiles the launcher
# (macos/build-launcher.sh) and signs everything ad hoc.
#
# Usage: macos/build-app.sh RUNTIME_ARM64.tar.gz RUNTIME_X86_64.tar.gz [BUILD_NUMBER]
#   -> dist/Potion Zeitgeist.app and dist/Potion-Zeitgeist-Mac.zip
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARM_TAR="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
X86_TAR="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
BUILD_NUMBER="${3:-1}"
TOOL="$ROOT/macos/runtime_tool.py"
DIST="$ROOT/dist"
WORK="$ROOT/_build/macos-app"
APP="$DIST/Potion Zeitgeist.app"
ZIP="$DIST/Potion-Zeitgeist-Mac.zip"

VERSION="$(sed -n 's/^ *version: "\([^"]*\)",$/\1/p' "$ROOT/mix.exs" | head -n 1)"
COMMIT="$(git -C "$ROOT" rev-parse --short=12 HEAD)"
# The launcher copies the runtime out of the app once per build ID.
BUILD_ID="$VERSION-$BUILD_NUMBER-$COMMIT"

step() {
  echo
  echo "==> $*"
}

rm -rf "$WORK" "$APP" "$ZIP"
mkdir -p "$WORK/arm64" "$WORK/x86_64" "$DIST"

step "Universal runtime"
tar -xzf "$ARM_TAR" -C "$WORK/arm64"
tar -xzf "$X86_TAR" -C "$WORK/x86_64"
python3 "$TOOL" combine "$WORK/arm64" "$WORK/x86_64" "$WORK/runtime"

step "Launcher"
"$ROOT/macos/build-launcher.sh" "$WORK/launcher"

step "App bundle"
contents="$APP/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$WORK/launcher" "$contents/MacOS/Potion Zeitgeist"
sed -e "s/@VERSION@/$VERSION/" -e "s/@BUILD@/$BUILD_NUMBER/" "$ROOT/macos/app/Info.plist" >"$contents/Info.plist"
plutil -lint "$contents/Info.plist"
printf 'APPL????' >"$contents/PkgInfo"

# Icon in all sizes macOS asks for.
iconset="$WORK/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$ROOT/macos/app/AppIcon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$ROOT/macos/app/AppIcon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"

# With these folders macOS shows its own texts in the app (menus, file
# dialogs) in German or English, matching the launcher's texts.
for lang in de en; do
  mkdir -p "$contents/Resources/$lang.lproj"
  printf '"CFBundleDisplayName" = "Potion Zeitgeist";\n' >"$contents/Resources/$lang.lproj/InfoPlist.strings"
done

ditto "$WORK/runtime" "$contents/Resources/runtime"
echo "$BUILD_ID" >"$contents/Resources/runtime/build-id"

step "Signing (ad hoc)"
xattr -cr "$APP"
python3 "$TOOL" sign "$contents/Resources/runtime"
python3 "$TOOL" check "$contents/Resources/runtime" --archs arm64,x86_64 --minos 15.0
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

step "Zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
du -sh "$APP" "$ZIP"
echo "Built $APP ($BUILD_ID)"
