#!/bin/bash
# Prints the folder with the Sparkle tools (generate_appcast, generate_keys). Downloads them the
# first time. The version is the same as the pinned Sparkle package of the Xcode project.
set -euo pipefail

version=2.10.1
sha256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27

folder="$HOME/Library/Caches/mysli-release/sparkle-$version"
if [ ! -d "$folder" ]; then
    download=$(mktemp -d)
    curl -fsSL -o "$download/sparkle.tar.xz" \
        "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz"
    echo "$sha256  $download/sparkle.tar.xz" | shasum -a 256 -c - >&2
    mkdir "$download/sparkle"
    tar -xf "$download/sparkle.tar.xz" -C "$download/sparkle"
    rm "$download/sparkle.tar.xz"
    mkdir -p "$(dirname "$folder")"
    # Last, so that a stopped download never looks complete.
    mv "$download/sparkle" "$folder"
fi
echo "$folder/bin"
