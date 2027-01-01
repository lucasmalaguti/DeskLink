#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-receiver-power-tests.XXXXXX)"
plutil -create xml1 "$test_build/Info.plist"; plutil -insert CFBundleShortVersionString -string 0.9.0 "$test_build/Info.plist"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Controllers/ReceiverController.swift DeskLink/Networking/PeerConnection.swift \
  DeskLink/Networking/NetworkSupport.swift DeskLink/Networking/WireProtocol.swift DeskLink/Networking/CPace.swift DeskLink/Networking/Pairing.swift \
  DeskLink/Networking/ConnectionRecovery.swift DeskLink/Networking/ReceiverDiscovery.swift \
  DeskLink/Support/EventCounter.swift DeskLink/Support/SessionResources.swift DeskLink/Video/VideoModels.swift \
  DeskLink/Audio/MicrophonePacket.swift DeskLink/Camera/CameraMessages.swift DeskLink/Update/UpdateModels.swift \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$test_build/Info.plist" \
  Tests/ReceiverPowerIntegration.swift -o "$test_build/ReceiverPowerIntegration"
"$test_build/ReceiverPowerIntegration"
