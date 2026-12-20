#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-0.6.0}"
PKG_ID="io.github.mrfox1230.ue5-d3dmetal-apple7"
OUT_DIR="$ROOT_DIR/build"
STAGE_DIR="$OUT_DIR/pkg-stage"
SCRIPTS_DIR="$OUT_DIR/pkg-scripts"
OUT_PKG="$OUT_DIR/UE5-D3DMetal-Apple7.pkg"
OUT_ZIP="$OUT_DIR/UE5-D3DMetal-Apple7-macOS.zip"
ZIP_STAGE="$OUT_DIR/zip-stage"

if [[ ! -f "$ROOT_DIR/ue5-d3dmetal-apple7.dylib" ]]; then
  echo "Building ue5-d3dmetal-apple7.dylib..."
  (cd "$ROOT_DIR" && make all)
fi

rm -rf "$STAGE_DIR" "$SCRIPTS_DIR" "$ZIP_STAGE" "$OUT_PKG" "$OUT_ZIP"
mkdir -p "$STAGE_DIR/Library/Application Support/ue5-d3dmetal-apple7" "$SCRIPTS_DIR" "$ZIP_STAGE"

cp -f "$ROOT_DIR/ue5-d3dmetal-apple7.dylib" "$STAGE_DIR/Library/Application Support/ue5-d3dmetal-apple7/"
cp -f "$ROOT_DIR/88-ue5-d3dmetal-apple7.conf" "$STAGE_DIR/Library/Application Support/ue5-d3dmetal-apple7/"

cat > "$SCRIPTS_DIR/postinstall" <<'EOF'
#!/bin/bash
set -euo pipefail

SRC_DIR="/Library/Application Support/ue5-d3dmetal-apple7"
CONSOLE_USER="$(stat -f%Su /dev/console || true)"

if [[ -n "$CONSOLE_USER" && "$CONSOLE_USER" != "root" && "$CONSOLE_USER" != "loginwindow" ]]; then
  USER_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
  if [[ -n "$USER_HOME" && -d "$USER_HOME" ]]; then
    DEST_DIR="$USER_HOME/Library/Application Support/notproton/plugins"
    mkdir -p "$DEST_DIR"
    cp -f "$SRC_DIR/ue5-d3dmetal-apple7.dylib" "$DEST_DIR/ue5-d3dmetal-apple7.dylib"
    cp -f "$SRC_DIR/88-ue5-d3dmetal-apple7.conf" "$DEST_DIR/88-ue5-d3dmetal-apple7.conf"
    chown -R "$CONSOLE_USER" "$USER_HOME/Library/Application Support/notproton"
    chmod +x "$DEST_DIR/ue5-d3dmetal-apple7.dylib"

    if pgrep -x "steam_osx" >/dev/null 2>&1; then
      su - "$CONSOLE_USER" -c 'osascript -e "tell application \"Steam\" to quit"' 2>/dev/null || killall steam_osx 2>/dev/null || true
      for _ in $(seq 1 15); do
        if ! pgrep -x "steam_osx" >/dev/null 2>&1; then
          break
        fi
        sleep 1
      done
      su - "$CONSOLE_USER" -c 'open -a "Steam"' 2>/dev/null || true
    fi
  fi
fi

exit 0
EOF
chmod +x "$SCRIPTS_DIR/postinstall"

pkgbuild \
  --root "$STAGE_DIR" \
  --scripts "$SCRIPTS_DIR" \
  --identifier "$PKG_ID" \
  --version "$VERSION" \
  --install-location "/" \
  "$OUT_PKG"

# Build macOS zip matching re-engine-apple7-bridge release structure
cp -f "$ROOT_DIR/ue5-d3dmetal-apple7.dylib" "$ZIP_STAGE/"
cp -f "$ROOT_DIR/88-ue5-d3dmetal-apple7.conf" "$ZIP_STAGE/"
cp -f "$ROOT_DIR/Install.command" "$ZIP_STAGE/"
cp -f "$ROOT_DIR/Uninstall.command" "$ZIP_STAGE/"
cp -f "$ROOT_DIR/README.md" "$ZIP_STAGE/"
(cd "$ZIP_STAGE" && zip -qr "$OUT_ZIP" .)

echo "Built package: $OUT_PKG"
echo "Built archive: $OUT_ZIP"
