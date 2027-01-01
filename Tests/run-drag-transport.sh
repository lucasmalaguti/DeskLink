#!/bin/zsh
# Three drags of 4 s, with one finger, with three, and with the webcam in use, over a real loopback connection. Nothing is captured or injected.
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-drag-transport.XXXXXX)"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Networking/PeerConnection.swift DeskLink/Networking/NetworkSupport.swift DeskLink/Networking/WireProtocol.swift DeskLink/Video/VideoModels.swift \
  DeskLink/Support/AppConstants.swift DeskLink/Support/DeskLinkLogger.swift Tests/DragTransportIntegration.swift \
  -o "$test_build/DragTransportIntegration"
"$test_build/DragTransportIntegration"
"$test_build/DragTransportIntegration" three-fingers
"$test_build/DragTransportIntegration" three-fingers camera
