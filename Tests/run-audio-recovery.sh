#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-audio-recovery.XXXXXX)"
xcrun swiftc -O -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Audio/MicrophonePacket.swift DeskLink/Audio/MicrophoneCapture.swift \
  DeskLink/Networking/ConnectionRecovery.swift Tests/AudioRecoveryTests.swift \
  -o "$test_build/AudioRecoveryTests"
"$test_build/AudioRecoveryTests"
