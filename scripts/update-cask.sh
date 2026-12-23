#!/bin/bash
# Sets the version and the checksum of the Homebrew cask, and pushes the change. Does nothing when
# the cask is already right, and refuses to set it back to an older version.
#
# Usage: scripts/update-cask.sh TAG SHA256 TAP_ADDRESS
set -euo pipefail

tag=$1
sha256=$2
address=$3

if ! [[ "$tag" =~ ^V[0-9]+\.[0-9]+\.[0-9]+$ && "$sha256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "Bad tag '$tag' or checksum '$sha256'." >&2
    exit 1
fi

tap=$(mktemp -d)
git clone --quiet --depth 1 "$address" "$tap"
cd "$tap"
cask=Casks/mysli.rb

current=$(sed -n 's/^ *version "\(.*\)"$/\1/p' "$cask")
if [ -z "$current" ]; then
    echo "Found no version in $cask." >&2
    exit 1
fi
if [ "$(printf '%s\n' "$tag" "$current" | sort -V | tail -1)" != "$tag" ]; then
    echo "The Homebrew cask has $current, which is newer than $tag. The cask stays as it is." >&2
    exit 1
fi

# The -i.old form works with the sed of macOS and of Linux.
sed -i.old -e "s/^\( *version\) \".*\"/\1 \"$tag\"/" -e "s/^\( *sha256\) \".*\"/\1 \"$sha256\"/" "$cask"
rm "$cask.old"
grep -qF "version \"$tag\"" "$cask"
grep -qF "sha256 \"$sha256\"" "$cask"

if git diff --quiet; then
    echo "The Homebrew cask already has $tag."
else
    git -c user.name=github-actions -c user.email=actions@github.com commit --quiet -m "Update Mysli to $tag" "$cask"
    git push --quiet origin HEAD
    echo "Updated the Homebrew cask from $current to $tag."
fi
