#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-display-tests.XXXXXX)"
# Another serial: macOS must not mistake these monitors for the one of a session.
xcrun clang -DDSK_VIRTUAL_DISPLAY_SERIAL=0x7E57 -fobjc-arc -fmodules -c DeskLink/Video/VirtualDisplayBridge.m -o "$test_build/bridge.o"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  -import-objc-header DeskLink/Video/VirtualDisplayBridge.h \
  DeskLink/Video/VirtualDisplayManager.swift DeskLink/Video/VideoModels.swift \
  DeskLink/Support/DeskLinkLogger.swift Tests/VirtualDisplayIntegration.swift \
  "$test_build/bridge.o" -o "$test_build/VirtualDisplayIntegration"
"$test_build/VirtualDisplayIntegration"
