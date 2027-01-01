#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-tests.XXXXXX)"
xcrun clang -c DeskLink/Update/KernelMessage.c -o "$test_build/message.o"
xcrun swiftc -swift-version 5 -import-objc-header DeskLink/Update/KernelMessage.h "$test_build/message.o" -lbsm -module-cache-path "$test_build/modules" \
  DeskLink/Input/PointerBounds.swift DeskLink/Input/EventInjector.swift \
  DeskLink/Input/RemoteScrollEvent.swift DeskLink/Input/LocalPointer.swift \
  DeskLink/Support/MacRole.swift \
  DeskLink/Networking/WakeOnLAN.swift DeskLink/Networking/NetworkSupport.swift \
  DeskLink/Networking/WireProtocol.swift DeskLink/Networking/CPace.swift DeskLink/Networking/Pairing.swift DeskLink/Support/PairingStore.swift \
  DeskLink/Support/AppConstants.swift DeskLink/Support/DeskLinkLogger.swift \
  DeskLink/Support/SessionPower.swift DeskLink/Support/ClientPreferences.swift \
  DeskLink/Support/RemoteWakeIntent.swift DeskLink/Support/AppRelocation.swift DeskLink/Support/LoginItem.swift \
  DeskLink/Video/VideoModels.swift DeskLink/Video/ClientPanel.swift DeskLink/Video/VideoHalves.swift Tests/SessionPreferencesTests.swift Tests/PairingTests.swift Tests/WakeIntentTests.swift Tests/LoginItemTests.swift \
  Tests/ScrollTests.swift Tests/MacRoleTests.swift Tests/VideoModelTests.swift Tests/FakePanel.swift Tests/ClientPanelTests.swift Tests/main.swift -o "$test_build/DeskLinkTests"
"$test_build/DeskLinkTests"
