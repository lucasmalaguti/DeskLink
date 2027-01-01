#!/bin/zsh
# Builds the package published in GitHub Releases: universal, and with no personal name,
# email, or path in it. Debugging tables are removed because they hold the path of every
# source file on this Mac.
#   zsh Tools/package.sh OUTPUT_FOLDER [SETTING=VALUE ...]
# Extra build settings are only for Tests/rehearse-update.sh, never for publishing.
#
# Published packages carry the project's own certificate, which is free and not from Apple.
# It lets macOS recognize a new version as the same app, so that its permissions stay. Its
# key exists only on the maintainer's Mac; without it, the package is signed ad hoc.
set -euo pipefail
output="${1:?the folder for the package}"; output="${output:A}"; shift
certificate=d95638e01a413cecd2fab6b61c2d9ee62ac534e0
signing="$HOME/Library/Application Support/DeskLink Signing/DeskLink-signing.p12"
cd "${0:A:h}/.."
build="$(mktemp -d "${TMPDIR:-/tmp}/desklink-package.XXXXXX")"
trap 'rm -rf "$build"' EXIT
mkdir -p "$output"

xcodebuild -project DeskLink.xcodeproj -scheme DeskLink -configuration Release \
  -derivedDataPath "$build" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  DEPLOYMENT_POSTPROCESSING=YES STRIP_STYLE=debugging "$@" \
  build > "$build/build.log" 2>&1 || { grep -E 'error:' "$build/build.log" || tail -n 20 "$build/build.log"; exit 1; }
app="$build/Build/Products/Release/DeskLink.app"
[[ "$(lipo -archs "$app/Contents/MacOS/DeskLink")" == *arm64* && "$(lipo -archs "$app/Contents/MacOS/DeskLink")" == *x86_64* ]] \
  || { print -u2 "ERROR: the app is not universal."; exit 1; }
zsh Tests/verify-microphone-app.sh "$app" > /dev/null
[[ "$(codesign -dvv "$app" 2>&1)" == *Signature=adhoc* ]] || { print -u2 "ERROR: the app carries somebody's signature."; exit 1; }
if [[ -e "$signing" ]]; then
  # A keychain only for this build, so that macOS never finds a locked one to ask about.
  keychain="$build/signing.keychain-db"; password="$(uuidgen)"
  trap 'security delete-keychain "$keychain"; rm -rf "$build"' EXIT
  security create-keychain -p "$password" "$keychain"
  security unlock-keychain -p "$password" "$keychain"
  security import "$signing" -k "$keychain" -T /usr/bin/codesign \
    -P "$(security find-generic-password -s 'DeskLink signing' -w)" > /dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" > /dev/null
  codesign --force --sign "$certificate" --keychain "$keychain" --timestamp=none \
    --preserve-metadata=identifier,entitlements,flags "$app" 2> "$build/sign.log" || { cat "$build/sign.log" >&2; exit 1; }
  codesign --verify --deep --strict "$app"
  requirement="$(codesign -d -r- "$app" 2>/dev/null | sed -n 's/^designated => //p')"
  [[ "$requirement" == "identifier \"com.desklink.app\" and certificate leaf = H\"$certificate\"" ]] \
    || { print -u2 "ERROR: macOS would not recognize this version as the same app: $requirement"; exit 1; }
  zsh Tests/verify-microphone-app.sh "$app" > /dev/null
  signature="the project's certificate"
else
  signature="ad hoc; not for publishing"
fi
if grep -rqaF -- "$HOME" "$app"; then print -u2 "ERROR: the app contains a path from this Mac."; exit 1; fi

version="$(defaults read "$app/Contents/Info" CFBundleShortVersionString)"
name="DeskLink-$version.zip"
rm -f "$output/$name" "$output/$name.sha256"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$output/$name"
(cd "$output" && shasum -a 256 "$name" > "$name.sha256")
print "Package: $output/$name (signed: $signature)"
cat "$output/$name.sha256"
