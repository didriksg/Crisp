#!/bin/bash
# Local test build using an installed Crisp bundle as the resource template.
# Does not replace or launch /Applications/Crisp.app. No Xcode/Shortcuts metadata rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if [ ! -d "$DEVELOPER_DIR" ]; then
    echo 'Install full Xcode first; no older-SDK fallback is used.' >&2
    exit 1
fi
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
make compile
app='build/Crisp Saturation Test.app'
if [ ! -d /Applications/Crisp.app ]; then
    echo 'Install Crisp first; its bundle supplies the icon, resources and existing Shortcuts metadata.' >&2
    exit 1
fi
mkdir -p build
if [ -e "$app" ]; then mv "$app" "${app}.previous.$(date +%s)"; fi
ditto /Applications/Crisp.app "$app"
cp Crisp-bin "$app/Contents/MacOS/Crisp"
# Match the newly built binary's pinned Sparkle dependency.
rm -rf "$app/Contents/Frameworks/Sparkle.framework"
ditto vendor/Sparkle/Sparkle.framework "$app/Contents/Frameworks/Sparkle.framework"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName Crisp Saturation Test' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :SUEnableAutomaticChecks false' "$app/Contents/Info.plist"
# Nested code must be signed after copying the patched framework.
codesign --force --deep --sign - --entitlements Crisp/Crisp.entitlements "$app"
codesign --verify --deep --strict "$app"
printf '\nBuilt %s/%s\nQuit the installed Crisp and Display Manager before opening this test copy.\n' "$PWD" "$app"
