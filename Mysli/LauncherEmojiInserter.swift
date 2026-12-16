import AppKit
import ApplicationServices

/// Injectable seam for synthesizing direct Unicode text input via `CGEvent`.
protocol UnicodeKeystrokeSending {
    func sendUnicode(_ text: String) throws
}

/// Posts a modifier-free synthetic Unicode key event pair into the HID event tap.
final class CGEventUnicodeSender: UnicodeKeystrokeSending {
    enum Failure: Error {
        case emptyText
        case eventCreation
    }

    func sendUnicode(_ text: String) throws {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { throw Failure.emptyText }
        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
            throw Failure.eventCreation
        }

        // Clear flags so held launcher shortcut keys do not modify the synthesized glyph.
        keyDown.flags = []
        keyUp.flags = []
        keyDown.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        keyUp.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}

/// Inserts picked emoji or symbols into the frontmost app via direct Unicode key events or
/// transient paste-and-restore, falling back to plain clipboard copy when Accessibility is absent.
@MainActor
final class LauncherEmojiInserter {
    static let focusSettleDelay: TimeInterval = 0.05

    private let isAccessibilityTrusted: () -> Bool
    private let unicodeSender: any UnicodeKeystrokeSending
    private let pasteboard: any DictationPasting
    private let copyToPasteboard: (String) -> Void
    private let delay: @MainActor (@escaping @MainActor () -> Void) -> Void

    init(
        isAccessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        unicodeSender: any UnicodeKeystrokeSending = CGEventUnicodeSender(),
        pasteboard: any DictationPasting,
        copyToPasteboard: @escaping (String) -> Void,
        delay: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = LauncherEmojiInserter.defaultDelay
    ) {
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.unicodeSender = unicodeSender
        self.pasteboard = pasteboard
        self.copyToPasteboard = copyToPasteboard
        self.delay = delay
    }

    var canInsertDirectly: Bool {
        isAccessibilityTrusted()
    }

    func copy(_ text: String) {
        copyToPasteboard(text)
    }

    /// Inserts `text` after the caller dismisses the launcher panel.
    ///
    /// Calls `completion(true)` when direct Unicode typing or transient paste succeeded,
    /// or `completion(false)` when it fell back to copying `text` to the pasteboard.
    func insert(_ text: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !text.isEmpty else {
            completion?(false)
            return
        }

        guard isAccessibilityTrusted() else {
            copyToPasteboard(text)
            completion?(false)
            return
        }

        let unicodeSender = self.unicodeSender
        let pasteboard = self.pasteboard
        let copyToPasteboard = self.copyToPasteboard

        delay {
            if text.utf16.count == 1 {
                do {
                    try unicodeSender.sendUnicode(text)
                    completion?(true)
                    return
                } catch {
                    Log.launcher.error("Direct Unicode emoji insertion failed: \(ErrorTag(error))")
                }
            }

            guard let pasteText = PasteText(text) else {
                copyToPasteboard(text)
                completion?(false)
                return
            }

            Task { @MainActor in
                do {
                    try await pasteboard.paste(pasteText)
                    completion?(true)
                } catch {
                    Log.launcher.error("Pasteboard emoji insertion failed: \(ErrorTag(error))")
                    copyToPasteboard(text)
                    completion?(false)
                }
            }
        }
    }

    static func defaultDelay(_ work: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: focusSettleDelay, repeats: false) { _ in
            MainActor.assumeIsolated { work() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    static func systemCopyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    static func inert(canInsert: Bool = true) -> LauncherEmojiInserter {
        LauncherEmojiInserter(
            isAccessibilityTrusted: { canInsert },
            unicodeSender: InertUnicodeSender(),
            pasteboard: InertDictationPasteboard(),
            copyToPasteboard: { _ in },
            delay: { work in work() }
        )
    }
}

private struct InertUnicodeSender: UnicodeKeystrokeSending {
    func sendUnicode(_ text: String) throws {}
}

@MainActor
private final class InertDictationPasteboard: DictationPasting {
    var isBusy: Bool { false }
    func paste(_ text: PasteText) async throws {}
    func whenIdle() async {}
}
