#!/bin/bash
# Makes a public release on this Mac: pushes the changelog, tests, builds, signs, and notarizes the
# exact commit in a copy of the repository, publishes the files, and updates the Homebrew cask and
# the website. A failed test stops it before it publishes a file.
#
# Usage: scripts/release.sh [patch|minor|major] [--dry-run]
#   --dry-run  Makes the signed and notarized files and the appcast, but publishes nothing.
#
# Run it again on the same commit after a stop. It keeps the version and does only the missing steps.
# .github/workflows/release.yml is the manual backup for a day when this Mac cannot make a release.
set -euo pipefail

github_repo=ChristianVilen/mysli
tap_repo=ChristianVilen/homebrew-mysli
export GH_REPO=$github_repo

cache="$HOME/Library/Caches/mysli-release"
copy="$cache/repo"
files="$cache/files"
logs="$cache/logs"
remembered="$cache/version"

bump=""
dry_run=false
is_public=false
notarize_pid=""

stop() {
    echo "" >&2
    echo "Stopped: $*" >&2
    exit 1
}

usage() {
    sed -n '/^# Usage/,/^#   --dry-run/s/^# //p' "$root/scripts/release.sh" >&2
    exit 2
}

on_exit() {
    local status=$?
    if [ -n "$notarize_pid" ]; then
        # The child first, because notarize.sh continues when only its parent ends.
        pkill -P "$notarize_pid" || true
        kill "$notarize_pid" 2> /dev/null || true
    fi
    if [ "$status" -ne 0 ] && [ "$dry_run" = false ] && [ -n "${tag:-}" ]; then
        if [ "$is_public" = true ]; then
            echo "$tag is public, but not every step is done. Run \`just release\` again on the same commit." >&2
        else
            echo "$tag is not public. Run \`just release\` again on the same commit to continue." >&2
        fi
    fi
}

parse_arguments() {
    local argument
    for argument in "$@"; do
        case "$argument" in
            patch | minor | major)
                [ -z "$bump" ] || usage
                bump=$argument
                ;;
            --dry-run) dry_run=true ;;
            *) usage ;;
        esac
    done
}

# A dry run goes on after a problem that only matters for a real release.
problem() {
    if [ "$dry_run" = true ]; then
        echo "Warning, a real release stops here: $*"
    else
        stop "$*"
    fi
}

log_duration() {
    printf '%s\t%s\n' "$1" "$2" >> "$logs/durations"
}

# Runs a command with its output in a log file, because a build prints thousands of lines.
run_step() {
    local title=$1 log="$logs/$2.log" started=$SECONDS
    shift 2
    echo "$title …"
    if ! "$@" > "$log" 2>&1; then
        tail -n 40 "$log" >&2
        stop "$title failed. The full log is $log"
    fi
    log_duration "$title" $((SECONDS - started))
}

# GitHub can need a moment until it shows a change that it just accepted.
retry() {
    local attempt
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        if "$@"; then
            return 0
        fi
        [ "$attempt" = 10 ] || sleep 6
    done
    return 1
}

check_repository() {
    local branch dirty behind
    branch=$(git branch --show-current)
    [ "$branch" = main ] || problem "this is the branch '$branch'. Switch to main."
    dirty=$(git status --porcelain -- ':!site/src/data/changelog.json')
    [ -z "$dirty" ] || problem "commit or stash the other changes first:"$'\n'"$dirty"
    if [ "$dry_run" = true ]; then
        echo "The dry run does not fetch. It uses the tags and origin/main that this checkout has."
    else
        git fetch origin main --tags --quiet
    fi
    behind=$(git rev-list --count HEAD..origin/main)
    [ "$behind" -eq 0 ] || problem "main is $behind commit(s) behind origin/main. Pull first."
}

# The version belongs to one commit: the tag on it, or the version that a stopped run chose for it.
choose_version() {
    local head_tag newest_tag old_commit="" old_bump="" old_version=""
    head_tag=$(git tag --points-at HEAD --list 'V*' --sort=-version:refname | sed -n 1p)
    newest_tag=$(git tag --list 'V*' --sort=-version:refname | sed -n 1p)
    complete=false

    if [ -n "$head_tag" ]; then
        [ "$head_tag" = "$newest_tag" ] || stop "this commit is $head_tag, and $newest_tag is newer."
        git diff --quiet HEAD -- site/src/data/changelog.json ||
            stop "$head_tag has its tag already. Commit the change of the changelog first. It then belongs to the next release."
        version=${head_tag#V}
        complete=$(scripts/release-is-complete.sh "$head_tag")
        is_public=$complete
        echo "This commit is $head_tag, so the version stays."
    else
        if [ -f "$remembered" ]; then
            read -r old_commit old_bump old_version < "$remembered"
        fi
        if [ "$old_commit" = "$(git rev-parse HEAD)" ] && [ "${bump:-$old_bump}" = "$old_bump" ] &&
            ! git rev-parse -q --verify "refs/tags/V$old_version" > /dev/null; then
            bump=$old_bump
            version=$old_version
            echo "Continues with V$version, which the last run chose for this commit."
        else
            bump=${bump:-patch}
            version=$(python3 scripts/changelog.py next-version "$bump")
            echo "The new version is V$version ($bump), after ${newest_tag:-no earlier release}."
        fi
    fi
    tag="V$version"
}

check_accounts_and_keys() {
    local repo tools key
    for repo in "$github_repo" "$tap_repo"; do
        [ "$(gh api "repos/$repo" --jq .permissions.push)" = true ] ||
            stop "gh cannot write to $repo. Log in with \`gh auth login\` or \`gh auth switch\`."
    done
    if [ "$complete" = true ]; then
        return
    fi
    scripts/developer-id-identity.sh > /dev/null
    xcrun notarytool history --keychain-profile mysli-notary > /dev/null ||
        stop "the notary profile does not work. Make it again: xcrun notarytool store-credentials mysli-notary"
    tools=$(scripts/sparkle-tools.sh)
    echo "Reads the Sparkle key. If macOS shows a Keychain window, click Always Allow."
    key=$("$tools/generate_keys" --account mysli -p)
    [ "$key" = "$(plutil -extract SUPublicEDKey raw Mysli/Info.plist)" ] ||
        stop "the Sparkle key in the Keychain is not the key of SUPublicEDKey in Mysli/Info.plist."
}

write_changelog() {
    local changelog=site/src/data/changelog.json draft_options=()
    if [ "$dry_run" = true ]; then
        cp "$changelog" "$cache/dry-run-changelog.json"
        changelog="$cache/dry-run-changelog.json"
        draft_options=(--yes)
    fi
    if python3 scripts/changelog.py has "$version" --file "$changelog"; then
        echo "Uses the changelog entry that exists for $tag."
    else
        python3 scripts/changelog.py draft "$version" --file "$changelog" ${draft_options[@]+"${draft_options[@]}"}
    fi
    python3 scripts/changelog.py validate --file "$changelog"
    if [ "$dry_run" = false ] && ! git diff --quiet HEAD -- "$changelog"; then
        git commit --quiet -m "Update changelog for $tag" -- "$changelog"
        echo "Committed the changelog."
    fi
    # Now, and not when it is needed, because the user can change the file while the release runs.
    python3 scripts/changelog.py render "$version" --file "$changelog" > "$cache/notes.md"
}

push_main() {
    local ahead
    ahead=$(git rev-list --count origin/main..HEAD)
    if [ "$dry_run" = true ]; then
        echo "Would push $ahead commit(s) and the changelog of $tag to main."
        return
    fi
    # Without a bump, the version came from the tag, which already keeps it.
    if [ -n "$bump" ] && [ "$complete" = false ]; then
        echo "$commit $bump $version" > "$remembered"
    fi
    if [ "$ahead" -gt 0 ]; then
        git push --quiet origin "$commit:refs/heads/main"
        echo "Pushed main."
    fi
}

make_copy() {
    if [ ! -d "$copy/.git" ]; then
        git clone --quiet --no-checkout "$root" "$copy"
    fi
    git -C "$copy" fetch --quiet --force --tags "$root" HEAD
    git -C "$copy" checkout --quiet --force --detach "$commit"
    # build/ stays, so that the packages do not download again.
    git -C "$copy" clean -ffdxq -e /build
}

files_are_ready() {
    [ "$(cat "$files/ready" 2> /dev/null)" = "$files_key" ] &&
        (cd "$files" && shasum -a 256 --status -c SHA256SUMS)
}

run_tests() {
    # The same lock as other Mysli test runs on this Mac, so that two never run at the same time.
    lockf /tmp/mysli-xcodebuild.lock xcodebuild -project Mysli.xcodeproj -scheme Mysli \
        -destination 'platform=macOS' -derivedDataPath build/tests \
        -parallel-testing-enabled YES -maximum-parallel-testing-workers 4 test
}

make_files() {
    local file
    files_key="$commit $version $(shasum -a 256 < "$cache/notes.md")"
    if files_are_ready; then
        echo "Uses the files that the last run made for this commit."
        return
    fi
    run_step "Repository rules" rules scripts/check-rules.sh
    run_step "Build and sign" build lockf /tmp/mysli-xcodebuild.lock scripts/build-release.sh "$version"

    # Together, because the notarization mostly waits for Apple.
    # Without the lock (9), which a notarytool that outlives a stopped run would keep.
    run_step "Notarize" notarize scripts/notarize.sh --keychain-profile mysli-notary 9>&- &
    notarize_pid=$!
    # Not check-tests.sh: a slow test on a busy Mac must not stop a release.
    run_step "Tests on this Mac" tests run_tests
    wait "$notarize_pid" || { notarize_pid=""; stop "no notarized files."; }
    notarize_pid=""

    # Not in the background, because the first use of the key can show a Keychain window.
    echo "Signs the appcast. If macOS shows a Keychain window, click Always Allow."
    run_step "Appcast" appcast scripts/make-appcast.sh "$tag" "$cache/notes.md" --account mysli

    mkdir -p "$files"
    rm -f "$files/ready"
    for file in Mysli.zip Mysli.dmg appcast.xml; do
        cp "$file" "$files/$file"
    done
    (cd "$files" && shasum -a 256 Mysli.zip Mysli.dmg appcast.xml > SHA256SUMS)
    # Last, so that a stopped run never looks ready.
    echo "$files_key" > "$files/ready"
}

uploaded_files_are_right() {
    local uploaded
    uploaded=$(gh release view "$tag" --json assets \
        --jq '.assets[] | "\(.digest | ltrimstr("sha256:"))  \(.name)"') &&
        [ "$(sort <<< "$uploaded")" = "$(sort "$files/SHA256SUMS")" ]
}

tag_is_on_commit() {
    [ "$(gh api "repos/$github_repo/commits/$tag" --jq .sha)" = "$commit" ]
}

publish() {
    local upload tagged started=$SECONDS
    upload=("$files/Mysli.zip" "$files/Mysli.dmg" "$files/appcast.xml")
    tagged=$(git -C "$root" ls-remote origin "refs/tags/$tag" | cut -f 1)
    if [ -n "$tagged" ] && [ "$tagged" != "$commit" ]; then
        stop "GitHub has the tag $tag on another commit, $tagged."
    fi

    if gh release view "$tag" > /dev/null 2>&1; then
        gh release edit "$tag" --target "$commit" --title "Mysli $tag" --notes-file "$cache/notes.md" > /dev/null
        gh release upload "$tag" "${upload[@]}" --clobber
    else
        gh release create "$tag" "${upload[@]}" --draft --target "$commit" \
            --title "Mysli $tag" --notes-file "$cache/notes.md" > /dev/null
    fi
    retry uploaded_files_are_right || stop "the files of the draft release are not the files on this Mac."

    # GitHub makes the tag now, on the target commit.
    gh release edit "$tag" --draft=false --latest > /dev/null
    is_public=true
    echo "$tag is public."
    retry tag_is_on_commit || stop "the tag $tag is not on the commit $commit. Check it on GitHub."
    git -C "$root" fetch --quiet origin "refs/tags/$tag:refs/tags/$tag"
    log_duration "Publish" $((SECONDS - started))
}

# Sets public_sha256. Everything after this uses the file that users get, not the file on this Mac.
check_public_zip() {
    local folder app
    # macOS empties the temporary folder by itself.
    folder=$(mktemp -d)
    retry curl -fsSL -o "$folder/Mysli.zip" "https://github.com/$github_repo/releases/download/$tag/Mysli.zip" ||
        stop "cannot download the public Mysli.zip."
    public_sha256=$(shasum -a 256 "$folder/Mysli.zip" | cut -d ' ' -f 1)
    ditto -x -k "$folder/Mysli.zip" "$folder"
    app="$folder/Mysli.app"
    codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[subject.OU] = "AYBZ665Q8U"' "$app"
    xcrun stapler validate -q "$app"
    spctl -a "$app"
    [ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version" ] ||
        stop "the public app does not have the version $version."
}

start_website() {
    local page
    page=$(curl -fsSL https://getmysli.app/changelog) || page=""
    if [[ "$page" == *"id=\"v${version//./-}\""* ]]; then
        echo "The website already shows $tag."
    else
        gh workflow run deploy-site.yml --ref main
        echo "Started the website deployment."
    fi
}

cask_is_right() {
    local cask
    cask=$(gh api -H "Accept: application/vnd.github.raw" "repos/$tap_repo/contents/Casks/mysli.rb") &&
        [[ "$cask" == *"version \"$tag\""* && "$cask" == *"sha256 \"$public_sha256\""* ]]
}

appcast_is_right() {
    local appcast
    appcast=$(curl -fsSL "https://github.com/$github_repo/releases/latest/download/appcast.xml") &&
        [[ "$appcast" == *"<sparkle:version>$version</sparkle:version>"* ]]
}

print_durations() {
    if [ -f "$logs/durations" ]; then
        echo ""
        awk -F '\t' '{ printf "  %-20s %d min %02d s\n", $1, $2 / 60, $2 % 60 }' "$logs/durations"
        printf '  %-20s %d min %02d s\n' "In total" $((SECONDS / 60)) $((SECONDS % 60))
    fi
}

finish_dry_run() {
    if [ "$complete" = false ]; then
        echo ""
        echo "The files are in $files:"
        cat "$files/SHA256SUMS"
        echo ""
        echo "Would create the release $tag on $commit with these files and these notes:"
        sed 's/^/  | /' "$cache/notes.md"
    fi
    echo "Would set the Homebrew cask in $tap_repo to $tag."
    echo "Would start deploy-site.yml, and then check the public files."
    print_durations
}

main() {
    root=$(cd "$(dirname "$0")/.." && pwd)
    parse_arguments "$@"
    cd "$root"
    mkdir -p "$logs"
    rm -f "$logs/durations"
    exec 9> "$cache/lock"
    lockf -s -t 0 9 || stop "another release runs on this Mac."
    trap on_exit EXIT

    check_repository
    choose_version
    check_accounts_and_keys
    if [ "$complete" = false ]; then
        write_changelog
    fi
    commit=$(git rev-parse HEAD)
    push_main

    # From here on, everything comes from the copy, so that the user can keep working in the repository.
    make_copy
    cd "$copy"

    if [ "$complete" = true ]; then
        echo "$tag is already public with all its files, so they stay as they are."
    else
        make_files
    fi
    if [ "$dry_run" = true ]; then
        finish_dry_run
        return
    fi
    if [ "$complete" = false ]; then
        publish
    fi

    check_public_zip
    # The website and the checks must not wait for a problem with Homebrew.
    local failed=false
    scripts/update-cask.sh "$tag" "$public_sha256" "https://github.com/$tap_repo.git" || failed=true
    start_website || failed=true
    if [ "$failed" = false ] && ! retry cask_is_right; then
        echo "The Homebrew cask does not have $tag with the checksum of the public file." >&2
        failed=true
    fi
    if ! retry appcast_is_right; then
        echo "The public appcast does not have $version." >&2
        failed=true
    fi
    [ "$failed" = false ] || stop "a step after the release failed."

    echo ""
    echo "Mysli $tag is released: https://github.com/$github_repo/releases/tag/$tag"
    echo "The public zip has the right signature, notarization, and checksum. The cask and the appcast have $tag."
    print_durations
}

# In one function and on one line with exit, because bash reads a script while it runs, and the user
# can switch the branch of this checkout in the meantime.
main "$@"; exit
