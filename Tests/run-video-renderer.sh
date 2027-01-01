#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-renderer-tests.XXXXXX)"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Video/VideoModels.swift Tests/VideoRendererIntegration.swift \
  -o "$test_build/VideoRendererIntegration"
"$test_build/VideoRendererIntegration"
