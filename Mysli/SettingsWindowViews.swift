import Cocoa

/// The pages of the Settings window: General, Core (Meetings, Knowledge Bases, Dictation, AI),
/// Utilities (in `MysliTool` order), then Permissions and Help.
enum SettingsPage: CaseIterable {
    case general, meetings, knowledgeBases, dictation, ai, launcher, screenshots, clipboard, windows, keepAwake, permissions, help

    static func page(for tool: MysliTool) -> Self {
        switch tool {
        case .meetings: .meetings
        case .dictation: .dictation
        case .launcher: .launcher
        case .screenshots: .screenshots
        case .clipboard: .clipboard
        case .windows: .windows
        case .keepAwake: .keepAwake
        }
    }

    var tool: MysliTool? {
        switch self {
        case .meetings: .meetings
        case .dictation: .dictation
        case .launcher: .launcher
        case .screenshots: .screenshots
        case .clipboard: .clipboard
        case .windows: .windows
        case .keepAwake: .keepAwake
        case .general, .ai, .knowledgeBases, .permissions, .help: nil
        }
    }

    var title: String {
        switch self {
        case .general: "General"
        case .ai: "AI"
        case .knowledgeBases: "Knowledge Bases"
        case .permissions: "Permissions"
        case .help: "Help"
        default: tool?.title ?? ""
        }
    }

    var settingsPath: String { "Settings → \(title)" }

    var subtitle: String {
        switch self {
        case .general: "Start \(Bundle.main.appName) with your Mac, keep it up to date, or go through setup again. Changes save automatically."
        case .screenshots: "Capture an area or the screen, then draw, crop, or combine."
        case .clipboard: "Find and paste what you copied before."
        case .windows: "Move the active window with the keyboard."
        case .keepAwake: "Keep your Mac awake while a long task runs."
        case .meetings: "Record calls on this Mac. Your chosen AI writes summaries with optional knowledge base context."
        case .dictation: "Hold a key, speak, then release to paste."
        case .launcher: "Launch apps, search local files and front-app menus, insert emoji & symbols, run offline calculations, and trigger \(Bundle.main.appName) actions from the keyboard."
        case .ai: "Choose the AI tools for meeting summaries and dictation."
        case .knowledgeBases: "Connect local knowledge bases to give meeting summaries relevant context, widen Ask, and import glossary terms."
        case .permissions, .help: ""
        }
    }

    func icon(size: CGFloat) -> NSImage {
        if let tool { return tool.icon(size: size) }
        let symbol = switch self {
        case .ai: "sparkles"
        case .knowledgeBases: "books.vertical.fill"
        case .permissions: "lock.fill"
        case .help: "questionmark"
        default: "gearshape.fill"
        }
        return MysliTool.neutralIcon(symbolName: symbol, size: size, description: title)
    }

    var shortcuts: [(title: String, shortcuts: [HotkeyShortcut])] {
        switch self {
        case .screenshots: [("Capture an area", [.captureArea]), ("Capture the screen under the pointer", [.captureFullScreen])]
        case .clipboard: [("Open clipboard history", [.clipboardHistory])]
        case .windows: [
            ("Tile left", [.tileLeft]), ("Tile right", [.tileRight]),
            ("Tile top", [.tileTop]), ("Tile bottom", [.tileBottom]),
            ("Maximize or restore", [.maximize]), ("Center window", [.center])
        ]
        case .dictation: [("Alternative dictation key", [.dictation]), ("Cancel dictation", [.dictationEscape])]
        case .launcher: [("Open Launcher", [.openLauncher]), ("Open Emoji & Symbols", [.openEmojiPicker]), ("Open Search Menu Items", [.openMenuSearch]), ("Open File Search", [.openFileSearch])]
        default: []
        }
    }

    var guides: [(title: String, text: String)] {
        switch self {
        case .screenshots: [
            ("Screenshots and annotation", "Capture an area with Shift + Command + 4. Press Space before clicking to capture a window, or Escape to cancel. Shift + Command + 3 captures the screen under the pointer. Screenshots go to ~/Screenshots and the clipboard. Click a thumbnail to draw in red. Use Undo to remove a stroke. Click Crop and drag a box; move it or resize it with its handles. Click Crop again to return to drawing. Done saves the drawing and crop. The trash button removes the saved screenshot and clears its clipboard entry."),
            ("Combining screenshots", "Take two or more screenshots while their thumbnails are visible. Click Combine between two adjacent thumbnails to join those screenshots. Up to five thumbnails stay in the stack. A single thumbnail follows the duration above.")
        ]
        case .windows: [
            ("Window tiling", "Use Control + Option + an Arrow key to fill the left, right, top, or bottom half of a display. Repeat the same shortcut to step across onto the near half of the next display along that axis, with wrapping. Dragging the shared middle border between two side-by-side tiled windows resizes both together. Control + Option + Return maximizes the window; press it again to restore its previous frame. Control + Option + C centers the window without changing its size. A maximized window stays in place. Turn Window tiling off above to release these shortcuts.")
        ]
        case .clipboard: [
            ("Clipboard history", "Press Shift + Command + C. Type to filter recent copies, use the arrow keys to select an item, and press Return to paste. For rich text, choose whether to keep formatting; paste without formatting is selected first. Escape goes back or closes the panel. History stays in memory until you quit. Turning Clipboard history off above clears it and releases its shortcut. Password-manager items marked as concealed or transient are not recorded.")
        ]
        case .keepAwake: [
            ("Keep Awake", "Open the \(Bundle.main.appName) menu and choose 30m, 1h, 2h, or 4h. Choose ∞ to keep the session on until you turn it off. Choose Turn Off to end the session. Keep screen on prevents the display from sleeping while the session runs. Closing the lid still sleeps your Mac.")
        ]
        case .meetings: [
            ("Meeting notes", "Choose Start Recording Meeting in the menu. Allow Microphone and Screen Recording access when asked. The microphone records Me. Mac audio records Them. Use Pause, Resume, and Stop on the floating controls. The live draft stays in memory. While recording or paused, the pencil button opens the notes below the live transcript. People who can see your shared screen can see both. Typed notes save to notes.md and remain editable after Stop. Recent Meeting Notes reopens them. Update summary includes later edits without changing the transcript or word review. If a save fails, use Retry save. Processing waits for a successful save. After Stop, \(Bundle.main.appName) transcribes on this Mac and sends the transcript and saved typed notes to the summary tool. The complete optional background file also goes to the tool. Summary style chooses whether Automatic adapts sections to the call or uses a fixed template; Update Summary As in the meeting window regenerates one meeting in another style without changing the default. Automatic may use both providers. Choose one provider in Summary tool on the AI page to use it for each job. Claude API and Gemini API use your key from the same page. Find transcript.md and summary.md in the dated meeting folder. The audio stays in the audio folder of the meeting until you remove it. Meeting audio above shows the space that it takes. Move to Trash there moves the audio of finished meetings and keeps their text files. Check Words lets you correct suspect words. Update Notes rebuilds the transcript and summary from the heard copy and replaces transcript edits. With Calendar reminders on, a calendar event offers to start and stop recording. With Teams speaker names on, final remote lines can show names during recording and in the saved transcript.")
        ]
        case .permissions: [
            ("Permissions and shortcut setup", "\(MysliPermission.accessibility.title) allows window tiling and paste; Screen Recording allows screenshots and Mac audio. Microphone is needed for meetings and dictation. Fn dictation also needs Input Monitoring. Allow access in System Settings. If macOS already uses the screenshot shortcuts, the Screenshots page shows how to turn those macOS shortcuts off. Missing permissions and shortcut warnings appear in the \(Bundle.main.appName) menu. You can use this window without these permissions.")
        ]
        case .dictation: [
            ("Dictate and paste", "Hold Fn or Control + Option + D for at least 0.3 seconds. Release to transcribe with Whisper and optionally polish with the tool chosen on the AI page (Claude API, Gemini API, Claude Code, or Local only). Choose Automatic or a specific language in Language above; spoken formatting such as comma and new line applies only to English. Escape cancels. A hold stops after two minutes. A triangle means local text was pasted without polish; a cross means an error. A crossed-out microphone means that \(Bundle.main.appName) heard no speech; choose a different microphone on the General page or in the menu. Meetings use the same microphone. A raised hand means that the focus moved to another app or field before the paste, so nothing was pasted. A text that was not pasted is saved in Clipboard History while that tool is on. The last text also stays in memory: copy it from Home, or choose Paste Last Dictation in Launcher. Dictation never sends Return. During a meeting, the meeting microphone also records your dictated words.")
        ]
        case .launcher: [
            ("Launcher shortcuts and calculator", "Press Command + Space to open or close Launcher. Reopening within 10 seconds restores and selects your last query so typing replaces it immediately. Type to fuzzy-search apps, local files, System Settings panes, enabled \(Bundle.main.appName) actions, and recent meeting titles (meeting titles never appear when the search field is empty). Offline calculations and conversions appear inline in the search bar, for example 15% of 240, 12,5 * 4, 0xff to dec, 100 km/h in mph, 14:00 Helsinki in NYC, or today + 14 days, and pressing Return copies the answer. Press Command + Return to run an item's secondary action (such as Reveal in Finder), Command + Y to toggle Quick Look for a local file, or Command + K to open the full action menu (including Hide, Quit, and Force Quit for running apps). Everything runs offline on this Mac."),
            ("File Search", "Open Launcher and press Tab to switch to Files, or bind an optional direct shortcut above. Files mode shows matching local files and folders on the left with a live preview and metadata pane on the right; top file matches also appear below apps and actions in All mode without stealing Return from app hits. Press Return to open, Command + Return to reveal in Finder, Command + Y for Quick Look, or Command + K for Copy Path and Copy File. The file index stays in memory, excludes your active meetings folder by default, and skips thumbnails and Quick Look for iCloud placeholders so nothing downloads automatically."),
            ("Emoji & Symbols", "Press Control + Command + Space to open Emoji & Symbols directly, or open Launcher and press Tab to switch modes. Your Top 10 frequent and recent picks appear above categorized emoji and common symbols. Press Return to insert directly into the frontmost app when \(MysliPermission.accessibility.title) is granted (otherwise Return copies to the clipboard), or press Command + Return to copy without pasting. Press Command + K on a skin-tone-capable emoji to choose a one-off skin tone override without changing your default setting. Apple's built-in viewer stays available with Globe + E."),
            ("Search Menu Items", "Open Launcher and press Tab to switch to Search Menu Items, or bind an optional direct shortcut above. Search enabled items in the frontmost app's menu bar by command name or breadcrumb path, with shortcuts shown inline, and press Return to trigger the selected menu command. Search Menu Items uses \(MysliPermission.accessibility.title); when not granted, an inline row opens \(Bundle.main.appName)'s Permissions page. Menus are read on demand and never cached to disk or logged.")
        ]
        case .general, .ai, .knowledgeBases, .help: []
        }
    }
}

struct SettingsDisplayOptions: Equatable {
    var reduceTransparency: Bool
    var increaseContrast: Bool

    static var current: Self {
        Self(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
             increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    @MainActor
    static func apply(_ options: SettingsDisplayOptions, to root: NSView) {
        (root as? SettingsBackground)?.apply(options)
        (root as? SettingsGlass)?.apply(options)
        for child in root.subviews {
            apply(options, to: child)
        }
    }
}

final class SettingsBackground: NSView {
    private let effect = NSVisualEffectView()
    private var options = SettingsDisplayOptions.current

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        effect.material = .underWindowBackground
        effect.blendingMode = .behindWindow
        effect.state = .active
        SettingsLayout.fill(effect, in: self)
        apply(options)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(_ options: SettingsDisplayOptions) {
        self.options = options
        effect.isHidden = options.reduceTransparency
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = options.reduceTransparency ? NSColor.windowBackgroundColor.cgColor : nil
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply(options)
    }
}

final class SettingsGlass: NSView {
    let content = NSView()
    private let glass = NSGlassEffectView()
    private var options = SettingsDisplayOptions.current
    private var accentTint: NSColor?

    var glassTintColor: NSColor? { glass.tintColor }

    init(radius: CGFloat = 14) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        glass.style = .regular
        glass.cornerRadius = radius
        SettingsLayout.fill(glass, in: self)
        apply(options)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setTint(_ color: NSColor?) {
        guard color != accentTint else { return }
        accentTint = color
        apply(options)
    }

    func apply(_ options: SettingsDisplayOptions) {
        self.options = options
        glass.isHidden = options.reduceTransparency
        let parent: NSView = options.reduceTransparency ? self : glass
        // The glass keeps its content view inside a private holder view, so `content.superview` is never the glass.
        let inPlace = options.reduceTransparency ? content.superview === self : glass.contentView === content
        if !inPlace {
            glass.contentView = nil
            content.removeFromSuperview()
            if options.reduceTransparency { addSubview(content) } else { glass.contentView = content }
            content.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
                content.topAnchor.constraint(equalTo: parent.topAnchor),
                content.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
            ])
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            glass.tintColor = accentTint?.withAlphaComponent(0.16)
            if options.reduceTransparency {
                let base = NSColor.controlBackgroundColor
                layer?.backgroundColor = (accentTint.flatMap { base.blended(withFraction: 0.14, of: $0) } ?? base).cgColor
            } else {
                layer?.backgroundColor = nil
            }
            if let accentTint {
                layer?.borderWidth = options.increaseContrast ? 1.5 : 1.0
                layer?.borderColor = accentTint.withAlphaComponent(options.increaseContrast ? 0.85 : 0.42).cgColor
            } else {
                layer?.borderWidth = options.increaseContrast ? 1.5 : 0.5
                layer?.borderColor = (options.increaseContrast ? NSColor.labelColor : NSColor.labelColor.withAlphaComponent(0.12)).cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply(options)
    }
}

enum SettingsLayout {
    static let groupInset: CGFloat = 14
    static let popUpWidth: CGFloat = 180
    /// Fits "System Default (MacBook Pro Microphone)".
    static let microphonePopUpWidth: CGFloat = 264
    static let pageMaxWidth: CGFloat = 640

    static func stack(_ views: [NSView] = [], spacing: CGFloat = 12) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    static func label(_ text: String, size: CGFloat = 13, secondary: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size)
        label.textColor = secondary ? .secondaryLabelColor : .labelColor
        return label
    }

    static func fill(_ child: NSView, in parent: NSView, inset: CGFloat = 0) {
        fill(child, in: parent, insets: NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset))
    }

    static func fill(_ child: NSView, in parent: NSView, insets: NSEdgeInsets) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets.left),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets.right),
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: insets.top),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets.bottom)
        ])
    }

    static func replaceContent(in container: NSView, with child: NSView?) {
        container.subviews.forEach { $0.removeFromSuperview() }
        if let child {
            fill(child, in: container)
        }
    }

    /// Pins `child.widthAnchor` to `stack.widthAnchor`. Never combine with `stack.edgeInsets`
    /// (it breaks horizontal insets and jams children against the edge); pad via `SettingsLayout.fill(..., insets:)` instead.
    static func add(_ child: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(child)
        child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    static func column(_ views: [NSView], spacing: CGFloat = 6) -> NSView {
        let column = stack(spacing: spacing)
        for view in views { add(view, to: column) }
        return column
    }

    static func setValue(_ text: String, on field: NSTextField) {
        field.stringValue = text
        field.toolTip = text
        field.setAccessibilityValue(text)
    }

    /// Resizes the control it is given: small size, and pop-up buttons to one width.
    static func row(_ title: String, detail: String? = nil, control: NSView, popUpWidth: CGFloat = SettingsLayout.popUpWidth) -> NSView {
        row(title, secondLine: detail.map { label($0, size: 11, secondary: true) }, control: control, popUpWidth: popUpWidth)
    }

    /// A row with a value, such as a path, below its title. The value stays on one line and truncates in the middle.
    static func row(_ title: String, value: NSTextField, control: NSView) -> NSView {
        value.font = .systemFont(ofSize: 11)
        value.textColor = .secondaryLabelColor
        value.lineBreakMode = .byTruncatingMiddle
        value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        value.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        return row(title, secondLine: value, control: control)
    }

    /// A row whose second line the caller makes and can change later.
    static func row(_ title: String, secondLine: NSTextField?, control: NSView, popUpWidth: CGFloat = SettingsLayout.popUpWidth) -> NSView {
        let copy = stack(spacing: 4)
        add(label(title), to: copy)
        if let secondLine { add(secondLine, to: copy) }
        copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copy.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        copy.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        (control as? NSStackView)?.setHuggingPriority(.required, for: .horizontal)
        matchRowControls(in: control, popUpWidth: popUpWidth)
        let row = NSStackView(views: [copy, control])
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        return row
    }

    /// Gives the switches, buttons, and pop-up buttons of a row one height, and every pop-up button one width.
    private static func matchRowControls(in view: NSView, popUpWidth: CGFloat) {
        for case let control as NSControl in [view] + view.subviews {
            // System Settings rows use the mini switch beside small buttons and pop-up buttons.
            control.controlSize = control is NSSwitch ? .mini : .small
            if control is NSPopUpButton {
                control.setContentHuggingPriority(.defaultLow, for: .horizontal)
                control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                control.widthAnchor.constraint(equalToConstant: popUpWidth).isActive = true
            } else {
                control.setContentHuggingPriority(.required, for: .horizontal)
                control.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
        }
    }

    static func group(_ rows: [NSView]) -> SettingsGlass {
        let glass = SettingsGlass()
        let stack = stack(spacing: 6)
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let separator = NSBox()
                separator.boxType = .separator
                add(separator, to: stack)
            }
            add(row, to: stack)
        }
        fill(stack, in: glass.content, inset: groupInset)
        return glass
    }

    /// Puts a view at the trailing edge of a full-width line.
    static func trailing(_ view: NSView) -> NSView {
        let line = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        line.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(greaterThanOrEqualTo: line.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: line.trailingAnchor),
            view.topAnchor.constraint(equalTo: line.topAnchor),
            view.bottomAnchor.constraint(equalTo: line.bottomAnchor)
        ])
        return line
    }

    static func heading(_ title: String, symbol: String, color: NSColor) -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        icon.contentTintColor = .white
        icon.wantsLayer = true
        icon.layer?.backgroundColor = color.cgColor
        icon.layer?.cornerRadius = 7
        icon.imageScaling = .scaleProportionallyDown
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let title = label(title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let row = NSStackView(views: [icon, title])
        row.spacing = 9
        row.alignment = .centerY
        return row
    }

    static func sectionTitle(_ text: String) -> NSTextField {
        let title = label(text, secondary: true)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        return title
    }

    static func page(title: String, subtitle: String) -> NSStackView {
        let stack = stack(spacing: 8)
        let heading = label(title, size: 28)
        heading.font = .systemFont(ofSize: 28, weight: .bold)
        add(heading, to: stack)
        add(label(subtitle, secondary: true), to: stack)
        return stack
    }

    /// Scrolls a page with equal margins. A page with a `maxWidth` stays centered in a wider window.
    static func scroll(_ page: NSView, maxWidth: CGFloat? = nil) -> NSScrollView {
        let margin: CGFloat = 20
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        page.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(page)
        let fullWidth = page.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -2 * margin)
        // Above label hugging, but below the window size priorities. Higher, and a window
        // wider than the page's maximum width shrinks back to fit the page.
        fullWidth.priority = NSLayoutConstraint.Priority(450)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: document.topAnchor, constant: margin),
            page.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -margin),
            page.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            page.widthAnchor.constraint(lessThanOrEqualTo: document.widthAnchor, constant: -2 * margin),
            fullWidth,
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])
        if let maxWidth { page.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth).isActive = true }
        return scroll
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class TintedCardView: NSView {
    private let fillColor: NSColor
    private let fillAlpha: CGFloat
    private let borderColor: NSColor
    private let borderAlpha: CGFloat
    private let borderWidth: CGFloat

    init(cornerRadius: CGFloat,
         fillColor: NSColor,
         fillAlpha: CGFloat,
         borderColor: NSColor,
         borderAlpha: CGFloat,
         borderWidth: CGFloat = 0.75) {
        self.fillColor = fillColor
        self.fillAlpha = fillAlpha
        self.borderColor = borderColor
        self.borderAlpha = borderAlpha
        self.borderWidth = borderWidth
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        updateLayer()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.withAlphaComponent(fillAlpha).cgColor
            layer?.borderColor = borderColor.withAlphaComponent(borderAlpha).cgColor
            layer?.borderWidth = borderWidth
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayer()
    }
}

/// A note below a group. Its text lines up with the text inside the group, like a footer in System Settings.
final class SettingsNote: NSView {
    let label = SettingsLayout.label("", size: 11, secondary: true)

    var stringValue: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    init(_ text: String = "") {
        super.init(frame: .zero)
        label.stringValue = text
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsLayout.groupInset),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SettingsLayout.groupInset),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `text`, or hides the note when `text` is nil.
    func show(_ text: String?) {
        stringValue = text ?? ""
        isHidden = text == nil
    }
}

/// What Settings and onboarding say while a tool cannot work because its CLI is not installed, its API key
/// is not saved, or no Ollama model is chosen, or nil. Each call looks at the CLI files again. `hasKey` gives
/// the answer of the last key read, so that no call reads the Keychain on the main actor.
enum MissingToolNote {
    /// `keyRejected` is true while the last API request to that provider did not accept the saved key.
    static func dictation(for tool: DictationPolishTool, hasKey: (LLMProvider) -> Bool,
                          keyRejected: (LLMProvider) -> Bool, shellPaths: ShellToolPaths,
                          onDeviceAvailable: Bool = false) -> String? {
        let page = SettingsPage.ai.settingsPath
        func providerNote(for provider: LLMProvider) -> String? {
            if keyRejected(provider) {
                return "⚠️ \(provider.title) did not accept the API key, so dictated text is pasted without polish. "
                    + "Check the key in \(page)."
            }
            guard !hasKey(provider) else { return nil }
            return "⚠️ No API key is saved for \(provider.title), so dictated text is pasted without polish. "
                + "Add one in \(page)."
        }
        switch tool {
        case .claudeAPI:
            return providerNote(for: .anthropic)
        case .geminiAPI:
            return providerNote(for: .google)
        case .claudeCode:
            let claude = SummaryCLI.claude
            guard claude.installedPath(shellPath: shellPaths.path(for:)) == nil else { return nil }
            return "⚠️ \(claude.productName) is not installed, so dictated text is pasted without polish. "
                + "\(claude.setUpHint) Or choose another polish tool in \(page)."
        case .appleOnDevice:
            guard !onDeviceAvailable else { return nil }
            return "⚠️ \(tool.title) is not available on this Mac, so dictated text is pasted without polish. "
                + "Turn on Apple Intelligence in System Settings, or choose another polish tool in \(page)."
        case .localOnly:
            return nil
        }
    }

    static func summary(for tool: SummaryTool, hasKey: (LLMProvider) -> Bool, ollamaModel: String?,
                        shellPaths: ShellToolPaths, onDeviceAvailable: Bool = false) -> String? {
        let consequence = "so meetings get a transcript but no summary."
        if tool == .ollama {
            // Only a request shows whether the server works. `OllamaSettingsView` sends one and shows the answer.
            guard ollamaModel == nil else { return nil }
            return "⚠️ No Ollama model is chosen, \(consequence) Choose one in \(SettingsPage.ai.settingsPath)."
        }
        if tool == .appleOnDevice {
            guard !onDeviceAvailable else { return nil }
            return "⚠️ \(tool.title) is not available on this Mac, \(consequence) "
                + "Turn on Apple Intelligence in System Settings, or choose another summary tool in \(SettingsPage.ai.settingsPath)."
        }
        if let provider = tool.provider {
            guard !hasKey(provider) else { return nil }
            return "⚠️ No API key is saved for \(tool.title), \(consequence) Add one in \(SettingsPage.ai.settingsPath)."
        }
        let clis = tool.clis
        guard !clis.contains(where: { $0.installedPath(shellPath: shellPaths.path(for:)) != nil }) else { return nil }
        if clis.count == 1, let cli = clis.first {
            return "⚠️ \(cli.productName) is not installed, \(consequence) \(cli.setUpHint)"
        }
        return "⚠️ No summary tool is installed, \(consequence) "
            + "Install \(clis.map(\.installSource).joined(separator: ", or install ")). "
            + "Then open Terminal, run \(clis.map(\.rawValue).joined(separator: " or ")) once, and log in."
    }

    static func calendarStatus(for status: CalendarReminderController.Status) -> String {
        switch status {
        case .off, .ready: ""
        case .requestingAccess: "Asking for Calendar access…"
        case .calendarAccessRequired: "Allow Calendar access for \(Bundle.main.appName) in System Settings > Privacy & Security > Calendars."
        case .notificationsRequired: "Allow notifications for \(Bundle.main.appName) in System Settings > Notifications."
        case .readFailed: "\(Bundle.main.appName) could not read your calendars. It tries again every minute."
        case .notificationFailed: "\(Bundle.main.appName) could not show a calendar reminder. It tries again every minute."
        }
    }
}

extension NSPopUpButton {
    func addItems<Value>(_ items: [(String, Value)]) {
        for (title, value) in items {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = value
            menu?.addItem(item)
        }
    }

    /// Selects the item holding `value`. When `customTitle` is set, adds an item if missing.
    func select<Value: Equatable>(representedObject value: Value, customTitle: String? = nil) {
        if let customTitle, !itemArray.contains(where: { $0.representedObject as? Value == value }) {
            addItems([(customTitle, value)])
        }
        select(itemArray.first { $0.representedObject as? Value == value })
    }
}
