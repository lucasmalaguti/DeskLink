#!/bin/zsh
# The updater: rules and two simulated Macs, then small apps which really replace themselves
# in a temporary folder, all at the same time. DeskLink is neither opened nor changed.
set -euo pipefail
cd "${0:A:h}/.."
t="${$(mktemp -d /tmp/desklink-update.XXXXXX):A}"; id="com.desklink.tests.update.${t:e}"
mkdir "$t/web"; python3 -I Tests/update-server.py "$t/web" "$t/address" & server=$!
keychain="$t/signing.keychain-db"
trap 'kill $server 2>/dev/null; security delete-keychain "$keychain" 2>/dev/null || true; rm -rf "$t"' EXIT
xcrun clang -c DeskLink/Update/KernelMessage.c -o "$t/message.o"
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path "$t/modules" -import-objc-header DeskLink/Update/KernelMessage.h \
  DeskLink/Update/*.swift DeskLink/Support/PairingStore.swift DeskLink/Support/MacRole.swift Tests/UpdateTests.swift Tests/UpdateIntegration.swift "$t/message.o" -lbsm -o "$t/test"
for _ in {1..50}; do [[ -e "$t/address" ]] && break; sleep 0.1; done
address="$(<"$t/address")"
"$t/test" rules "$address"

# Two certificates which exist only during this run: the project's and a stranger's.
security create-keychain -p test "$keychain"; security unlock-keychain -p test "$keychain"
certificate() {
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$1" -keyout "$t/key.pem" -out "$t/certificate.pem" -config <(
    print -l '[req]' 'distinguished_name=dn' 'x509_extensions=e' '[dn]' '[e]' 'keyUsage=critical,digitalSignature' 'extendedKeyUsage=critical,codeSigning') 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$t/key.pem" -in "$t/certificate.pem" -passout pass:test -out "$t/certificate.p12" 2>/dev/null
  security import "$t/certificate.p12" -k "$keychain" -P test -T /usr/bin/codesign >/dev/null
  /usr/bin/openssl x509 -in "$t/certificate.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g'
}
project="$(certificate "DeskLink update test")"; stranger="$(certificate "DeskLink update test, stranger")"
security set-key-partition-list -S apple-tool:,apple: -s -k test "$keychain" >/dev/null

# make FOLDER SCENARIO VERSION [KEY VALUE]...: a signed app.
make() {
  local app="$1/DeskLink.app" scenario="$2" version="$3"; shift 3
  mkdir -p "$app/Contents/MacOS"; cp "$t/test" "$app/Contents/MacOS/test"
  local plist="$app/Contents/Info.plist"; plutil -create xml1 "$plist"
  local -A values=(CFBundleIdentifier "$id.$scenario" CFBundleExecutable test CFBundlePackageType APPL CFBundleName "update-$scenario"
    CFBundleShortVersionString "$version" LSUIElement YES TestMode "$scenario" TestFolder "$t/$scenario" TestServer "$address/$scenario" TestCertificate "$project" "$@")
  for key in ${(k)values}; do plutil -insert "$key" -string "$values[$key]" "$plist"; done
  plutil -insert NSAppTransportSecurity -json '{"NSAllowsLocalNetworking":true}' "$plist"
  codesign -f -s "${signer:-$project}" --keychain "$keychain" --timestamp=none --options runtime "$app" 2>/dev/null
}
# offer SCENARIO: what the server has as version 1.1.0.
offer() {
  local place="$t/web/$1/releases/download/v1.1.0"; mkdir -p "$place"
  ditto -c -k --norsrc --noextattr --keepParent "$t/$1/new/DeskLink.app" "$place/DeskLink-1.1.0.zip"
}
scenarios=(normal broken hangs altered forged renamed older system cancel regret stays planted overtaken shut stuck sealed stumbles)
for s in $scenarios; do
  mkdir -p "$t/$s/apps"; touch "$t/$s/journal"; make "$t/$s/apps" $s 1.0.0
  case $s in
    broken) make "$t/$s/new" $s 1.1.0 TestBreaks YES ;;
    stuck) make "$t/$s/new" $s 1.1.0 TestShuts YES ;;
    stumbles) make "$t/$s/new" $s 1.1.0 TestStumbles YES ;;
    hangs) make "$t/$s/new" $s 1.1.0 TestHangs YES ;;
    altered) make "$t/$s/new" $s 1.1.0; print x >> "$t/$s/new/DeskLink.app/Contents/MacOS/test" ;;
    forged) signer="$stranger" make "$t/$s/new" $s 1.1.0 ;;
    renamed) make "$t/$s/new" $s 1.1.0 CFBundleIdentifier com.desklink.another ;;
    older) make "$t/$s/new" $s 0.9.0 ;;
    system) make "$t/$s/new" $s 1.1.0 LSMinimumSystemVersion 99.0 ;;
    *) make "$t/$s/new" $s 1.1.0 ;;
  esac
  offer $s
done
make "$t/overtaken/newer" overtaken 1.2.0
make "$t/sealed/other" sealed 0.5.0; "$t/sealed/other/DeskLink.app/Contents/MacOS/test" save > "$t/saved.txt"
mkdir "$t/forged/apps/.DeskLink-update.app" # As if the power had failed during another update.
for s in $scenarios; do open -g "$t/$s/apps/DeskLink.app"; done
for s in $scenarios; do for _ in {1..150}; do grep -q '^end' "$t/$s/journal" && break; sleep 0.2; done; done
sleep 1

result=0; n=0
check() { if [[ "$1" == "$2" ]]; then (( ++n )); print "PASS: $3"; else print "FAIL: $3 — expected '$2', got '$1'"; result=1; fi; }
seen() { grep -v '^log:' "$t/$1/journal" | paste -sd, -; }
version() { plutil -extract CFBundleShortVersionString raw "$t/$1/apps/DeskLink.app/Contents/Info.plist"; }
start="open 1.0.0 resume=false failed=no,can replace true"
check "$(seen normal)" "$start,prepared,quits,open 1.1.0 resume=true failed=no,keys true,end" "Replaces itself, opens again and keeps its key without a password"
check "$(seen broken)" "$start,prepared,quits,open 1.1.0 resume=true failed=no,open 1.0.0 resume=true failed=1.1.0,keys true,end" "A version which ends at once: the previous one returns, with its key"
check "$(seen hangs)" "$start,prepared,quits,open 1.1.0 resume=true failed=no,open 1.0.0 resume=true failed=1.1.0,keys true,end" "A version which doesn't answer: ended, and the previous one returns"
check "$(seen altered)" "$start,refused damaged,keys true,end" "A package changed after signing is refused"
check "$(seen forged)" "$start,refused damaged,keys true,end" "A package signed by someone else is refused"
check "$(seen renamed)" "$start,refused damaged,keys true,end" "Another app by the same author is refused"
check "$(seen older)" "$start,refused damaged,keys true,end" "A genuine older version with a newer name is refused"
check "$(seen system)" "$start,refused needsNewerSystem,keys true,end" "A version for a newer macOS is refused"
check "$(seen cancel)" "$start,prepared,keys true,end" "Cancelled when ready: nothing is installed"
check "$(seen regret)" "$start,prepared,keys true,end" "Given up at the last moment, with the app open: nothing is installed"
check "$(seen stays)" "$start,prepared,keys true,end" "An app which doesn't quit is not replaced"
returns="$start,prepared,quits,open 1.0.0 resume=true failed=1.1.0,keys true,end"
check "$(seen planted)" "$returns" "The new version is changed after it was checked: not installed, and the app opens again"
check "$(seen overtaken)" "$start,prepared,quits,open 1.2.0 resume=true failed=1.1.0,keys false,end" "A newer version arrived meanwhile: it stays"
check "$(seen shut)" "$returns" "macOS doesn't allow the exchange: the app opens again"
check "$(seen stuck)" "$start,prepared,quits,open 1.1.0 resume=true failed=no,open 1.0.0 resume=true failed=1.1.0,can replace false,keys true,end" "The previous version can't return to its place: it opens from where it is"
check "$(seen stumbles)" "$start,prepared,quits,open 1.1.0 resume=true failed=no,open 1.1.0 resume=false failed=no,keys true,end" "The new version fails once and is reopened: it is confirmed and stays"
check "$(<"$t/saved.txt") $(seen sealed)" "true $start,refused keysLocked,keys false,end" "A key which Keychain would ask about: refused before the download, without asking"
check "$(for s in $scenarios; do version $s; done | paste -sd, -)" "1.1.0,1.0.0,1.0.0,1.0.0,1.0.0,1.0.0,1.0.0,1.0.0,1.0.0,1.0.0,1.0.0,1.0.0,1.2.0,1.0.0,1.1.0,1.0.0,1.1.0" "Only the good update is in place"
check "$(plutil -extract CFBundleShortVersionString raw "$t/stuck/apps/.DeskLink-update.app/Contents/Info.plist")" "1.0.0" "and is kept"
check "$(for s in ${scenarios:#stuck}; do codesign --verify --strict "$t/$s/apps/DeskLink.app" 2>&1 || true; command ls -A "$t/$s/apps" | grep -v '^DeskLink.app$' || true; done)" "" "Every app is intact, and nothing is left beside it"
check "$(pgrep -f "$t/.*/DeskLink.app" | wc -l | tr -d ' ')" "0" "No process is left behind"

downloads=("$t"/*/download(N)); left=0
for d in $downloads; do [[ ! -e "$(<"$d")" ]] || (( ++left )); done
check "$#downloads $left" "$(( $#scenarios - 1 )) 0" "Every update but the one refused before it was downloaded, and no download is left behind"
confirmed() { grep -c 'is installed and open' "$t/$1/journal" || true; }
check "$(for s in $scenarios; do (( $(confirmed $s) )) && print $s; done | paste -sd, -)" "normal,stumbles" "The helper knows which new versions opened"

# Another program of the same user, against the exchange of keys and the helper.
make "$t/thief" thief 1.1.0 CFBundleIdentifier com.desklink.another TestVictim "$id.victim"; make "$t/victim" victim 1.1.0; mkdir -p "$t/thief" "$t/victim"; touch "$t/victim/journal" "$t/thief/journal"
victim="$t/victim/DeskLink.app/Contents/MacOS/test"; thief="$t/thief/DeskLink.app/Contents/MacOS/test"
"$victim" offer > "$t/offer.txt" & waiting=$!; sleep 0.7
check "$("$thief" steal "$(head -1 "$t/offer.txt")")" "asked true, received 0 bytes" "Another program asks for the keys: no answer"
wait $waiting; check "$(tail -1 "$t/offer.txt")" "given false" "The keys stay where they were"
"$thief" offer > "$t/plant.txt" & waiting=$!; sleep 0.7
"$victim" --desklink-update keys <<< "{\"keys\":\"$(head -1 "$t/plant.txt")\"}" && planted=yes || planted=no; wait $waiting
check "$planted" "no" "Another program offers a key of its own: refused"
check "$(security find-generic-password -s "$id.victim" >/dev/null 2>&1 && print found || print none)" "none" "Nothing was saved in Keychain"
check "$("$victim" start "$t/thief/DeskLink.app")$(grep -c ran "$t/thief/journal")" "not run0" "A program in the place of the new version is not run, even for a moment"
check "$("$victim" start "$t/victim/DeskLink.app")$(grep -c ran "$t/victim/journal")" "started, finished true1" "and the genuine one is"
check "$(grep ran "$t/victim/journal")" "ran, by itself true" "without the permissions of the app which started it"
# A key saved by DeskLink with another certificate, such as one built from source.
mkdir "$t/moved" "$t/moved/old"; touch "$t/moved/journal"; signer="$stranger" make "$t/moved/old" moved 1.0.0; make "$t/moved" moved 1.1.0
"$t/moved/old/DeskLink.app/Contents/MacOS/test" save >/dev/null
check "$("$t/moved/DeskLink.app/Contents/MacOS/test" own)" "readable false, saved true, readable true" "A key from a DeskLink with another certificate: once saved again, it asks no more"
mkdir "$t/other"; make "$t/other" other 1.0.0 CFBundleIdentifier com.example.other; before="$(stat -f %i "$t/other/DeskLink.app")"
"$victim" --desklink-update install <<< "{\"target\":\"$t/other/DeskLink.app\"}" >/dev/null && used=yes || used=no
check "$used $(stat -f %i "$t/other/DeskLink.app")" "no $before" "The helper doesn't touch another app"
mkdir "$t/hidden"; make "$t/hidden" victim 1.0.0; mv "$t/hidden/DeskLink.app" "$t/hidden/.DeskLink-update.app"
"$victim" --desklink-update install <<< "{\"target\":\"$t/hidden/.DeskLink-update.app\"}" >/dev/null && used=yes || used=no
check "$used $(codesign --verify "$t/hidden/.DeskLink-update.app" 2>&1)" "no " "A previous version kept aside is never removed to replace itself"
make "$t/newer" victim 1.2.0; before="$(stat -f %i "$t/newer/DeskLink.app")"
"$victim" --desklink-update install <<< "{\"target\":\"$t/newer/DeskLink.app\"}" >/dev/null && used=yes || used=no
check "$used $(stat -f %i "$t/newer/DeskLink.app")" "no $before" "The helper doesn't bring an older version back"

register=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for s in $scenarios; do
  "$register" -u "$t/$s/apps/DeskLink.app" >/dev/null 2>&1 || true
  security delete-generic-password -s "$id.$s" >/dev/null 2>&1 || true
  defaults delete "$id.$s" >/dev/null 2>&1 || true
done
if (( result )); then for s in $scenarios; do print "== $s"; cat "$t/$s/journal"; done; else print "PASS: $n update installation checks; DeskLink was not opened or changed"; fi
exit $result
