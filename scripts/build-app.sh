#!/usr/bin/env bash
# Builds build/Tether.app. Usage: scripts/build-app.sh [--install]
#   --install   copy the app to /Applications and launch it
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
APP="build/Tether.app"

echo "→ Building ($CONFIG)…"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

echo "→ Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Tether" "$APP/Contents/MacOS/Tether"
cp Resources/Info.plist "$APP/Contents/Info.plist"; cp Resources/Tether.icns "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Frameworks"; ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"

# A stable signing identity keeps macOS permissions (screen, accessibility, full disk) across rebuilds.
IDENTITY="${TETHER_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')}"
if [ -n "$IDENTITY" ] && codesign --force --deep --sign "$IDENTITY" --timestamp=none "$APP" 2>/dev/null; then
  echo "→ Signed with: $IDENTITY"
else
  codesign --force --deep --sign - "$APP"
  echo "→ Signed ad-hoc (permissions will need re-granting after each rebuild)"
fi

if [ "${1:-}" = "--install" ]; then
  echo "→ Installing to /Applications…"
  pkill -x Tether 2>/dev/null || true
  rm -rf /Applications/Tether.app
  cp -R "$APP" /Applications/Tether.app
  # Started clean, as from Finder: nothing from this terminal (keys, tokens) goes along.
  env -i HOME="$HOME" USER="$USER" LOGNAME="$USER" SHELL="${SHELL:-/bin/zsh}" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin open /Applications/Tether.app
  echo "✓ Tether is running — look for the linked ovals in your menu bar."
else
  echo "✓ Built $APP  (run: open $APP)"
fi
