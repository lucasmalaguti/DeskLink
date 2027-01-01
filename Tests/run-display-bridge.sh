#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-display-bridge.XXXXXX)"
# Same ARC and optimization as Release; only the class lookup is replaced.
xcrun clang -fobjc-arc -Os -Wall -DNSClassFromString=DSKTestClassFromString \
  -c DeskLink/Video/VirtualDisplayBridge.m -o "$test_build/bridge.o"
xcrun clang -fno-objc-arc -Wall -Wno-objc-missing-super-calls Tests/VirtualDisplayBridgeTests.m \
  "$test_build/bridge.o" -framework Foundation -framework CoreGraphics -o "$test_build/VirtualDisplayBridgeTests"
"$test_build/VirtualDisplayBridgeTests"
