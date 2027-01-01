#!/bin/zsh
set -euo pipefail
if (( $# != 1 )); then
  print -u2 'Usage: zsh Tests/verify-microphone-app.sh /path/to/DeskLink.app'
  exit 64
fi
test_app="$1"
test_dir="$(mktemp -d /tmp/desklink-microphone-signature.XXXXXX)"
codesign --verify --deep --strict "$test_app"
print 'PASS: app signature and sealed resources are valid'
for key name in NSMicrophoneUsageDescription microphone NSCameraUsageDescription camera; do
  usage=$(/usr/libexec/PlistBuddy -c "Print $key" "$test_app/Contents/Info.plist")
  [[ -n "$usage" ]] || { print -u2 "FAIL: missing $name privacy description"; exit 1; }
  print "PASS: signed Info.plist includes $name privacy description"
done
for architecture in arm64 x86_64; do
  codesign --display --architecture "$architecture" --entitlements - --xml "$test_app" \
    > "$test_dir/$architecture.plist" 2> "$test_dir/$architecture.log"
  for entitlement in audio-input camera; do
    value=$(/usr/libexec/PlistBuddy -c "Print :com.apple.security.device.$entitlement" "$test_dir/$architecture.plist" 2>/dev/null) \
      || { print -u2 "FAIL: $architecture signature is missing the $entitlement entitlement"; exit 1; }
    [[ "$value" == true ]] || { print -u2 "FAIL: $architecture $entitlement is not enabled"; exit 1; }
    print "PASS: $architecture signed with the $entitlement entitlement"
  done
done
print 'All 7 signature checks passed. No microphone or camera access requested.'
