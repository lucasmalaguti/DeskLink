#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-client-recovery.XXXXXX)"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Controllers/ClientController.swift DeskLink/Networking/PeerConnection.swift \
  DeskLink/Networking/NetworkSupport.swift DeskLink/Networking/WireProtocol.swift DeskLink/Networking/CPace.swift DeskLink/Networking/Pairing.swift \
  DeskLink/Networking/ConnectionRecovery.swift DeskLink/Support/EventCounter.swift \
  DeskLink/Support/SessionResources.swift DeskLink/Support/RemoteWakeIntent.swift \
  DeskLink/Input/LocalPointer.swift DeskLink/Audio/MicrophonePacket.swift DeskLink/Camera/CameraMessages.swift DeskLink/Video/VideoModels.swift DeskLink/Video/ClientPanel.swift \
  Tests/FakePanel.swift Tests/ClientRecoveryIntegration.swift -o "$test_build/ClientRecoveryIntegration"
# Five independent parts; each uses its own random port, controller and preferences.
"$test_build/ClientRecoveryIntegration" & recovery=$!
"$test_build/ClientRecoveryIntegration" wake > "$test_build/wake.txt" 2>&1 & wake=$!
"$test_build/ClientRecoveryIntegration" camera > "$test_build/camera.txt" 2>&1 & camera=$!
"$test_build/ClientRecoveryIntegration" route > "$test_build/route.txt" 2>&1 & route=$!
"$test_build/ClientRecoveryIntegration" pairing > "$test_build/pairing.txt" 2>&1 & pairing=$!
result=0
wait $recovery || result=1
wait $wake || result=1
wait $camera || result=1
wait $route || result=1
wait $pairing || result=1
cat "$test_build/wake.txt" "$test_build/camera.txt" "$test_build/route.txt" "$test_build/pairing.txt"
exit $result
