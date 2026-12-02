#!/bin/bash
# Builds the Release app, signed with the Developer ID certificate in the
# keychain, into build/release. The justfile and the release workflow both use
# it, so a local test build and a public release have the same settings.
#
# Usage: scripts/build-release.sh [VERSION]
# VERSION is like 1.2.0, without the V of the tag. Without it, the app shows the
# newest tag plus -local (see the build phase of the Mysli target).
#
# The signing settings are here and not in the project file, so that a plain
# xcodebuild still works for a person who is not in the team.
# CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO keeps get-task-allow out, which
# notarization rejects.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-}"
VERSION_SETTINGS=()
if [ -n "$VERSION" ]; then
    if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "Bad version '$VERSION'. Use three numbers, for example 1.2.0." >&2
        exit 1
    fi
    # Sparkle compares CFBundleVersion, so it gets the same value.
    VERSION_SETTINGS=(MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$VERSION")
fi

xcodebuild -project Mysli.xcodeproj -scheme Mysli -configuration Release \
    -derivedDataPath build/release \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
    DEVELOPMENT_TEAM=AYBZ665Q8U ENABLE_HARDENED_RUNTIME=YES \
    OTHER_CODE_SIGN_FLAGS=--timestamp CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ${VERSION_SETTINGS[@]+"${VERSION_SETTINGS[@]}"} \
    clean build
