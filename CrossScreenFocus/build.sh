#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/CrossScreenFocus.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

clang -O2 -Wall -Wextra -fobjc-arc -arch arm64 \
  "$DIR/CrossScreenFocus.m" \
  -o "$APP/Contents/MacOS/CrossScreenFocus" \
  -framework AppKit -framework ApplicationServices -framework CoreGraphics

cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
codesign --verify --verbose "$APP"

echo "Built: $APP"
