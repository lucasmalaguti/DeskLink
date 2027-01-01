#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-full-panel.XXXXXX)"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Input/LocalPointer.swift DeskLink/Video/VideoDisplayController.swift DeskLink/Video/VideoModels.swift DeskLink/Video/ClientPanel.swift DeskLink/Video/VideoHalves.swift DeskLink/Video/VideoJoiner.swift \
  DeskLink/Support/DeskLinkLogger.swift Tests/VideoFullPanelIntegration.swift \
  -o "$test_build/VideoFullPanelIntegration"
"$test_build/VideoFullPanelIntegration"
