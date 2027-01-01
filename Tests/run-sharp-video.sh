#!/bin/zsh
# Opt-in: needs Screen Recording for the terminal and shows a pattern on a temporary monitor twice, for about 7 s each.
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-sharp-video.XXXXXX)"
xcrun clang -DDSK_VIRTUAL_DISPLAY_SERIAL=0x7E58 -fobjc-arc -fmodules -c DeskLink/Video/VirtualDisplayBridge.m -o "$test_build/bridge.o"
xcrun swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$test_build/modules" \
  -import-objc-header DeskLink/Video/VirtualDisplayBridge.h \
  DeskLink/Video/VirtualDisplayManager.swift DeskLink/Video/VideoStreamer.swift DeskLink/Video/VideoEncoder.swift \
  DeskLink/Video/VideoModels.swift DeskLink/Video/VideoDisplayController.swift \
  DeskLink/Video/ClientPanel.swift DeskLink/Video/VideoHalves.swift DeskLink/Video/VideoJoiner.swift DeskLink/Input/LocalPointer.swift DeskLink/Networking/PeerConnection.swift \
  DeskLink/Networking/NetworkSupport.swift DeskLink/Networking/WireProtocol.swift DeskLink/Support/AppConstants.swift \
  DeskLink/Support/AppRelocation.swift DeskLink/Support/DeskLinkLogger.swift Tests/SharpVideoIntegration.swift \
  "$test_build/bridge.o" -o "$test_build/SharpVideoIntegration"
"$test_build/SharpVideoIntegration"
"$test_build/SharpVideoIntegration" whole # What an older MacBook receives.
