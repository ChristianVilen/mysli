#!/bin/bash
# Builds the Release app, signed with the Developer ID certificate in the
# keychain, into build/release. The justfile and the release workflow both use
# it, so a local test build and a public release have the same settings.
#
# Usage: scripts/build-release.sh [--rc] [VERSION]
# A VERSION such as 1.2.0 (without the V of the tag) makes a release build with
# the update feed. A build without a version has no feed, so Sparkle stays off.
# --rc makes Mysli RC, the local test app of `just install-local`. It has its own
# name, bundle identifier, and preferences, so it runs next to the released
# Mysli. It never has a feed, so --rc refuses a VERSION.
#
# The signing settings are here and not in the project file, so that a plain
# xcodebuild still works for a person who is not in the team.
# CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO keeps get-task-allow out, which
# notarization rejects.
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
    echo "Usage: scripts/build-release.sh [--rc] [VERSION]" >&2
    exit 1
}
RC=false
VERSION=""
for arg in "$@"; do
    case "$arg" in
        --rc) RC=true ;;
        -*) usage ;;
        *)
            if [ -n "$VERSION" ]; then
                usage
            fi
            VERSION="$arg"
            ;;
    esac
done
if [ "$RC" = true ] && [ -n "$VERSION" ]; then
    echo "Mysli RC never has an update feed, so --rc takes no version." >&2
    exit 1
fi

RELEASE_SETTINGS=()
if [ -n "$VERSION" ]; then
    if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "Bad version '$VERSION'. Use three numbers, for example 1.2.0." >&2
        exit 1
    fi
    # Sparkle compares CFBundleVersion, so it gets the same value.
    RELEASE_SETTINGS=(MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$VERSION"
        MYSLI_UPDATE_FEED_URL=https://github.com/ChristianVilen/mysli/releases/latest/download/appcast.xml)
fi

xcodebuild -project Mysli.xcodeproj -scheme Mysli -configuration Release \
    -derivedDataPath build/release \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
    DEVELOPMENT_TEAM=AYBZ665Q8U ENABLE_HARDENED_RUNTIME=YES \
    OTHER_CODE_SIGN_FLAGS=--timestamp CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ${RELEASE_SETTINGS[@]+"${RELEASE_SETTINGS[@]}"} \
    clean build

APP=build/release/Build/Products/Release/Mysli.app
if [ "$RC" = true ]; then
    # Not as xcodebuild settings: those also apply to the Sparkle targets, and PRODUCT_NAME
    # would rename the module and the executable. The signing below seals the changed file.
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier io.github.christianvilen.mysli.rc" \
        -c "Set :CFBundleName Mysli RC" -c "Set :CFBundleDisplayName Mysli RC" "$APP/Contents/Info.plist"
fi

# Xcode signs Sparkle.framework when it copies it, but the helpers inside keep Sparkle's
# ad-hoc signature, which notarization rejects. Sign them inside out, as "Code Signing" in
# https://sparkle-project.org/documentation/sandboxing/ shows. Never use --deep: the
# Downloader keeps its own entitlements.
# A Mac can hold more than one Developer ID certificate, so select by team.
IDENTITY=$(security find-identity -v -p codesigning |
  awk '/Developer ID Application:.*\(AYBZ665Q8U\)/ && !id {id = $2} END {print id}')
if [ -z "$IDENTITY" ]; then
  echo "error: no valid Developer ID Application identity for team AYBZ665Q8U" >&2
  exit 1
fi
SPARKLE=$APP/Contents/Frameworks/Sparkle.framework
sign() { codesign -f -s "$IDENTITY" -o runtime --timestamp "$@"; }
sign "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"
# The seal of the app holds the old signature of the framework.
sign --entitlements Mysli/Mysli.entitlements "$APP"
