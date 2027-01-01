#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-client-recovery.XXXXXX)"
plutil -create xml1 "$test_build/Info.plist"; plutil -insert CFBundleShortVersionString -string 0.9.0 "$test_build/Info.plist"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Controllers/ClientController.swift DeskLink/Networking/PeerConnection.swift \
  DeskLink/Networking/NetworkSupport.swift DeskLink/Networking/WireProtocol.swift DeskLink/Networking/CPace.swift DeskLink/Networking/Pairing.swift \
  DeskLink/Networking/ConnectionRecovery.swift DeskLink/Support/EventCounter.swift \
  DeskLink/Support/SessionResources.swift DeskLink/Support/RemoteWakeIntent.swift \
  DeskLink/Input/LocalPointer.swift DeskLink/Audio/MicrophonePacket.swift DeskLink/Camera/CameraMessages.swift DeskLink/Video/VideoModels.swift DeskLink/Video/ClientPanel.swift DeskLink/Update/UpdateModels.swift \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$test_build/Info.plist" \
  Tests/FakePanel.swift Tests/ClientRecoveryIntegration.swift -o "$test_build/ClientRecoveryIntegration"
# Independent parts; each uses its own random port, controller and preferences.
parts=(recovery wake-session wake-idle camera route-pulled route-returns route-sleeps pairing)
pids=(); for part in $parts; do "$test_build/ClientRecoveryIntegration" $part > "$test_build/$part.txt" 2>&1 & pids+=($!); done
result=0
for n in {1..$#parts}; do wait $pids[n] || result=1; cat "$test_build/$parts[n].txt"; done
exit $result
