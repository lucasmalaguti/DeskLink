#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-encoder-tests.XXXXXX)"
xcrun swiftc -D DESKLINK_RESOURCE_TESTS -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Video/VideoEncoder.swift DeskLink/Video/VideoModels.swift \
  DeskLink/Video/VideoDisplayController.swift DeskLink/Video/ClientPanel.swift DeskLink/Video/VideoHalves.swift DeskLink/Video/VideoJoiner.swift DeskLink/Input/LocalPointer.swift \
  DeskLink/Support/DeskLinkLogger.swift Tests/VideoHalvesIntegration.swift Tests/VideoEncoderIntegration.swift \
  -o "$test_build/VideoEncoderIntegration"
"$test_build/VideoEncoderIntegration"
