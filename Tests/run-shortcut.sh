#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-shortcut-tests.XXXXXX)"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
    DeskLink/Support/SessionShortcut.swift Tests/SessionShortcutTests.swift \
    -o "$test_build/DeskLinkShortcutTests"
"$test_build/DeskLinkShortcutTests"
