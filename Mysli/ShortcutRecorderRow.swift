import Cocoa
import Carbon.HIToolbox

/// A clickable button that displays a shortcut combination and captures a new key combination when active.
@MainActor
final class ShortcutRecorderButton: NSButton {
    private(set) var isRecording = false
    private(set) var currentCombination: KeyCombination?
    private var rowTitle = ""
    private var hasRendered = false
    private var monitor: Any?
    private var resignObserver: NSObjectProtocol?
    var onRecordingChanged: ((Bool) -> Void)?
    var onRecord: ((KeyCombination) -> Bool)?

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        target = self
        action = #selector(clicked)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 112).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit { stopMonitoring() }

    override var acceptsFirstResponder: Bool { true }

    func render(combination: KeyCombination?, rowTitle: String) {
        if hasRendered, currentCombination == combination, self.rowTitle == rowTitle, !isRecording { return }
        hasRendered = true
        self.currentCombination = combination
        self.rowTitle = rowTitle
        updateAppearance()
    }

    func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        window?.makeFirstResponder(self)
        startMonitoring()
        updateAppearance()
        onRecordingChanged?(true)
    }

    func cancelRecording() {
        guard isRecording else { return }
        endRecording()
    }

    func endRecording() {
        guard isRecording else { return }
        stopMonitoring()
        isRecording = false
        updateAppearance()
        onRecordingChanged?(false)
    }

    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard isRecording, event.type == .keyDown else { return false }
        let modifiers = KeyCombination.carbonModifiers(from: event.modifierFlags)
        if event.keyCode == UInt16(kVK_Escape), modifiers == 0 {
            cancelRecording()
            return true
        }
        guard let combination = KeyCombination.from(event: event) else {
            return true
        }
        if onRecord?(combination) == true {
            endRecording()
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyEvent(event) { return }
        super.keyDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, isRecording { cancelRecording() }
        return resigned
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, isRecording { cancelRecording() }
    }

    @objc private func clicked() {
        if isRecording {
            cancelRecording()
        } else {
            beginRecording()
        }
    }

    private func startMonitoring() {
        guard monitor == nil else { return }
        // A recording keeps every shortcut off, so it must not stay open while the user works in another app.
        if let window {
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelRecording() }
            }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, self.isRecording else { return false }
                return self.handleKeyEvent(event)
            }
            return consumed ? nil : event
        }
    }

    private func stopMonitoring() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }

    private func updateAppearance() {
        if isRecording {
            title = "Press shortcut…"
            contentTintColor = .controlAccentColor
            toolTip = "Press a new shortcut, or Escape to cancel"
            setAccessibilityLabel("\(rowTitle) shortcut, recording. Press a shortcut or Escape to cancel")
        } else if let combination = currentCombination {
            title = combination.displaySymbols
            contentTintColor = nil
            toolTip = "Click to change shortcut"
            setAccessibilityLabel("\(rowTitle) shortcut, \(combination.spokenName)")
        } else {
            title = "Not set"
            contentTintColor = .secondaryLabelColor
            toolTip = "Click to record a shortcut"
            setAccessibilityLabel("\(rowTitle) shortcut, Not set")
        }
    }
}

/// One customizable shortcut row on a tool's Settings page: title, inline validation error,
/// recorder button, unbind button, and reset-to-default button.
@MainActor
final class ShortcutRecorderRow: NSObject {
    private static let clearImage = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)!
    private static let resetImage = NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: nil)!

    let shortcut: HotkeyShortcut
    let rowTitle: String
    let recorder = ShortcutRecorderButton()
    let clearButton: NSButton
    let resetButton: NSButton
    let errorLabel: NSTextField
    private(set) var view: NSView!
    private let settings: Settings
    var onChange: (() -> Void)?
    var onRecordingChanged: ((ShortcutRecorderRow, Bool) -> Void)?

    var controls: [NSView] { [recorder, clearButton, resetButton] }

    init(title: String, shortcut: HotkeyShortcut, settings: Settings) {
        self.rowTitle = title
        self.shortcut = shortcut
        self.settings = settings
        clearButton = NSButton(image: Self.clearImage, target: nil, action: nil)
        resetButton = NSButton(image: Self.resetImage, target: nil, action: nil)
        errorLabel = SettingsLayout.label("", size: 11)
        super.init()

        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true

        clearButton.bezelStyle = .accessoryBarAction
        clearButton.isBordered = false
        clearButton.contentTintColor = .secondaryLabelColor
        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.toolTip = "Unbind shortcut"
        clearButton.setAccessibilityLabel("Unbind \(title) shortcut")

        resetButton.bezelStyle = .accessoryBarAction
        resetButton.isBordered = false
        resetButton.contentTintColor = .secondaryLabelColor
        resetButton.target = self
        resetButton.action = #selector(resetClicked)
        resetButton.toolTip = "Reset to default"
        resetButton.setAccessibilityLabel("Reset \(title) shortcut to default")

        recorder.onRecordingChanged = { [weak self] recording in
            guard let self else { return }
            if !recording { self.clearError() }
            self.onRecordingChanged?(self, recording)
        }
        recorder.onRecord = { [weak self] combination in
            guard let self else { return false }
            if let error = self.settings.setKeyCombination(combination, for: self.shortcut) {
                self.showError(error.message)
                return false
            }
            self.clearError()
            self.refresh()
            self.onChange?()
            return true
        }

        let cluster = NSStackView(views: [recorder, clearButton, resetButton])
        cluster.spacing = 6
        cluster.alignment = .centerY
        view = SettingsLayout.row(title, secondLine: errorLabel, control: cluster)
        refresh()
    }

    /// Reads the saved shortcut state without writing defaults.
    func refresh() {
        let state = settings.shortcutState(for: shortcut)
        recorder.render(combination: state.combination, rowTitle: rowTitle)
        clearButton.isEnabled = state.combination != nil
        resetButton.isEnabled = state.isCustomized
        if !recorder.isRecording { clearError() }
    }

    func cancelRecording() {
        recorder.cancelRecording()
    }

    private func showError(_ message: String) {
        errorLabel.stringValue = message
        errorLabel.isHidden = false
    }

    private func clearError() {
        guard !errorLabel.isHidden else { return }
        errorLabel.stringValue = ""
        errorLabel.isHidden = true
    }

    @objc private func clearClicked() {
        recorder.cancelRecording()
        clearError()
        settings.unbindShortcut(shortcut)
        refresh()
        onChange?()
    }

    @objc private func resetClicked() {
        recorder.cancelRecording()
        if let error = settings.resetShortcut(shortcut) {
            showError(error.message)
            return
        }
        clearError()
        refresh()
        onChange?()
    }
}
