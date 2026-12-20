#!/bin/bash
set -euo pipefail

PLUGIN_DIR="$HOME/Library/Application Support/notproton/plugins"
CACHE_DIR="$HOME/Library/Caches/ue5-d3dmetal-apple7"

echo "=== UE5 D3DMetal Apple7 Bridge — Uninstaller ==="

rm -f "$PLUGIN_DIR/ue5-d3dmetal-apple7.dylib"
rm -f "$PLUGIN_DIR/88-ue5-d3dmetal-apple7.conf"
rm -rf "$CACHE_DIR"

echo "Removed plugin files and shader cache."

# Restart Steam if it is currently running
if pgrep -x "steam_osx" >/dev/null 2>&1; then
  echo ""
  echo "Restarting Steam to reload NotProton plugins..."
  osascript -e 'tell application "Steam" to quit' 2>/dev/null || killall steam_osx 2>/dev/null || true
  for _ in $(seq 1 15); do
    if ! pgrep -x "steam_osx" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  open -a "Steam" 2>/dev/null || true
fi

echo ""
echo "Uninstall complete."
read -n 1 -s -r -p "Press any key to close..."
echo ""
