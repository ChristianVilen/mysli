#if DEBUG
import Cocoa

/// The application object of the unit test host. The user works on the same Mac while the tests run,
/// so the host never comes to the front, never takes the keyboard, and shows no window or Dock icon.
/// Inside the process, windows still report the same visibility, opacity, and key state.
///
/// The two private AppKit methods were seen in a real run on macOS 27.3. On a macOS without them, the
/// tests still work, but windows show. `scripts/check-test-focus.sh` measures this from the outside.
final class UnitTestApplication: NSApplication {
    /// Call before anything else reads `NSApplication.shared`, because the first caller decides the class.
    static func start() {
        precondition(shared is UnitTestApplication, "NSApplication.shared was made too early")
        keepWindowsOffTheScreen()
        keepTheKeyboardInTheFrontApp()
    }

    override func activate() {}
    override func activate(ignoringOtherApps flag: Bool) {}
    override func setActivationPolicy(_ activationPolicy: ActivationPolicy) -> Bool { true }

    /// AppKit asks this before it tells the window server to show a window. After "no", `isVisible` is
    /// still true, but `occlusionState` never contains `.visible`.
    private static func keepWindowsOffTheScreen() {
        let answer: @convention(block) (NSWindow) -> Bool = { _ in false }
        replace("_shouldReallyOrderWindow", of: NSWindow.self, types: "B16@0:8", with: answer)
    }

    /// A panel with `.nonactivatingPanel` takes the keyboard from the front app without an activation, so
    /// the overrides above do not stop it. AppKit does that here. After "no error", the panel becomes key
    /// inside this process only.
    private static func keepTheKeyboardInTheFrontApp() {
        let answer: @convention(block) (NSApplication, UInt32) -> Int32 = { _, _ in 0 }
        replace("_stealKeyFocusWithOptions:", of: NSApplication.self, types: "i20@0:8I16", with: answer)
    }

    private static func replace(_ name: String, of type: AnyClass, types: String, with block: Any) {
        guard let method = class_getInstanceMethod(type, NSSelectorFromString(name)),
              let encoding = method_getTypeEncoding(method), String(cString: encoding) == types else { return }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
}
#endif
