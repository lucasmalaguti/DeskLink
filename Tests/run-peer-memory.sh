#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-peer-memory.XXXXXX)"
xcrun swiftc -O -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Networking/PeerConnection.swift DeskLink/Networking/NetworkSupport.swift \
  DeskLink/Networking/WireProtocol.swift DeskLink/Support/AppConstants.swift \
  DeskLink/Support/SessionResources.swift DeskLink/Video/VideoModels.swift \
  Tests/PeerMemoryIntegration.swift -o "$test_build/PeerMemoryIntegration"
"$test_build/PeerMemoryIntegration" "$@"
