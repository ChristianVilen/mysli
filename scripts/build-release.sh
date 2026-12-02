#!/bin/bash
# Builds the Release app, signed with the Developer ID certificate in the
# keychain, into build/release. The justfile and the release workflow both use
# it, so a local test build and a public release have the same settings.
#
# The signing settings are here and not in the project file, so that a plain
# xcodebuild still works for a person who is not in the team.
# CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO keeps get-task-allow out, which
# notarization rejects.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodebuild -project Mysli.xcodeproj -scheme Mysli -configuration Release \
    -derivedDataPath build/release \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
    DEVELOPMENT_TEAM=AYBZ665Q8U ENABLE_HARDENED_RUNTIME=YES \
    OTHER_CODE_SIGN_FLAGS=--timestamp CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    clean build
