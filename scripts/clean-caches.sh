#!/bin/bash
# Moves the Xcode build folders of removed Mysli worktrees to the Trash. Xcode makes one
# folder in DerivedData for each checkout and never removes it.
#
# Usage: scripts/clean-caches.sh
set -euo pipefail

derived_data="$HOME/Library/Developer/Xcode/DerivedData"
one_day=86400
now=$(date +%s)
moved=0
kept=0

# Without an info.plist, nothing tells which checkout a folder belongs to, so a build that
# runs now could be using it.
builds_running=false
if pgrep -x xcodebuild > /dev/null; then
    builds_running=true
fi

is_unused() {
    local folder=$1 workspace
    if workspace=$(plutil -extract WorkspacePath raw "$folder/info.plist" 2> /dev/null); then
        [ "$(basename "$workspace")" = Mysli.xcodeproj ] && [ ! -e "$workspace" ]
    else
        [ "$builds_running" = false ] && [ $((now - $(stat -f %m "$folder"))) -gt "$one_day" ]
    fi
}

for folder in "$derived_data"/Mysli-*; do
    # Xcode adds 28 letters to the project name. Another project can also start with "Mysli-".
    if ! [[ "$(basename "$folder")" =~ ^Mysli-[a-z]{28}$ ]] || [ ! -d "$folder" ] || [ -L "$folder" ]; then
        continue
    fi
    if is_unused "$folder"; then
        mv "$folder" "$HOME/.Trash/$(basename "$folder")-$(date +%Y%m%d-%H%M%S)"
        moved=$((moved + 1))
    else
        kept=$((kept + 1))
    fi
done

echo "Moved $moved old Mysli build folder(s) to the Trash and kept $kept."
