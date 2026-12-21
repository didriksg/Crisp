#!/bin/bash
# Crisp — fast dev build & run (no Xcode needed, Command Line Tools only; with
# Xcode installed it also builds the Shortcuts actions, see scripts/appintents.sh).
#
# Compiles the binary with swiftc, swaps it into the installed /Applications/Crisp.app,
# syncs the version from project.yml, re-signs (stable identity if present, else ad
# hoc), and relaunches. One command.
# For a release DMG (needs full Xcode) use ./scripts/release.sh instead. See docs/BUILDING.md.
#
# Override the target app with:  CRISP_APP=/path/to/Crisp.app ./dev.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd -P)"
cd "$ROOT"
APP="${CRISP_APP:-/Applications/Crisp.app}"

if [ ! -d "$APP" ]; then
    echo "error: $APP not found." >&2
    echo "Install Crisp once (DMG or ./scripts/release.sh) so there's a bundle to swap into." >&2
    exit 1
fi

# Single source of truth for the version: project.yml.
VERSION=$(grep -E '^[[:space:]]*MARKETING_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
BUILD=$(grep -E '^[[:space:]]*CURRENT_PROJECT_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')

./scripts/fetch-sparkle.sh

source scripts/appintents.sh
SWIFTC=(swiftc)
AI_FLAGS=""
if appintents_init "$(mktemp -d -t crisp-appintents)"; then
    SWIFTC=(env DEVELOPER_DIR="$AI_DEV" xcrun swiftc)
    AI_FLAGS=$(appintents_swiftc_flags arm64)
fi

echo "==> Compiling Crisp $VERSION ($BUILD)..."
# The target is explicit: on macOS 27 swiftc with no -target stamps the binary
# with a deployment target above the running system, and LaunchServices then
# refuses to open the bundle ("requires conditional 28.0", -10825).
# shellcheck disable=SC2086 # AI_FLAGS is a list of flags
"${SWIFTC[@]}" -O -swift-version 6 -parse-as-library $AI_FLAGS \
    -target arm64-apple-macos14.0 \
    -import-objc-header Crisp/Crisp-Bridging-Header.h \
    -framework AppKit -framework SwiftUI -framework IOKit -framework CoreAudio \
    -F vendor/Sparkle -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -Xlinker -undefined -Xlinker dynamic_lookup \
    Crisp/App/*.swift Crisp/Models/*.swift Crisp/Services/*.swift \
    Crisp/Views/*.swift Crisp/Utilities/*.swift \
    -o Crisp-bin

# Same sources as release.sh, so the app and its crispctl come from one branch.
echo "==> Compiling crispctl..."
swiftc -O -swift-version 6 -target arm64-apple-macos14.0 \
    Sources/crispctl/*.swift Crisp/Models/CrispControlModel.swift Crisp/Models/CrispControlModes.swift Crisp/Models/BrightnessKeySteps.swift \
    -o crispctl-bin

echo "==> Swapping into ${APP}..."
# Quit, not kill: killed with a virtual display on, Crisp is started again by
# launchd within ~150 ms, from the old binary, before the copy below lands.
if pgrep -x Crisp >/dev/null; then
    osascript -e 'quit app "Crisp"' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x Crisp >/dev/null || break; sleep 0.5; done
    pkill -x Crisp 2>/dev/null || true
    sleep 1
fi
cp Crisp-bin "$APP/Contents/MacOS/Crisp"
cp crispctl-bin "$APP/Contents/MacOS/crispctl"
if [ -n "$AI_DEV" ]; then
    echo "==> Writing Shortcuts actions metadata..."
    appintents_metadata "$APP/Contents/MacOS/Crisp" "$APP/Contents/Resources" arm64
else
    echo "==> Shortcuts actions not rebuilt (needs Xcode)"
fi
# The binary links Sparkle at @rpath, so the target bundle needs the framework
# too (an install from a pre-Sparkle release won't have it). Refresh it on
# every swap so vendor/ and the bundle can't drift; the re-sign below restores
# the seal broken by the XPCServices strip.
rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
mkdir -p "$APP/Contents/Frameworks"
cp -R vendor/Sparkle/Sparkle.framework "$APP/Contents/Frameworks/"
rm -rf "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" \
       "$APP/Contents/Frameworks/Sparkle.framework/XPCServices"
# Keep the installed bundle's reported version in step with project.yml,
# since the binary swap doesn't regenerate Info.plist.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
# Sparkle keys, absent when swapping into a pre-Sparkle install: without them
# the updater logs errors and prompts for check permission on second launch.
PLIST="$APP/Contents/Info.plist"
for key in SUFeedURL SUPublicEDKey SUEnableAutomaticChecks SUVerifyUpdateBeforeExtraction SURequireSignedFeed; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$PLIST" 2>/dev/null || true
done
/usr/libexec/PlistBuddy -c "Add :SUFeedURL string https://crispmac.app/appcast.xml" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string 3UT7wZoXDzrAhwCMVS3DoPt2lcya9H/cvlyXliuPuhM=" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :SUEnableAutomaticChecks bool true" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :SUVerifyUpdateBeforeExtraction bool true" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :SURequireSignedFeed bool true" "$PLIST"
xattr -cr "$APP"
# Sign with a stable self-signed identity when one exists, so macOS keeps the
# Accessibility grant across rebuilds. Ad-hoc signing changes the code hash every
# build, which invalidates the CGEventTap permission the brightness keys rely on,
# forcing a re-grant after every deploy. Create the identity once: Keychain Access >
# Certificate Assistant > Create a Certificate, name "Crisp Dev", Self Signed Root,
# type Code Signing. Falls back to ad-hoc when it is absent.
SIGN_ID="${CRISP_SIGN_ID:-Crisp Dev}"
# No -v: a self-signed identity is reported "not trusted" and excluded by -v, but
# codesign still signs with it fine, and that's all we need (a stable designated
# requirement so TCC keeps the grant across rebuilds).
if security find-identity -p codesigning 2>/dev/null | grep -qF "$SIGN_ID"; then
    echo "==> Signing with identity: $SIGN_ID"
else
    echo "==> Signing ad hoc ($SIGN_ID not found; Accessibility will reset each build)"
    SIGN_ID="-"
fi
# Framework first (its seal broke when XPCServices got stripped), then the app,
# no --deep. Autoupdate/Updater.app inside keep Sparkle's own valid signatures.
codesign --force -s "$SIGN_ID" "$APP/Contents/Frameworks/Sparkle.framework"
codesign --force -s "$SIGN_ID" "$APP/Contents/MacOS/crispctl"
codesign --force -s "$SIGN_ID" --entitlements Crisp/Crisp.entitlements "$APP"

echo "==> Launching..."
open "$APP"
echo "Done. Crisp $VERSION running."
