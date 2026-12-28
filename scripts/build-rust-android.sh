#!/usr/bin/env bash
set -euo pipefail

# Milestone 2 helper: builds Android arm64-v8a + x86_64 JNI .so with mandatory Android 15+ 16KB ELF alignment.
# Requires Android NDK + `cargo install cargo-ndk`.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

export RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384"

JNI_OUT="$ROOT_DIR/apps/android/app/src/main/jniLibs"
KOTLIN_OUT="$ROOT_DIR/apps/android/app/src/main/java"
mkdir -p "$JNI_OUT" "$KOTLIN_OUT"

cargo ndk -t arm64-v8a -t x86_64 -o "$JNI_OUT" build -p mote-ffi --release

cargo build -p mote-ffi --release
cargo run -p mote-ffi --bin uniffi-bindgen -- generate \
  --library "$ROOT_DIR/target/release/libmote_ffi.dylib" \
  --language kotlin \
  --out-dir "$KOTLIN_OUT"

echo "==> Built 16KB-aligned Android .so in $JNI_OUT and Kotlin bindings in $KOTLIN_OUT"
