#!/bin/bash
# Builds dist/Tandem.app, signed with your Apple Development identity if there is one.
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(swift build -c release 2>&1)" || { echo "$OUT" | grep "error" || echo "$OUT"; exit 1; }
BIN="$(swift build -c release --show-bin-path)/Tandem"
APP=dist/Tandem.app; rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/"; cp Info.plist "$APP/Contents/"; [ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/"
ID=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
codesign --force --sign "${ID:--}" --identifier com.tayseer.tandem.mac "$APP"
echo "Built $APP"
