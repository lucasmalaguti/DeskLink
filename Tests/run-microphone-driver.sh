#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-microphone-driver.XXXXXX)"
xcrun clang -O2 -std=c11 -Wall -Wextra -Wno-unused-parameter -fblocks \
  -framework CoreAudio -framework CoreFoundation Tests/MicrophoneDriverTests.c \
  -o "$test_build/MicrophoneDriverTests"
"$test_build/MicrophoneDriverTests"
