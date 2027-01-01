#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-memory-tests.XXXXXX)"
xcrun swiftc -O -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Networking/WireProtocol.swift DeskLink/Support/AppConstants.swift \
  DeskLink/Support/SessionResources.swift DeskLink/Video/VideoModels.swift \
  Tests/MemoryRegression.swift -o "$test_build/MemoryRegression"
"$test_build/MemoryRegression"
