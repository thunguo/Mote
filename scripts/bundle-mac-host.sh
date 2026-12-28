#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/dist/macos/Mote.app"
BIN_SRC="$ROOT_DIR/apps/mac-host/.build/direct/MoteHostApp"
DYLIB_SRC="$ROOT_DIR/target/release/libmote_ffi.dylib"

if [[ ! -f "$DYLIB_SRC" ]]; then
  DYLIB_SRC="$ROOT_DIR/target/debug/libmote_ffi.dylib"
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Frameworks" "$APP_DIR/Contents/Resources"
cp "$ROOT_DIR/apps/mac-host/Resources/Mote.icns" \
   "$ROOT_DIR/apps/mac-host/Resources/"Mote{Menu,Idle}Template{,@2x}.png "$APP_DIR/Contents/Resources/"

cp -f "$BIN_SRC" "$APP_DIR/Contents/MacOS/Mote"
cp -f "$DYLIB_SRC" "$APP_DIR/Contents/Frameworks/libmote_ffi.dylib"

# Rust can embed an absolute Cargo build path in the Mach-O load command.
# Pin this executable to its bundled copy even when target/ still exists.
EXE="$APP_DIR/Contents/MacOS/Mote"
FFI_LOAD="$(otool -L "$EXE" | awk '/libmote_ffi[.]dylib / { sub(/^[[:space:]]+/, ""); sub(/ [(]compatibility version.*/, ""); print }')"
if [[ -n "$FFI_LOAD" ]]; then
  install_name_tool -change "$FFI_LOAD" "@executable_path/../Frameworks/libmote_ffi.dylib" "$EXE"
fi

cat > "$APP_DIR/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Mote</string>
    <key>CFBundleExecutable</key>
    <string>Mote</string>
    <key>CFBundleIconFile</key>
    <string>Mote.icns</string>
    <key>CFBundleIdentifier</key>
    <string>app.mote.host</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Mote</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.2</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Mote discovers and connects directly to your phone on the local Wi-Fi network for ultra-low latency.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_iroh._udp</string>
    </array>
</dict>
</plist>
EOF

# Prefer a real Apple Development / Developer ID identity so macOS TCC permissions
# (Screen Recording & Accessibility) persist across rebuilds instead of breaking on every CDHash change.
SIGN_ID="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}')"
if [[ -n "$SIGN_ID" ]]; then
  echo "==> Signing Mote.app with persistent identity: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" --identifier "app.mote.host" "$APP_DIR"
else
  echo "==> No Apple Development certificate found; falling back to ad-hoc signing"
  codesign --force --deep --sign - --identifier "app.mote.host" "$APP_DIR"
fi

echo "==> Packaged $APP_DIR"
