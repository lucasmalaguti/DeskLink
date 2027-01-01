#!/bin/zsh
set -euo pipefail
# Build/package ONLY. Never installs a driver or restarts audio services.
driver_build="${DERIVED_FILE_DIR}/DeskLinkMicrophoneBuild"
driver_bundle="$driver_build/DeskLinkMicrophone.driver"
package_root="$driver_build/package-root"
/bin/mkdir -p "$driver_bundle/Contents/MacOS" "$package_root" "${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
/usr/bin/ditto "${SRCROOT}/AudioDriver/Info.plist" "$driver_bundle/Contents/Info.plist"
/usr/bin/xcrun clang -O2 -std=c11 -fblocks -Wall -Wextra -Wno-unused-parameter \
  -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 -bundle \
  -framework CoreAudio -framework CoreFoundation \
  "${SRCROOT}/AudioDriver/DeskLinkMicrophone.c" -o "$driver_bundle/Contents/MacOS/DeskLinkMicrophone"
driver_signer="${EXPANDED_CODE_SIGN_IDENTITY:--}"
/usr/bin/codesign --force --sign "$driver_signer" --timestamp=none "$driver_bundle"
/usr/bin/ditto --norsrc --noextattr "$driver_bundle" "$package_root/DeskLinkMicrophone.driver"
/usr/bin/pkgbuild --root "$package_root" --install-location /Library/Audio/Plug-Ins/HAL \
  --identifier com.desklink.microphone.installer --version 1.0.2 \
  "${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/DeskLink Microphone.pkg"
