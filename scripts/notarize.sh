#!/bin/bash
# Sends the app from scripts/build-release.sh to Apple for notarization and
# writes Mysli.zip in the repository root.
#
# Usage: scripts/notarize.sh <notarytool credentials>
#   local:  scripts/notarize.sh --keychain-profile mysli-notary
#   CI:     scripts/notarize.sh --apple-id … --password … --team-id …
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/release/Build/Products/Release/Mysli.app
ZIP=Mysli.zip

codesign --verify --deep --strict --verbose=2 "$APP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" "$@" --wait
xcrun stapler staple "$APP"
# Zip again, so that the zip holds the stapled ticket.
ditto -c -k --keepParent "$APP" "$ZIP"
spctl -a -vv "$APP"
