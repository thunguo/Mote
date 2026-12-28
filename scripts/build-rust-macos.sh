#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

PROFILE="${1:-debug}"
if [[ "$PROFILE" == "release" ]]; then
  CARGO_FLAG="--release"
  TARGET_DIR="$ROOT_DIR/target/release"
else
  CARGO_FLAG=""
  TARGET_DIR="$ROOT_DIR/target/debug"
fi

echo "==> Building mote-ffi ($PROFILE)..."
cargo build -p mote-ffi $CARGO_FLAG

DYLIB="$TARGET_DIR/libmote_ffi.dylib"
STATICLIB="$TARGET_DIR/libmote_ffi.a"

OUT_SWIFT="$ROOT_DIR/apps/mac-host/Sources/MoteFFIBindings"
OUT_C="$ROOT_DIR/apps/mac-host/Sources/CMoteFFI"
OUT_KOTLIN="$ROOT_DIR/apps/android/generated-uniffi"

mkdir -p "$OUT_SWIFT" "$OUT_C" "$OUT_KOTLIN"

echo "==> Generating Swift UniFFI bindings..."
cargo run -p mote-ffi --bin uniffi-bindgen -- generate \
  --library "$DYLIB" \
  --language swift \
  --out-dir "$OUT_SWIFT"

# Move C header & modulemap into the dedicated CMoteFFI C target for SwiftPM.
# UniFFI emits trailing whitespace on callback declarations and blank
# checksum lines. Keep regeneration of the tracked header deterministic.
sed -i '' 's/[[:blank:]]*$//' "$OUT_SWIFT"/mote_ffiFFI.h
mv -f "$OUT_SWIFT"/mote_ffiFFI.h "$OUT_C"/
mv -f "$OUT_SWIFT"/mote_ffiFFI.modulemap "$OUT_C"/module.modulemap
cp -f "$STATICLIB" "$OUT_C/libmote_ffi.a"

echo "==> Generating Kotlin UniFFI bindings (ready for Milestone 2 Android)..."
cargo run -p mote-ffi --bin uniffi-bindgen -- generate \
  --library "$DYLIB" \
  --language kotlin \
  --out-dir "$OUT_KOTLIN"

echo "==> Done! Swift bindings in $OUT_SWIFT, static lib in $OUT_C"
