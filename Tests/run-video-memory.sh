#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-video-memory.XXXXXX)"
xcrun swiftc -O -D DESKLINK_RESOURCE_TESTS -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Input/LocalPointer.swift DeskLink/Video/VideoDisplayController.swift DeskLink/Video/VideoEncoder.swift \
  DeskLink/Video/VideoModels.swift DeskLink/Video/ClientPanel.swift DeskLink/Video/VideoHalves.swift DeskLink/Video/VideoJoiner.swift DeskLink/Networking/WireProtocol.swift \
  DeskLink/Support/SessionResources.swift Tests/VideoMemoryIntegration.swift \
  -o "$test_build/VideoMemoryIntegration"
# Two independent processes and windows; both must pass.
"$test_build/VideoMemoryIntegration" & ordinary=$!
"$test_build/VideoMemoryIntegration" halves & sharp=$!
result=0; wait $ordinary || result=1; wait $sharp || result=1
exit $result
