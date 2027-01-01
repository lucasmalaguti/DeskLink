#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
test_build="$(mktemp -d /tmp/desklink-encoder-tests.XXXXXX)"
# Optimized: measuring the images takes ten times as long otherwise.
xcrun swiftc -O -D DESKLINK_RESOURCE_TESTS -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Video/VideoEncoder.swift DeskLink/Video/VideoModels.swift \
  DeskLink/Video/VideoDisplayController.swift DeskLink/Video/ClientPanel.swift DeskLink/Video/VideoHalves.swift DeskLink/Video/VideoJoiner.swift DeskLink/Input/LocalPointer.swift \
  DeskLink/Support/DeskLinkLogger.swift Tests/VideoHalvesIntegration.swift Tests/VideoEncoderIntegration.swift \
  -o "$test_build/VideoEncoderIntegration"
parts=(0 1 2 halves)
pids=(); for part in $parts; do "$test_build/VideoEncoderIntegration" $part > "$test_build/$part.txt" 2>&1 & pids+=($!); done
result=0
for n in {1..$#parts}; do wait $pids[n] || result=1; cat "$test_build/$parts[n].txt"; done
exit $result
