import Cocoa

struct MeetingAudioServices {
    /// Calls `deliver` with the count on the main actor, now or later. Returns the task that counts, or nil
    /// after a delivery at once.
    typealias Count = @MainActor (_ deliver: @escaping @MainActor (MeetingAudioUsage?) -> Void) -> Task<Void, Never>?

    var count: Count
    var cleanUp: @MainActor (MeetingAudioUsage) async -> MeetingAudioCleanupResult?
    var ask: MeetingAudioAlert.Ask = MeetingAudioAlert.show

    static let inert = MeetingAudioServices(
        count: { deliver in
            deliver(MeetingAudioUsage(root: URL(fileURLWithPath: "/"), totalBytes: 0, cleanable: []))
            return nil
        },
        cleanUp: { _ in nil },
        ask: { _, _, answered in
            answered(false)
            return {}
        })

    static func countInTask(_ usage: @escaping @MainActor () async -> MeetingAudioUsage?) -> Count {
        { deliver in Task { deliver(await usage()) } }
    }
}

@MainActor
enum MeetingAudioAlert {
    /// Calls `answered` with true when the user chooses Move to Trash. The result ends the question as Cancel does.
    typealias Ask = @MainActor (NSWindow, MeetingAudioUsage, _ answered: @escaping @MainActor (Bool) -> Void) -> @MainActor () -> Void

    static func make(for usage: MeetingAudioUsage) -> NSAlert {
        let one = usage.cleanable.count == 1
        return MeetingTrashAlert.make(
            question: "Move the audio of \(one ? "1 meeting" : "\(usage.cleanable.count) meetings") to the Trash?",
            detail: "The audio takes \(MeetingAudioRow.size(usage.cleanableBytes)). This space is free only after you empty the Trash.\n\n"
                + "The transcripts, summaries, and notes stay. Without the audio, you cannot listen to \(one ? "this meeting" : "these meetings") or transcribe \(one ? "it" : "them") again.")
    }

    static func show(on window: NSWindow, usage: MeetingAudioUsage,
                     answered: @escaping @MainActor (Bool) -> Void) -> @MainActor () -> Void {
        let alert = make(for: usage)
        MeetingTrashAlert.show(alert, on: window, answered: answered)
        return { [weak window] in window?.endSheet(alert.window, returnCode: .alertFirstButtonReturn) }
    }
}

/// Shows the space that the meeting audio takes, with a button that offers to move the audio of finished
/// meetings to the Trash.
@MainActor
final class MeetingAudioRow: NSStackView {
    let button = NSButton(title: MeetingTrashAlert.menuItemTitle, target: nil, action: nil)
    let value = NSTextField(labelWithString: "")
    /// Hidden, except after a cleanup that did not move everything.
    let note = SettingsLayout.label("", size: 11, secondary: true)
    private let services: MeetingAudioServices
    private let announce: (String, NSAccessibilityPriorityLevel) -> Void
    private var shown: Shown = .counting
    private var activity: Activity = .idle
    private var countTask: Task<Void, Never>?
    private var countRequest = 0
    private var endAsk: (@MainActor () -> Void)?
    private var folderChangedDuringCleanup = false
    private weak var focusedInstead: NSView?

    private enum Shown {
        case counting
        case unreadable
        case usage(MeetingAudioUsage)
    }

    private enum Activity {
        case idle
        case asking
        case cleaning
    }

    init(services: MeetingAudioServices,
         announce: @escaping (String, NSAccessibilityPriorityLevel) -> Void = MeetingControlsPanel.postAnnouncement) {
        self.services = services
        self.announce = announce
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        button.target = self
        button.action = #selector(clicked)
        button.bezelStyle = .rounded
        button.setAccessibilityLabel("Move the audio of finished meetings to the Trash")
        value.setAccessibilityLabel("Meeting audio")
        note.isHidden = true
        SettingsLayout.add(SettingsLayout.row("Meeting audio", value: value, control: button), to: self)
        SettingsLayout.add(note, to: self)
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Forgets the last count and note.
    func pageOpened() {
        shown = .counting
        note.isHidden = true
        refresh()
    }

    /// Also drops the note of a cleanup that still runs, because it is about the old folder.
    func folderChanged() {
        folderChangedDuringCleanup = true
        pageOpened()
    }

    /// Counts again, and shows the last count until then.
    func refresh() {
        countTask?.cancel()
        countRequest += 1
        let request = countRequest
        render()
        countTask = services.count { [weak self] usage in
            guard let self, request == countRequest else { return }
            shown = usage.map(Shown.usage) ?? .unreadable
            render()
            if let other = focusedInstead, button.isEnabled, window?.firstResponder === other {
                window?.makeFirstResponder(button)
            }
            focusedInstead = nil
        }
    }

    /// For a search result, whose focus goes to `other` while the button is off. The button takes the focus
    /// from it when the running count turns the button on.
    func takeFocusAfterCount(from other: NSView) {
        focusedInstead = button.isEnabled ? nil : other
    }

    /// Ends an open question as Cancel does.
    func endQuestion() { endAsk?() }

    private var offer: MeetingAudioUsage? {
        guard activity != .cleaning, case .usage(let usage) = shown, !usage.cleanable.isEmpty else { return nil }
        return usage
    }

    private func render() {
        let text = switch shown {
        case .counting: "Counting…"
        case .unreadable: "\(Bundle.main.appName) cannot read the meetings folder"
        case .usage(let usage): Self.text(for: usage)
        }
        SettingsLayout.setValue(text, on: value)
        button.isEnabled = offer != nil
    }

    /// A dot between the sizes, because many languages write a size with a comma, as in "12,4 GB".
    static func text(for usage: MeetingAudioUsage, locale: Locale = .autoupdatingCurrent) -> String {
        let total = size(usage.totalBytes, locale: locale)
        let cleanable = size(usage.cleanableBytes, locale: locale)
        return switch usage.cleanable.count {
        case 0 where usage.totalBytes == 0: "None"
        case 0: "\(total) · none that can go to the Trash"
        case 1: "\(total) · \(cleanable) in 1 finished meeting"
        case let count: "\(total) · \(cleanable) in \(count) finished meetings"
        }
    }

    static func size(_ bytes: Int64, locale: Locale = .autoupdatingCurrent) -> String {
        bytes.formatted(.byteCount(style: .file).locale(locale))
    }

    @objc private func clicked() {
        guard activity == .idle, let usage = offer, let window = button.window else { return }
        activity = .asking
        let end = services.ask(window, usage) { [weak self] confirmed in
            guard let self, activity == .asking else { return }
            endAsk = nil
            guard confirmed else {
                activity = .idle
                return
            }
            activity = .cleaning
            folderChangedDuringCleanup = false
            note.isHidden = true
            render()
            Task { await self.cleanUp(usage) }
        }
        if activity == .asking { endAsk = end }
    }

    private func cleanUp(_ usage: MeetingAudioUsage) async {
        let result = await services.cleanUp(usage)
        activity = .idle
        if !folderChangedDuringCleanup, let text = result.flatMap(Self.problem) {
            note.stringValue = text
            note.isHidden = false
            announce(text, .high)
        }
        // The last count is wrong now, so it must not turn the button on.
        shown = .counting
        refresh()
    }

    /// What a cleanup left and what to do, or nil when it moved everything.
    static func problem(in result: MeetingAudioCleanupResult) -> String? {
        let appName = Bundle.main.appName
        func meetings(_ count: Int) -> String { count == 1 ? "1 meeting" : "\(count) meetings" }
        var lines: [String] = []
        if result.skipped > 0 {
            lines.append("\(meetings(result.skipped)) kept the audio, because something changed after the count or the meeting is in use. Wait until \(appName) finishes its work, then try again.")
        }
        if result.failed > 0 {
            lines.append("\(appName) could not move all the audio of \(meetings(result.failed)) to the Trash. Try again, or delete the audio in Finder.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
