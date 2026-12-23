#!/bin/bash
# Runs a test command and fails when a test host becomes the front app, takes the
# keyboard, shows a Dock icon, or shows a window that a person can see.
#
# Usage: scripts/check-test-focus.sh <command> [arguments...]
#   scripts/check-test-focus.sh just test-one SettingsWindowControllerTests
#
# Activations come from NSWorkspace notifications. Windows, Dock icons, and the
# keyboard focus are polled every 20 ms, so a shorter flash can be missed.
# The keyboard check uses a private macOS call, because a panel can take the
# keyboard while another app stays in front.
# It reads no window titles and takes no picture of the screen.
set -euo pipefail

[ $# -gt 0 ] || { echo "Usage: scripts/check-test-focus.sh <command> [arguments...]" >&2; exit 2; }

work=$(mktemp -d)
recorder=""
finish() {
    [ -z "$recorder" ] || kill "$recorder" 2>/dev/null || true
    rm -f "$work/recorder.swift" "$work/recorder" "$work/log" "$work/ready"
    rmdir "$work" 2>/dev/null || true
}
trap finish EXIT

cat > "$work/recorder.swift" <<'SWIFT'
import AppKit

setvbuf(stdout, nil, _IOLBF, 0)
let clock = DateFormatter()
clock.dateFormat = "HH:mm:ss.SSS"
func report(_ line: String) { print("\(clock.string(from: Date())) \(line)") }

/// Only a build product is a test host. The user's own Mysli and Mysli RC are not.
func isTestHost(_ app: NSRunningApplication) -> Bool {
    guard let path = app.bundleURL?.path else { return false }
    return path.contains("/Build/Products/") && path.hasSuffix("/Mysli.app")
}

let workspace = NSWorkspace.shared
let activations = workspace.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
) { note in
    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
    report("\(isTestHost(app) ? "BAD front" : "front") pid \(app.processIdentifier) \(app.localizedName ?? "?")")
}

var seenHosts: Set<pid_t> = []
var seenWindows: Set<Int> = []
var dockHosts: Set<pid_t> = []
var keyboardHost: pid_t?
var canReadKeyboard = false

typealias KeyFocusProcess = @convention(c) (UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt8>) -> Int32
typealias ProcessPID = @convention(c) (UnsafePointer<UInt64>, UnsafeMutablePointer<pid_t>) -> Int32
let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
let everyLibrary = UnsafeMutableRawPointer(bitPattern: -2)
let keyFocusProcess = dlsym(skyLight, "SLPSGetKeyFocusProcess").map { unsafeBitCast($0, to: KeyFocusProcess.self) }
let processPID = dlsym(everyLibrary, "GetProcessPID").map { unsafeBitCast($0, to: ProcessPID.self) }

func keyboardPID() -> pid_t? {
    guard let keyFocusProcess, let processPID else { return nil }
    var process: UInt64 = 0
    var flag: UInt8 = 0
    var pid: pid_t = 0
    guard keyFocusProcess(&process, &flag) == 0, processPID(&process, &pid) == 0 else { return nil }
    return pid
}

func isOnADisplay(_ box: CGRect) -> Bool {
    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &displays, &count)
    return !box.isEmpty && displays.prefix(Int(count)).contains { CGDisplayBounds($0).intersects(box) }
}

func poll() {
    let hosts = workspace.runningApplications.filter(isTestHost)
    let pids = Set(hosts.map(\.processIdentifier))
    for pid in pids.subtracting(seenHosts) { report("host pid \(pid)") }
    seenHosts.formUnion(pids)

    let regular = Set(hosts.filter { $0.activationPolicy == .regular }.map(\.processIdentifier))
    for pid in regular.subtracting(dockHosts) { report("BAD dock icon pid \(pid)") }
    dockHosts = regular

    let keyboard = keyboardPID()
    if keyboard != nil, !canReadKeyboard {
        canReadKeyboard = true
        report("keyboard focus can be read")
    }
    let host = keyboard.flatMap { pids.contains($0) ? $0 : nil }
    if let host, host != keyboardHost { report("BAD keyboard pid \(host)") }
    keyboardHost = host

    guard !pids.isEmpty,
          let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return }
    for window in windows {
        guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
              let number = window[kCGWindowNumber as String] as? Int,
              (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let box = CGRect(dictionaryRepresentation: bounds), isOnADisplay(box),
              seenWindows.insert(number).inserted else { continue }
        report("BAD window \(number) pid \(pid) layer \(window[kCGWindowLayer as String] ?? "?") \(box)")
    }
}

let timer = Timer(timeInterval: 0.02, repeats: true) { _ in poll() }
RunLoop.main.add(timer, forMode: .common)
FileManager.default.createFile(atPath: CommandLine.arguments[1], contents: nil)
withExtendedLifetime(activations) { RunLoop.main.run() }
SWIFT

swiftc -o "$work/recorder" "$work/recorder.swift"
"$work/recorder" "$work/ready" > "$work/log" &
recorder=$!
disown "$recorder"  # Without this, bash prints "Terminated" at the end.
until [ -e "$work/ready" ]; do
    kill -0 "$recorder" 2>/dev/null || { echo "The recorder did not start." >&2; exit 2; }
    sleep 0.1
done

status=0
"$@" || status=$?

kill -0 "$recorder" 2>/dev/null || { echo "The recorder stopped before the tests ended." >&2; exit 2; }

echo "--- Focus record"
cat "$work/log"
if ! grep -q " host pid " "$work/log"; then
    echo "No test host was seen, so this run proves nothing." >&2
    exit 2
fi
if ! grep -q "keyboard focus can be read" "$work/log"; then
    echo "This macOS did not say which app has the keyboard, so this run does not prove that part." >&2
    exit 2
fi
if grep -q " BAD " "$work/log"; then
    echo "A test host took the focus or showed something on the screen." >&2
    exit 1
fi
echo "The test hosts stayed out of sight."
exit "$status"
