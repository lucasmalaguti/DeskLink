#!/bin/zsh
# Replaces DeskLink in Applications on this Mac. Used by Tools/install.sh, which also
# runs it on the companion. Quits the app BEFORE the change: renaming or replacing an
# open app makes macOS refuse to capture the screen.
#   install-local.sh PACKAGE.zip [--check-only | --install-only]
#   install-local.sh --open-only
set -euo pipefail
apps="${DESKLINK_DESTINATION:-/Applications}"      # Another destination: tests only.
simulated=${+DESKLINK_DESTINATION}
backup="${DESKLINK_BACKUP:-$HOME/Library/Application Support/DeskLink/Previous version.zip}"
target="$apps/DeskLink.app"
id=com.desklink.app
log="$HOME/Library/Logs/DeskLink/DeskLink.log"

fail() { print -u2 "ERROR: $1"; exit 1; }
version() { defaults read "$1/Contents/Info" CFBundleShortVersionString; }
requirement() { codesign -d -r- "$1" 2>/dev/null | sed -n 's/^designated => //p'; }
# By executable, not by command line: a terminal which mentions the path does not count.
processes() { ps -x -U $UID -o pid=,comm= | awk '/\/DeskLink[^\/]*\.app\/Contents\/MacOS\/DeskLink$/ {print $1}'; }

open_app() {
  (( simulated )) && return
  local expected="$(version "$target")" start="$(date -u +%Y-%m-%dT%H:%M:%S)"
  # For this launch only: turns the main Mac on again, or resumes the saved connection.
  open "$target" --args -desklinkResumeOnLaunch YES
  for _ in {1..40}; do
    if awk -v i="$start" '$1>=i' "$log" 2>/dev/null | grep -qF "DeskLink started — version $expected "; then
      print "Opened: DeskLink $expected"; return
    fi
    sleep 0.5
  done
  fail "DeskLink $expected was installed, but did not confirm its launch within 20 s."
}

quit_app() {
  (( simulated )) && return
  [[ -n "$(processes)" ]] || return 0
  print "Quitting the open DeskLink…"
  osascript -l JavaScript -e "ObjC.import('AppKit'); const a=$.NSRunningApplication.runningApplicationsWithBundleIdentifier('$id'); for (let i=0;i<a.count;i++) a.objectAtIndex(i).terminate" >/dev/null 2>&1 || true
  local n=0
  while [[ -n "$(processes)" ]]; do
    # No answer to the ordinary request (common over SSH): an ordinary signal, never forced.
    (( ++n == 16 )) && kill -TERM $(processes) 2>/dev/null
    (( n > 32 )) && fail "DeskLink did not quit; nothing was changed."
    sleep 0.5
  done
}

[[ "${1:-}" == --open-only ]] && { open_app; exit; }
package="${1:?the .zip package}"; mode="${2:-}"
[[ $# -le 2 && "$mode" == (|--check-only|--install-only) ]] || fail "unknown option: ${argv[-1]}. Nothing was changed."
[[ -f "$package" ]] || fail "package not found: $package"

temp="$(mktemp -d "${TMPDIR:-/tmp}/desklink-install.XXXXXX")"
hidden="$apps/.DeskLink-installing-$$.app"
old="$temp/previous.app"
finish() {
  # Interrupted in the middle of the change: bring the previous version back.
  if [[ ! -e "$target" && -e "$old" ]]; then mv "$old" "$target"; print -u2 "Previous version restored."; fi
  [[ -e "$hidden" ]] && rm -rf "$hidden"
  rm -rf "$temp"
}
trap finish EXIT

mkdir "$temp/new"; ditto -x -k "$package" "$temp/new"
found=("$temp"/new/*.app(N))
(( ${#found} == 1 )) || fail "the package must contain exactly one app."
new="$found[1]"
[[ "$(defaults read "$new/Contents/Info" CFBundleIdentifier 2>/dev/null)" == "$id" ]] || fail "the package is not DeskLink."
codesign --verify --deep --strict "$new" 2>/dev/null || fail "the signature of the package is not valid."
# DESKLINK_NEW_SIGNATURE=1 changes from one certificate to another, on purpose.
if [[ -e "$target" && -z "${DESKLINK_NEW_SIGNATURE:-}" ]]; then
  [[ -n "$(requirement "$new")" && "$(requirement "$new")" == "$(requirement "$target")" ]] ||
    fail "the package has another signature; the macOS permissions would be lost. Nothing was changed."
fi
print "Package checked: DeskLink $(version "$new")"
[[ "$mode" == --check-only ]] && exit

ditto "$new" "$hidden"                             # The slow copy, with the app still open.
if [[ -e "$target" ]]; then
  mkdir -p "${backup:h}"; ditto -c -k --keepParent "$target" "$temp/previous.zip"
fi
quit_app
if [[ -e "$target" ]]; then
  mv "$target" "$old" || fail "macOS did not allow the app in $apps to be replaced."
  mv -f "$temp/previous.zip" "$backup"
fi
[[ -z "${DESKLINK_SIMULATE_FAILURE:-}" ]] || fail "simulated failure during the change."
mv "$hidden" "$target"
codesign --verify "$target" || fail "the installed app did not pass the check."
print "Installed: $target $(version "$target")"
others=("$apps"/DeskLink*.app(N)); others=(${others:#$target})
(( ${#others} )) && print "Note: there are other copies in $apps: ${(j:, :)others:t}"
[[ "$mode" == --install-only ]] || open_app
