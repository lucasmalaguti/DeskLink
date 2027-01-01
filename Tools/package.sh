#!/bin/zsh
# Builds the package published in GitHub Releases: universal, and signed without any
# account, so that no personal name or email goes into it. Debugging tables are removed
# for the same reason: they hold the path of every source file on this Mac.
#   zsh Tools/package.sh OUTPUT_FOLDER
set -euo pipefail
output="${1:?the folder for the package}"; output="${output:A}"
cd "${0:A:h}/.."
build="$(mktemp -d "${TMPDIR:-/tmp}/desklink-package.XXXXXX")"
trap 'rm -rf "$build"' EXIT
mkdir -p "$output"

xcodebuild -project DeskLink.xcodeproj -scheme DeskLink -configuration Release \
  -derivedDataPath "$build" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  DEPLOYMENT_POSTPROCESSING=YES STRIP_STYLE=debugging \
  build > "$build/build.log" 2>&1 || { grep -E 'error:' "$build/build.log" || tail -n 20 "$build/build.log"; exit 1; }
app="$build/Build/Products/Release/DeskLink.app"
[[ "$(lipo -archs "$app/Contents/MacOS/DeskLink")" == *arm64* && "$(lipo -archs "$app/Contents/MacOS/DeskLink")" == *x86_64* ]] \
  || { print -u2 "ERROR: the app is not universal."; exit 1; }
zsh Tests/verify-microphone-app.sh "$app" > /dev/null
[[ "$(codesign -dvv "$app" 2>&1)" == *Signature=adhoc* ]] || { print -u2 "ERROR: the app carries somebody's signature."; exit 1; }
if grep -rqaF -- "$HOME" "$app"; then print -u2 "ERROR: the app contains a path from this Mac."; exit 1; fi

version="$(defaults read "$app/Contents/Info" CFBundleShortVersionString)"
name="DeskLink-$version.zip"
rm -f "$output/$name" "$output/$name.sha256"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$output/$name"
(cd "$output" && shasum -a 256 "$name" > "$name.sha256")
print "Package: $output/$name"
cat "$output/$name.sha256"
