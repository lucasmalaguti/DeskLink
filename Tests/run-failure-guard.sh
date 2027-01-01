#!/bin/zsh
# Small invisible apps, each opened by macOS and ended in a different way, all at the
# same time (about 12 s). DeskLink itself is neither opened nor closed.
set -euo pipefail
cd "${0:A:h}/.."
test_build="${$(mktemp -d /tmp/desklink-failure-guard.XXXXXX):A}" # As macOS reports it: /private/tmp.
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$test_build/modules" \
  DeskLink/Support/FailureGuard.swift Tests/FailureGuardIntegration.swift -o "$test_build/guard-test"
"$test_build/guard-test" rules
modes=(kill exit hang orphan quit term hangterm busy menu paused role elsewhere)
id="com.desklink.tests.guard.${test_build:e}" # Two runs at once never share anything.
app() { print -r -- "$test_build/$1/App $1.app"; }
for mode in $modes; do
  bundle="$(app $mode)"; mkdir -p "$bundle/Contents/MacOS"
  cp "$test_build/guard-test" "$bundle/Contents/MacOS/guard-test"
  plutil -create xml1 "$bundle/Contents/Info.plist"
  for pair in "CFBundleIdentifier $id.$mode" "CFBundleExecutable guard-test" "CFBundlePackageType APPL" "CFBundleName guard-$mode"; do
    plutil -insert ${pair%% *} -string "${pair#* }" "$bundle/Contents/Info.plist"
  done
  codesign -s - "$bundle" 2>/dev/null
  open -g "$bundle" --args -mode $mode
done
sleep 1.5
pkill -STOP -f "^$(app paused)/Contents/MacOS/" || { print "FAIL: nothing to suspend"; exit 1; }
pkill -f "desklink-guardian 1 $(app orphan)" || { print "FAIL: no guardian to end"; exit 1; }
sleep 3; pkill -CONT -f "^$(app paused)/Contents/MacOS/" || true
sleep 8
result=0
check() { if [[ "$1" == "$2" ]]; then print "PASS: $3"; else print "FAIL: $3 — expected '$2', got '$1'"; result=1; fi; }
seen() { grep -vE '^log:' "$test_build/$1/journal" | sed 's/ parent=.*//' | paste -sd, -; }
check "$(seen kill)" "start kill,start reopened,quit reopened" "Ended by force: opened again, once"
check "$(seen exit)" "start exit,start reopened,quit reopened" "Ended by itself with an error: opened again"
check "$(seen hang)" "start hang,hung,start reopened,quit reopened" "Not answering: ended and opened again"
check "$(seen orphan)" "start orphan,start reopened,quit reopened" "A guardian which disappears is replaced"
check "$(seen quit)" "start quit,quit quit" "Quitting on purpose: stays closed"
check "$(seen term)" "start term,quit term" "Asked by the system to end: quits normally and stays closed"
check "$(seen hangterm)" "start hangterm" "Asked to end while not answering: ends and stays closed"
check "$(seen busy)" "start busy,quit busy" "Busy for a moment is not a failure"
check "$(seen menu)" "start menu,quit menu" "A menu left open is not a failure"
check "$(seen paused)" "start paused,quit paused" "Suspended as a whole, as in sleep, is not a failure"
check "$(seen role)" "start role" "No longer the receiver: stays closed"
check "$(seen elsewhere)" "start elsewhere" "A copy outside Applications: stays closed"
check "$(grep -h 'start reopened' "$test_build"/*/journal | sort -u)" "start reopened parent=1" "macOS itself opens it again, as usual"
check "$(grep -h 'reopened by itself' "$test_build"/*/journal | wc -l | tr -d ' ')" "4" "Each reopening is recorded in the log"
check "$(pgrep -f "$test_build" | wc -l | tr -d ' ')" "0" "No process is left behind"
# A broken guard would leave apps failing and returning for ever: end these copies.
for attempt in 1 2 3; do
  pkill -f "desklink-guardian 1 $test_build/" || true
  pkill -9 -f "^$test_build/[a-z]*/App [a-z]*.app/Contents/MacOS/guard-test" || true
  sleep 0.3
done
register=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for mode in $modes; do
  "$register" -u "$(app $mode)" >/dev/null 2>&1 || true
  defaults delete $id.$mode >/dev/null 2>&1 || true
done
(( result )) || print "PASS: 19 failure guard checks; DeskLink was not opened or closed"
exit $result
