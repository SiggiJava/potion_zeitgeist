#!/usr/bin/env bash
# Compiles the launcher of the Mac app (macos/app/Sources, Swift and AppKit)
# for Apple silicon and Intel into one universal program.
#
# Usage: macos/build-launcher.sh OUTPUT   (e.g. dist/launcher)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${1:?usage: $0 OUTPUT}"
MINIMUM_MACOS=15.0

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$(dirname "$OUTPUT")"
for arch in arm64 x86_64; do
  xcrun swiftc -swift-version 5 -O \
    -target "$arch-apple-macos$MINIMUM_MACOS" \
    -o "$work/launcher-$arch" \
    "$ROOT"/macos/app/Sources/*.swift
done
lipo -create "$work/launcher-arm64" "$work/launcher-x86_64" -output "$OUTPUT"
lipo -archs "$OUTPUT"
