#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$HOME/Library/Application Support/notproton/plugins"
DYLIB_NAME="ue5-d3dmetal-apple7.dylib"
CONF_NAME="88-ue5-d3dmetal-apple7.conf"
REPO="MRFOX1230/ue5-d3dmetal-apple7"
ZIP_NAME="UE5-D3DMetal-Apple7-macOS.zip"

echo "=== UE5 D3DMetal Apple7 Bridge — Installer ==="
mkdir -p "$PLUGIN_DIR"

if [[ -f "$SCRIPT_DIR/$DYLIB_NAME" && -f "$SCRIPT_DIR/$CONF_NAME" ]]; then
  echo "Installing local prebuilt plugin..."
  cp -f "$SCRIPT_DIR/$DYLIB_NAME" "$PLUGIN_DIR/$DYLIB_NAME"
  cp -f "$SCRIPT_DIR/$CONF_NAME" "$PLUGIN_DIR/$CONF_NAME"
elif [[ -f "$SCRIPT_DIR/notproton/plugins/$CONF_NAME" && -f "$SCRIPT_DIR/$DYLIB_NAME" ]]; then
  echo "Installing local prebuilt plugin..."
  cp -f "$SCRIPT_DIR/$DYLIB_NAME" "$PLUGIN_DIR/$DYLIB_NAME"
  cp -f "$SCRIPT_DIR/notproton/plugins/$CONF_NAME" "$PLUGIN_DIR/$CONF_NAME"
elif [[ -f "$SCRIPT_DIR/src/ue5_d3dmetal_apple7.mm" && -f "$SCRIPT_DIR/Makefile" ]] && command -v clang++ >/dev/null 2>&1; then
  echo "Building from source and installing..."
  (cd "$SCRIPT_DIR" && make all install)
else
  echo "Downloading latest release from github.com/$REPO..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  curl -fL "https://github.com/$REPO/releases/latest/download/$ZIP_NAME" -o "$TMP_DIR/$ZIP_NAME"
  unzip -qo "$TMP_DIR/$ZIP_NAME" -d "$TMP_DIR/extract"
  cp -f "$TMP_DIR/extract/$DYLIB_NAME" "$PLUGIN_DIR/$DYLIB_NAME"
  cp -f "$TMP_DIR/extract/$CONF_NAME" "$PLUGIN_DIR/$CONF_NAME"
fi

xattr -d com.apple.quarantine "$PLUGIN_DIR/$DYLIB_NAME" 2>/dev/null || true
chmod +x "$PLUGIN_DIR/$DYLIB_NAME"

echo ""
echo "Installed successfully to:"
echo "  $PLUGIN_DIR/$DYLIB_NAME"
echo "  $PLUGIN_DIR/$CONF_NAME"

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
read -n 1 -s -r -p "Press any key to close..."
echo ""
