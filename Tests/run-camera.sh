#!/bin/zsh
# Simulated virtual camera and generated images: no camera is opened.
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-camera-tests.XXXXXX)"
xcrun swiftc -D DESKLINK_RESOURCE_TESTS -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Camera/CameraMessages.swift DeskLink/Camera/CameraCapture.swift DeskLink/Camera/CameraReceiver.swift \
  DeskLink/Camera/CameraDecoder.swift DeskLink/Camera/VirtualCamera.swift DeskLink/Audio/MicrophonePacket.swift \
  DeskLink/Video/VideoEncoder.swift DeskLink/Video/VideoModels.swift DeskLink/Video/VideoDisplayController.swift \
  DeskLink/Video/ClientPanel.swift DeskLink/Video/VideoHalves.swift DeskLink/Video/VideoJoiner.swift DeskLink/Input/LocalPointer.swift \
  DeskLink/Support/DeskLinkLogger.swift Tests/CameraIntegration.swift -o "$test_build/CameraIntegration"
"$test_build/CameraIntegration"
