# shellcheck shell=bash
# What scripts/test-ui.sh and scripts/test-app.sh share: the Parallels test VM, and a test run in it.
# This file is sourced, not run. The script that sources it uses `set -euo pipefail`, is in the
# repository folder, and first sets `out`, the build folder that also gets the logs and the result.
# Setup and requirements: docs/testing-vm-parallels.md.

vm="${MYSLI_TEST_VM:-mysli-test-seed}"
vm_user="${MYSLI_TEST_VM_USER:-mysli}"
vm_key="${MYSLI_TEST_VM_KEY:-$HOME/.ssh/mysli_vm}"
target="$vm_user@$vm.local"

products="$out/Build/Products"
result="$out/Results.xcresult"
guide="See docs/testing-vm-parallels.md."

ssh_options=(
    -i "$vm_key"
    -o IdentitiesOnly=yes
    -o BatchMode=yes
    -o UserKnownHostsFile="$HOME/.ssh/mysli_vm_known_hosts"
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=3
    -o ServerAliveInterval=15
)

test_name=""
tests_running=false
status=0

in_vm() { ssh -n "${ssh_options[@]}" "$target" "$@"; }
copy() { rsync -a --delete -e "$(printf '%q ' ssh "${ssh_options[@]}")" "$@"; }
vm_is() { [[ "$(prlctl status "$vm" 2>/dev/null)" == *" $1" ]]; }
fail() { echo "$1" >&2; exit 1; }

# Sets test_name from the arguments of the script.
read_test_name() {
    [ "$#" -le 1 ] || fail "Give at most one test name."
    test_name="${1:-}"
    # The name goes into a shell command in the VM.
    [[ "$test_name" != *[!A-Za-z0-9_]* ]] || fail "A test name has only letters, digits, and underscores: $test_name"
}

# Runs a check every second until it passes or the limit in seconds is over.
wait_for() {
    local end=$((SECONDS + $1))
    shift
    until "$@"; do
        [ "$SECONDS" -lt "$end" ] || return 1
        sleep 1
    done
}

desktop_is_ready() {
    in_vm "[ \"\$(stat -f %Su /dev/console)\" = '$vm_user' ] && pgrep -qx Dock" 2>/dev/null
}

is_shut_down() {
    vm_is stopped && return
    # Sent again each time, because a VM that still starts does not answer yet.
    in_vm 'sudo -n shutdown -h now' >/dev/null 2>&1 || true
    vm_is stopped
}

check_vm_setup() {
    command -v prlctl >/dev/null || fail "prlctl is missing. Install Parallels Desktop Pro. $guide"
    [ -f "$vm_key" ] || fail "The SSH key $vm_key is missing. $guide"
    prlctl status "$vm" >/dev/null 2>&1 || fail "Parallels has no VM with the name $vm. $guide"
}

# A lock on a file descriptor lasts until the script ends, so it also covers the stop of the VM.
# Programs that can live longer than the script get no copy of it (9>&-).
lock_vm() {
    exec 9>>/tmp/mysli-test-vm.lock
    if ! lockf -s -t 0 9; then
        echo "Another run uses the test VM. Waiting for it to end..."
        lockf -s 9
    fi
}

# Runs the given function when the script ends, also after Ctrl-C.
at_end() {
    # A second Ctrl-C must not leave the VM on.
    # shellcheck disable=SC2064 # The name of the function must go into the trap now.
    trap "trap '' INT TERM HUP; $1" EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
}

start_vm() {
    echo "Starting $vm..."
    prlctl start "$vm" >/dev/null 9>&-
}

# Always succeeds, because it also runs at the end of the script. Check `vm_is stopped` after it.
shut_down_vm() {
    echo "Stopping $vm..."
    if ! wait_for 60 is_shut_down; then
        echo "$vm did not shut down in 60 s. Forcing it to stop." >&2
        prlctl stop "$vm" --kill >&2 || true
        wait_for 30 vm_is stopped || echo "$vm is still not stopped. It still uses memory." >&2
    fi
}

# Arguments: more settings for xcodebuild.
build_tests() {
    echo "Building..."
    mkdir -p "$out"
    rm -f "$products"/*.xctestrun
    if ! xcodebuild \
        -project Mysli.xcodeproj \
        -scheme MysliUITests \
        -derivedDataPath "$out" \
        -destination 'platform=macOS' \
        "$@" \
        build-for-testing > "$out/build.log" 2>&1 9>&-; then
        grep -E 'error:|\*\* ' "$out/build.log" >&2 || true
        fail "The build failed. Full log: $out/build.log"
    fi
}

wait_for_desktop() {
    wait_for 120 desktop_is_ready || fail "The desktop of $vm_user in $vm was not ready in 120 s. $guide"
}

warn_if_xcode_differs() {
    local xcode_here xcode_there
    xcode_here=$(xcodebuild -version | paste -sd ' ' -)
    xcode_there=$(in_vm 'xcodebuild -version' | paste -sd ' ' -) || fail "Xcode does not work in $vm. $guide"
    if [ "$xcode_here" != "$xcode_there" ]; then
        echo "Warning: this Mac has $xcode_here, but $vm has $xcode_there. $guide" >&2
    fi
}

copy_products() {
    in_vm 'mkdir -p MysliTest/Products'
    copy "$products/" "$target:MysliTest/Products/"
}

# Runs the tests in the VM and sets status. A run in which no test ran, or without a result, fails.
# Arguments: variables to set before xcodebuild, and more options for xcodebuild. Both can be empty.
run_tests() {
    local environment="$1" options="$2" vm_result
    echo "Testing in $vm..."
    # The result goes into the products folder in the VM, so that the next copy deletes it.
    vm_result="MysliTest/Products/Results-$(date +%Y%m%d-%H%M%S).xcresult"
    tests_running=true
    in_vm "$environment xcodebuild test-without-building -xctestrun MysliTest/Products/*.xctestrun \
        -destination platform=macOS -resultBundlePath $vm_result $options" 2>&1 \
        | tee "$out/test.log" \
        | { grep --line-buffered -E "^Test [Cc]ase .*(passed|failed|skipped)|error:|Executed |^\*\* " || true; } \
        || status=$?
    tests_running=false

    # xcodebuild can report success when no test matches.
    if [ "$status" -eq 0 ] && ! grep -qE 'Executed [1-9][0-9]* tests?,' "$out/test.log"; then
        echo "No test ran${test_name:+ with the name $test_name}." >&2
        status=1
    fi

    if copy "$target:$vm_result/" "$result/"; then
        echo "Result: $result"
    else
        echo "The result did not come back from $vm." >&2
        [ "$status" -ne 0 ] || status=1
    fi
}
