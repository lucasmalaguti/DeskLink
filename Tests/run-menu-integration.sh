#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-menu-tests.XXXXXX)"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
    DeskLink/App/AppModel.swift DeskLink/Support/MacRole.swift DeskLink/UI/WakePanel.swift Tests/MenuModeIntegration.swift \
    -o "$test_build/DeskLinkMenuModeIntegration"
"$test_build/DeskLinkMenuModeIntegration"
