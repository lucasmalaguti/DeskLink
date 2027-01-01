#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-menu-tests.XXXXXX)"
xcrun clang -c DeskLink/Update/KernelMessage.c -o "$test_build/message.o"
xcrun swiftc -parse-as-library -swift-version 5 -import-objc-header DeskLink/Update/KernelMessage.h "$test_build/message.o" -lbsm -module-cache-path "$test_build/modules" \
    DeskLink/App/AppModel.swift DeskLink/Support/MacRole.swift DeskLink/UI/WakePanel.swift \
    DeskLink/Update/*.swift DeskLink/UI/UpdateView.swift Tests/MenuModeIntegration.swift \
    -o "$test_build/DeskLinkMenuModeIntegration"
"$test_build/DeskLinkMenuModeIntegration"
