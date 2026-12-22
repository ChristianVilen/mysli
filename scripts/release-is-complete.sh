#!/bin/bash
# Prints "true" when the release of a tag is public and has all its files, and "false" when it does
# not. Fails when GitHub gives any other answer, because that could hide a complete release.
# Usage: scripts/release-is-complete.sh V1.2.3
set -euo pipefail

tag=$1
errors=$(mktemp)
trap 'rm -f "$errors"' EXIT

if ! assets=$(gh release view "$tag" --json assets,isDraft --jq 'select(.isDraft | not) | .assets[].name' 2> "$errors"); then
    if grep -q 'release not found' "$errors"; then
        echo false
        exit 0
    fi
    cat "$errors" >&2
    exit 1
fi

for file in Mysli.zip Mysli.dmg appcast.xml; do
    if ! grep -qxF "$file" <<< "$assets"; then
        echo false
        exit 0
    fi
done
echo true
