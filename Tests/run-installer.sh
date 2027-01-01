#!/bin/zsh
# Exercises Tools/install-local.sh in a temporary folder: never touches /Applications,
# never quits or opens DeskLink. Needs an app signed with a certificate (argument 1).
set -euo pipefail
cd "${0:A:h}/.."
source_app="${1:?a signed DeskLink.app}"
t="$(mktemp -d /tmp/desklink-installer-tests.XXXXXX)"
export DESKLINK_DESTINATION="$t/apps" DESKLINK_BACKUP="$t/backup/previous.zip"
mkdir -p "$t/apps" "$t/a" "$t/b" "$t/c"
n=0; ok() { (( ++n )); print "PASS: $1"; }; fail() { print "FAIL: $1"; exit 1; }
app="$t/apps/DeskLink.app"; mark() { stat -f %i "$app"; }
ditto --norsrc --noextattr "$source_app" "$t/a/DeskLink Test.app"; ditto -c -k --keepParent "$t/a/DeskLink Test.app" "$t/good.zip"
ditto "$t/a/DeskLink Test.app" "$t/b/DeskLink.app"; codesign -f -s - -i another.signature "$t/b/DeskLink.app" 2>/dev/null; ditto -c -k --keepParent "$t/b/DeskLink.app" "$t/other.zip"
ditto "$t/a/DeskLink Test.app" "$t/c/DeskLink.app"; print x >> "$t/c/DeskLink.app/Contents/Info.plist"; ditto -c -k --keepParent "$t/c/DeskLink.app" "$t/damaged.zip"
run() { zsh Tools/install-local.sh "$@" > "$t/output.txt" 2>&1; }

run "$t/good.zip" --check-only && [[ ! -e "$app" ]] && ok "Checking installs nothing" || fail "check"
run "$t/good.zip" && codesign --verify "$app" && ok "Installs as DeskLink.app, whatever its name in the package" || { cat "$t/output.txt"; fail "new installation"; }
before=$(mark)
run "$t/good.zip" && [[ $(mark) != $before && -s "$DESKLINK_BACKUP" ]] && ok "Updates and keeps the previous version" || fail "update"
before=$(mark)
! run "$t/other.zip" && [[ $(mark) == $before ]] && ok "Refuses another signature without changing what is installed" || fail "another signature"
! run "$t/damaged.zip" && [[ $(mark) == $before ]] && ok "Refuses an altered package without changing what is installed" || fail "altered"
! DESKLINK_SIMULATE_FAILURE=1 run "$t/good.zip" && [[ $(mark) == $before ]] && codesign --verify "$app" && ok "A failure in the middle of the change restores the previous version" || fail "restore"
! zsh Tools/install.sh main "$t/good.zip" --check-only >/dev/null 2>&1 && ! run "$t/good.zip" --other && [[ $(mark) == $before ]] && ok "An unknown option never becomes an installation" || fail "unknown option"
leftovers=("$t"/apps/.DeskLink*(N)); (( ${#leftovers} == 0 )) && ok "Leaves no temporary copies" || fail "leftovers"
! zsh Tools/install.sh companion "$t/good.zip" nobody@127.0.0.1:1 >/dev/null 2>&1 && [[ $(mark) == $before ]] && ok "Unreachable companion: nothing is changed" || fail "unreachable companion"
print "PASS: $n installer checks; /Applications and the open DeskLink were not touched."
rm -rf "$t"
