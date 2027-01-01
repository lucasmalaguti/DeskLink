#!/bin/zsh
# A real update of both Macs, before a version is published: builds a DeskLink which looks
# for updates on this Mac instead of GitHub, and serves it the package to be published.
#   zsh Tests/rehearse-update.sh PACKAGE.zip ADDRESS FOLDER
# PACKAGE.zip comes from Tools/package.sh, and ADDRESS is where both Macs reach this one.
# Then install DeskLink 0.0.1 on both and update them from its window. On one of them, download
# it with a browser from the address shown at the end, and use Open Anyway: that is what other
# people do, and macOS may treat such a copy differently. On the other, Tools/install.sh will do.
# They end with the package itself, which looks for updates on GitHub.
set -euo pipefail
package="${1:?the package to be published}"; address="${2:?the address of this Mac}"; folder="${3:?a new folder}"
package="${package:A}"; folder="${folder:A}"; cd "${0:A:h}/.."
[[ ! -e "$folder" ]] || { print -u2 "ERROR: $folder already exists."; exit 1; }
version="${${package:t:r}#DeskLink-}"; mkdir -p "$folder/web/rehearsal/releases/download/v$version"
ln "$package" "$folder/web/rehearsal/releases/download/v$version/" 2>/dev/null || cp "$package" "$folder/web/rehearsal/releases/download/v$version/"
print "$version" > "$folder/web/rehearsal/latest"
python3 -I Tests/update-server.py "$folder/web" "$folder/address" "$address" & server=$!
trap 'kill $server 2>/dev/null' EXIT
for _ in {1..50}; do [[ -e "$folder/address" ]] && break; sleep 0.1; done
source="$(<"$folder/address")/rehearsal"
cp DeskLink/Info.plist "$folder/Info.plist"
plutil -insert DeskLinkRehearsal -string "$source" "$folder/Info.plist"
plutil -insert NSAppTransportSecurity -json '{"NSAllowsLocalNetworking":true}' "$folder/Info.plist"
zsh Tools/package.sh "$folder" INFOPLIST_FILE="$folder/Info.plist" MARKETING_VERSION=0.0.1 \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS=DESKLINK_REHEARSAL
ln "$folder/DeskLink-0.0.1.zip" "$folder/web/rehearsal/"
print "For the browser: $source/DeskLink-0.0.1.zip"
print "Serving DeskLink $version at $source. Press Control-C when both Macs are updated."
wait $server
