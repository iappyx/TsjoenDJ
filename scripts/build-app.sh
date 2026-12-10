#!/bin/bash
# Builds build/Tsjoen DJ.app. Usage: scripts/build-app.sh [debug|release] [--run]
#
# VERSION overrides the version in Info.plist; the release workflow sets it from the tag.
# RELEASE=1 leaves out the test harness (TSJOEN_SCRIPT) where it is present, as the release workflow
# does for the published app.
set -euo pipefail
source "$(dirname "$0")/env.sh"
CONFIG="${1:-release}"
# The engine is always optimised: an unoptimised audio thread cannot keep up.
"$ROOT/scripts/build-core.sh" release

cd "$ROOT/macos"
# SwiftPM does not notice a new static library by itself.
if [ Generated/libtsjoen_ffi.a -nt ".build/linked-$CONFIG" ]; then touch Package.swift; fi
SWIFT_FLAGS=""
if [ "${RELEASE:-0}" = "1" ]; then SWIFT_FLAGS="-Xswiftc -DTSJOEN_NO_HARNESS"; fi
# shellcheck disable=SC2086
swift build -c "$CONFIG" $SWIFT_FLAGS
touch ".build/linked-$CONFIG"
# shellcheck disable=SC2086
BIN="$(swift build -c "$CONFIG" $SWIFT_FLAGS --show-bin-path)"

APP="$ROOT/build/Tsjoen DJ.app"
# Put together next to the app and then copied over it. The app itself is never deleted: tools that
# clean up after deleted apps might throw away the library with it.
NEW="$ROOT/build/.new"
rm -rf "$NEW"
mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Helpers" "$NEW/Contents/Resources"
cp "$BIN/Tsjoen" "$NEW/Contents/MacOS/Tsjoen"
cp "$BIN/TsjoenWorker" "$NEW/Contents/Helpers/tsjoen-worker"
cp Generated/tsjoen-engine "$NEW/Contents/Helpers/tsjoen-engine"
cp Resources/Info.plist "$NEW/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] || "$ROOT/scripts/make-icon.sh"
cp Resources/AppIcon.icns "$NEW/Contents/Resources/"
cp "$ROOT/LICENSE" "$NEW/Contents/Resources/LICENSE.txt"
[ -f "$ROOT/THIRD_PARTY_NOTICES.md" ] && cp "$ROOT/THIRD_PARTY_NOTICES.md" "$NEW/Contents/Resources/"
if [ -n "${VERSION:-}" ]; then
  for key in CFBundleShortVersionString CFBundleVersion; do
    /usr/libexec/PlistBuddy -c "Set :$key ${VERSION#v}" "$NEW/Contents/Info.plist"
  done
fi
if [ "$CONFIG" = "release" ]; then
  # The symbol table carries build paths, which name whoever built the app.
  strip -S "$NEW/Contents/MacOS/Tsjoen" "$NEW/Contents/Helpers/"*
fi
mkdir -p "$APP"
rsync -a --delete "$NEW/" "$APP/"
rm -rf "$NEW"
# Signed ad hoc, inside out, with the hardened runtime. Only the microphone is asked for, by the app
# and by the engine, which opens the input. Everything the app loads comes with macOS.
ENTITLEMENTS="$ROOT/macos/Resources/Tsjoen.entitlements"
codesign --force --sign - --options runtime "$APP/Contents/Helpers/tsjoen-worker"
codesign --force --sign - --options runtime --entitlements "$ENTITLEMENTS" "$APP/Contents/Helpers/tsjoen-engine"
codesign --force --sign - --options runtime --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP"
if [ "${2:-}" = "--run" ]; then open "$APP"; fi
