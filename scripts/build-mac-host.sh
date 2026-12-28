#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MAC_DIR="$ROOT_DIR/apps/mac-host"
BUILD_DIR="$MAC_DIR/.build/direct"
PROFILE="${1:-debug}"

if [[ "$PROFILE" == "release" ]]; then
  RUST_TARGET_DIR="$ROOT_DIR/target/release"
  SWIFT_OPT="-O"
else
  RUST_TARGET_DIR="$ROOT_DIR/target/debug"
  SWIFT_OPT="-Onone"
fi

if [[ ! -f "$MAC_DIR/Sources/MoteFFIBindings/mote_ffi.swift" ]]; then
  echo "==> Missing UniFFI Swift bindings; running build-rust-macos.sh first..."
  "$ROOT_DIR/scripts/build-rust-macos.sh" "$PROFILE"
fi

mkdir -p "$BUILD_DIR"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
TARGET_TRIPLE="arm64-apple-macosx14.2"
COMMON_FLAGS=(-sdk "$SDK_PATH" -target "$TARGET_TRIPLE" $SWIFT_OPT)

echo "==> [1/6] Compiling MoteFFIBindings..."
swiftc "${COMMON_FLAGS[@]}" \
  -swift-version 5 \
  -parse-as-library \
  -emit-module -emit-object \
  -module-name MoteFFIBindings \
  -I "$MAC_DIR/Sources/CMoteFFI" \
  -emit-module-path "$BUILD_DIR/MoteFFIBindings.swiftmodule" \
  -o "$BUILD_DIR/MoteFFIBindings.o" \
  "$MAC_DIR/Sources/MoteFFIBindings/mote_ffi.swift"

echo "==> [2/6] Compiling CaptureEngine..."
swiftc "${COMMON_FLAGS[@]}" \
  -parse-as-library -whole-module-optimization \
  -emit-module -emit-object \
  -module-name CaptureEngine \
  -emit-module-path "$BUILD_DIR/CaptureEngine.swiftmodule" \
  -o "$BUILD_DIR/CaptureEngine.o" \
  "$MAC_DIR/Sources/CaptureEngine/VideoEncoder.swift" \
  "$MAC_DIR/Sources/CaptureEngine/VideoDecoder.swift" \
  "$MAC_DIR/Sources/CaptureEngine/ScreenCaptureManager.swift" \
  "$MAC_DIR/Sources/CaptureEngine/AudioTapManager.swift"

echo "==> [3/6] Compiling VirtualDisplay..."
swiftc "${COMMON_FLAGS[@]}" \
  -parse-as-library \
  -emit-module -emit-object \
  -module-name VirtualDisplay \
  -emit-module-path "$BUILD_DIR/VirtualDisplay.swiftmodule" \
  -o "$BUILD_DIR/VirtualDisplay.o" \
  "$MAC_DIR/Sources/VirtualDisplay/PortraitVirtualDisplay.swift"

echo "==> [4/6] Compiling SemanticEngine..."
swiftc "${COMMON_FLAGS[@]}" \
  -parse-as-library -whole-module-optimization \
  -emit-module -emit-object \
  -module-name SemanticEngine \
  -emit-module-path "$BUILD_DIR/SemanticEngine.swiftmodule" \
  -o "$BUILD_DIR/SemanticEngine.o" \
  "$MAC_DIR/Sources/SemanticEngine/MenuAccessibility.swift" \
  "$MAC_DIR/Sources/SemanticEngine/TapInputPolicy.swift" \
  "$MAC_DIR/Sources/SemanticEngine/SemanticInspector.swift" \
  "$MAC_DIR/Sources/SemanticEngine/InputInjector.swift" \
  "$MAC_DIR/Sources/SemanticEngine/VisualColumnDetector.swift" \
  "$MAC_DIR/Sources/SemanticEngine/WindowDecomposer.swift" \
  "$MAC_DIR/Sources/SemanticEngine/PopupInspector.swift"

echo "==> [5/6] Compiling HostCore..."
swiftc "${COMMON_FLAGS[@]}" \
  -parse-as-library -whole-module-optimization \
  -emit-module -emit-object \
  -module-name HostCore \
  -I "$BUILD_DIR" \
  -I "$MAC_DIR/Sources/CMoteFFI" \
  -emit-module-path "$BUILD_DIR/HostCore.swiftmodule" \
  -o "$BUILD_DIR/HostCore.o" \
  "$MAC_DIR/Sources/HostCore/ClipboardSubscription.swift" \
  "$MAC_DIR/Sources/HostCore/PtyTerminalService.swift" \
  "$MAC_DIR/Sources/HostCore/HostNetwork.swift" \
  "$MAC_DIR/Sources/HostCore/InteractionContext.swift" \
  "$MAC_DIR/Sources/HostCore/WindowGuard.swift" \
  "$MAC_DIR/Sources/HostCore/ScrollCalibration.swift" \
  "$MAC_DIR/Sources/HostCore/SavedPaneLayout.swift" \
  "$MAC_DIR/Sources/HostCore/FileSystemService.swift" \
  "$MAC_DIR/Sources/HostCore/PowerKeepaliveManager.swift" \
  "$MAC_DIR/Sources/HostCore/HostSessionCoordinator.swift"

LINK_FLAGS=(
  -I "$BUILD_DIR"
  -I "$MAC_DIR/Sources/CMoteFFI"
  "$BUILD_DIR/MoteFFIBindings.o"
  "$BUILD_DIR/CaptureEngine.o"
  "$BUILD_DIR/VirtualDisplay.o"
  "$BUILD_DIR/SemanticEngine.o"
  "$BUILD_DIR/HostCore.o"
  -L "$RUST_TARGET_DIR" -lmote_ffi
  -Xlinker -rpath -Xlinker "$RUST_TARGET_DIR"
  -framework AppKit
  -framework SwiftUI
  -framework ScreenCaptureKit
  -framework VideoToolbox
  -framework CoreMedia
  -framework CoreVideo
  -framework CoreGraphics
  -framework CoreImage
  -framework AVFoundation
  -framework AudioToolbox
  -framework CoreAudio
  -framework ApplicationServices
  -framework Vision
  -framework Network
  -framework IOKit
  -framework Security
)

echo "==> [6/6] Linking MoteBenchmark and MoteHostApp..."
swiftc "${COMMON_FLAGS[@]}" \
  -parse-as-library \
  "${LINK_FLAGS[@]}" \
  -o "$BUILD_DIR/MoteBenchmark" \
  "$MAC_DIR/Sources/MoteBenchmark/main.swift"

swiftc "${COMMON_FLAGS[@]}" \
  -parse-as-library \
  "${LINK_FLAGS[@]}" \
  -o "$BUILD_DIR/MoteHostApp" \
  "$MAC_DIR/Sources/MoteHostApp/MoteStrings.swift" \
  "$MAC_DIR/Sources/MoteHostApp/MoteHostApp.swift"

echo "==> Built:"
echo "    $BUILD_DIR/MoteBenchmark"
echo "    $BUILD_DIR/MoteHostApp"
