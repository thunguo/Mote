#!/usr/bin/env bash
set -euo pipefail

# Builds mote-ffi as an Apple XCFramework + UniFFI Swift bindings for iOS.
# Pass `--device-only` for fast physical iPhone iteration (skips simulator slice).

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

MODE="${1:-all}"

# Keep Rust and its native dependencies at the app's minimum OS, even with a newer SDK.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
export CFLAGS_aarch64_apple_ios="${CFLAGS_aarch64_apple_ios:--miphoneos-version-min=$IPHONEOS_DEPLOYMENT_TARGET}"

echo "==> Building mote-ffi for aarch64-apple-ios (release)..."
cargo build -p mote-ffi --release --target aarch64-apple-ios

if [[ "$MODE" != "--device-only" ]]; then
  echo "==> Building mote-ffi for aarch64-apple-ios-sim (release)..."
  cargo build -p mote-ffi --release --target aarch64-apple-ios-sim
fi

OUT_DIR="$ROOT_DIR/dist/ios"
HEADERS_DIR="$OUT_DIR/headers"
SWIFT_DIR="$ROOT_DIR/apps/ios/Generated"
mkdir -p "$HEADERS_DIR" "$SWIFT_DIR"

echo "==> Extracting UniFFI Swift bindings from host libmote_ffi.dylib..."
cargo build -p mote-ffi --release
cargo run -p mote-ffi --bin uniffi-bindgen -- generate \
  --library "$ROOT_DIR/target/release/libmote_ffi.dylib" \
  --language swift \
  --out-dir "$SWIFT_DIR"

mv -f "$SWIFT_DIR"/mote_ffiFFI.h "$HEADERS_DIR/"
mv -f "$SWIFT_DIR"/mote_ffiFFI.modulemap "$HEADERS_DIR/module.modulemap"

rm -rf "$OUT_DIR/MoteFFI.xcframework"
if [[ "$MODE" == "--device-only" ]]; then
  xcodebuild -create-xcframework \
    -library "$ROOT_DIR/target/aarch64-apple-ios/release/libmote_ffi.a" -headers "$HEADERS_DIR" \
    -output "$OUT_DIR/MoteFFI.xcframework"
else
  xcodebuild -create-xcframework \
    -library "$ROOT_DIR/target/aarch64-apple-ios/release/libmote_ffi.a" -headers "$HEADERS_DIR" \
    -library "$ROOT_DIR/target/aarch64-apple-ios-sim/release/libmote_ffi.a" -headers "$HEADERS_DIR" \
    -output "$OUT_DIR/MoteFFI.xcframework"
fi

echo "==> Built $OUT_DIR/MoteFFI.xcframework and Swift bindings in $SWIFT_DIR"
