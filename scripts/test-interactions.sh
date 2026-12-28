#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/mote-interactions.XXXXXX")"
trap 'rm -rf "$out"' EXIT
sdk="$(xcrun --sdk macosx --show-sdk-path)"
ios=apps/ios/MoteIOS
mac=apps/mac-host/Sources

run_test() {
  local name="$1"
  shift
  swiftc -sdk "$sdk" -target arm64-apple-macosx14.2 "$@" "tests/$name.swift" -o "$out/$name"
  "$out/$name"
}

run_test CurtainFeedbackTests "$ios/Session/CurtainFeedback.swift"
run_test CurtainTests "$mac/VirtualDisplay/PortraitVirtualDisplay.swift"
run_test ClipboardSubscriptionTests "$mac/HostCore/ClipboardSubscription.swift"
run_test ClipboardPreferencesTests "$ios/Session/ClipboardPreferences.swift"
run_test TerminalTranscriptTests "$ios/Session/TerminalTranscript.swift"
run_test CanvasGestureTests "$ios/Views/CanvasGestures.swift"
run_test DirectInputTests "$ios/Views/DirectTextEdit.swift" "$mac/SemanticEngine/InputInjector.swift"
run_test PaneFlowTests "$ios/Session/PaneFollow.swift" "$ios/Session/WindowMemory.swift"
run_test CanvasContinuityTests "$ios/Session/CanvasContinuity.swift" "$mac/HostCore/InteractionContext.swift"
run_test WindowViewportTests "$ios/Views/WindowViewport.swift" "$mac/HostCore/WindowGuard.swift"
run_test HostNetworkTests "$mac/HostCore/HostNetwork.swift"
run_test WindowGuardTests "$mac/HostCore/WindowGuard.swift"
run_test CaptureRegionTests "$mac/CaptureEngine/ScreenCaptureManager.swift"
run_test CaptureSwitchTests "$mac/CaptureEngine/VideoEncoder.swift" "$mac/CaptureEngine/VideoDecoder.swift" "$mac/CaptureEngine/ScreenCaptureManager.swift"
run_test ActionReceiptTests "$ios/Session/ActionReceipts.swift" "$mac/HostCore/InteractionContext.swift"
run_test InteractionTimingsTests "$ios/Session/InteractionTimings.swift"
run_test ActionMenuTests "$ios/Session/ActionMenu.swift"
run_test TapInputTests "$mac/SemanticEngine/TapInputPolicy.swift"
run_test MacMenuTests "$mac/SemanticEngine/TapInputPolicy.swift" "$mac/SemanticEngine/MenuAccessibility.swift" "$mac/SemanticEngine/PopupInspector.swift" "$mac/SemanticEngine/SemanticInspector.swift"
run_test HorizontalPaneTests -O "$mac/SemanticEngine/TapInputPolicy.swift" "$mac/SemanticEngine/MenuAccessibility.swift" "$mac/SemanticEngine/PopupInspector.swift" "$mac/SemanticEngine/SemanticInspector.swift" "$mac/SemanticEngine/VisualColumnDetector.swift" "$mac/SemanticEngine/WindowDecomposer.swift"
run_test PaneLayoutDraftTests "$ios/Views/PaneLayoutDraft.swift"

run_test WindowMemoryTests "$ios/Session/WindowMemory.swift"
run_test ScrollCalibrationTests -O "$mac/HostCore/ScrollCalibration.swift" "$mac/SemanticEngine/VisualColumnDetector.swift"
run_test MediaTelemetryTests "$ios/Session/MediaTelemetry.swift"
run_test AudioPlaybackTests "$ios/Audio/OpusAudioPlayer.swift"
run_test PlaybackPolicyTests "$ios/Video/PlaybackPolicy.swift"
run_test VideoDecoderTests "$mac/CaptureEngine/VideoEncoder.swift" "$ios/Video/PlaybackPolicy.swift" "$ios/Video/HardwareVideoDecoder.swift"

# Build the current module in isolation. No signing, host launch, screen capture, or real input.
swiftc -sdk "$sdk" -target arm64-apple-macosx14.2 -parse-as-library -whole-module-optimization \
  -module-name SemanticEngine -emit-module -emit-module-path "$out/SemanticEngine.swiftmodule" \
  -emit-object -o "$out/SemanticEngine.o" "$mac"/SemanticEngine/*.swift
run_test SavedPaneLayoutTests -I "$out" "$out/SemanticEngine.o" "$mac/HostCore/SavedPaneLayout.swift"
run_test WindowTargetTests -parse-as-library -I "$out" "$out/SemanticEngine.o"
