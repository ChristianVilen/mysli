import Cocoa

@MainActor
final class ProblemReportWindowController: NSWindowController, NSWindowDelegate, NSTextViewDelegate, WindowFinding {
    let answerScrollView = NSScrollView()
    let answerTextView = NSTextView()
    let reportScrollView = NSScrollView()
    let reportTextView = NSTextView()
    let privacyLabel = NSTextField(wrappingLabelWithString: "Nothing is sent until you send the email. The log hides names, titles, and paths.")
    let feedbackLabel = NSTextField(wrappingLabelWithString: "")
    let copyButton = NSButton(title: "Copy Report", target: nil, action: nil)
    let emailButton = NSButton(title: "Email Report…", target: nil, action: nil)
    let doneButton = NSButton(title: "Done", target: nil, action: nil)

    private let reader: any LogReading
    private let launchDate: Date
    private let processID: Int32
    private let now: () -> Date
    private let calendar: () -> Calendar
    private let mailer: ProblemReportMailer
    private let activation: OrdinaryWindowActivation
    private let present: (NSWindow) -> Void
    private let log: Log

    private var isOpen = false
    private var entryPoint: ProblemReportEntryPoint = .statusMenu
    private var context: ProblemReport.Context?
    private var logState: ProblemReportLog = .loading
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = UUID()

    init(reader: any LogReading,
         launchDate: Date,
         processID: Int32 = ProcessInfo.processInfo.processIdentifier,
         now: @escaping () -> Date = Date.init,
         calendar: @escaping () -> Calendar = { .current },
         mailer: ProblemReportMailer = ProblemReportMailer(),
         activation: OrdinaryWindowActivation = .shared,
         present: @escaping (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) },
         log: Log = .app) {
        self.reader = reader
        self.launchDate = launchDate
        self.processID = processID
        self.now = now
        self.calendar = calendar
        self.mailer = mailer
        self.activation = activation
        self.present = present
        self.log = log
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Report a Problem"
        window.minSize = NSSize(width: 540, height: 440)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent(in: window)
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var currentReport: ProblemReport? {
        context.map { ProblemReport(answer: answerTextView.string, context: $0, log: logState) }
    }

    func show(entryPoint: ProblemReportEntryPoint, context: ProblemReport.Context) {
        guard let window else { return }
        if !isOpen {
            answerTextView.string = ""
            answerTextView.undoManager?.removeAllActions()
        }
        isOpen = true
        self.entryPoint = entryPoint
        self.context = context
        showFeedback(nil)
        logState = .loading
        setActionsEnabled(false)
        renderReport()

        activation.open(window)
        present(window)
        window.makeFirstResponder(answerTextView)
        log.notice("Problem report opened: entry=\(entryPoint, privacy: .public)")

        loadLogs()
    }

    override func close() {
        cleanUpOnClose()
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        cleanUpOnClose()
    }

    func textDidChange(_ notification: Notification) {
        // The draft or the copy no longer matches the report, so Email Report… is the next step again.
        showFeedback(nil)
        renderReport()
    }

    @objc func showFind(_ sender: Any?) {
        window?.makeFirstResponder(reportTextView)
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        reportTextView.performFindPanelAction(item)
    }

    #if DEBUG
    /// For previews and snapshots only: fills the window without starting a log read.
    func applyPreviewState(answer: String, context: ProblemReport.Context, log: ProblemReportLog, feedback: String? = nil) {
        loadTask?.cancel()
        loadTask = nil
        self.context = context
        self.logState = log
        answerTextView.string = answer
        showFeedback(feedback)
        setActionsEnabled(log != .loading)
        renderReport()
    }
    #endif

    private func cleanUpOnClose() {
        guard isOpen else { return }
        isOpen = false
        loadGeneration = UUID()
        loadTask?.cancel()
        loadTask = nil
        if let window { activation.close(window) }
    }

    private func loadLogs() {
        loadTask?.cancel()
        let token = UUID()
        loadGeneration = token
        let date = now()
        let launch = launchDate
        let pid = processID
        let cal = calendar()
        loadTask = Task { [weak self, reader] in
            let loaded = await ProblemReport.loadLog(
                from: reader, now: date, launchDate: launch, processID: pid, calendar: cal
            )
            guard let self, isOpen, loadGeneration == token, !Task.isCancelled else { return }
            logState = loaded
            loadTask = nil
            setActionsEnabled(true)
            renderReport()
        }
    }

    private func setActionsEnabled(_ enabled: Bool) {
        emailButton.isEnabled = enabled
        copyButton.isEnabled = enabled
    }

    private func renderReport() {
        guard let text = currentReport?.fullText, reportTextView.string != text else { return }
        let visibleOrigin = reportScrollView.contentView.bounds.origin
        reportTextView.string = text
        reportScrollView.contentView.scroll(to: visibleOrigin)
        reportScrollView.reflectScrolledClipView(reportScrollView.contentView)
    }

    @objc private func emailClicked(_ sender: Any?) {
        guard let report = currentReport else { return }
        let entryPoint = entryPoint
        let outcome = mailer.email(report) { [weak self] in self?.emailEnded($0, entryPoint: entryPoint) }
        emailEnded(outcome, entryPoint: entryPoint)
        leaveAnswerField()
    }

    private func emailEnded(_ outcome: ProblemReportEmailOutcome, entryPoint: ProblemReportEntryPoint) {
        switch outcome {
        case .openedAppleMail:
            showFeedback("A draft is open in Mail. Send it there to finish.")
        case .openedMailtoWithClipboard:
            showFeedback("The full report is on your clipboard. Paste it into the email draft.")
        case .copiedFallback(let address):
            showFeedback("Could not open a mail app. The report is on your clipboard. Send it to \(address).")
        }
        log.notice("Problem report handed to mail: entry=\(entryPoint, privacy: .public), path=\(outcome.logPath, privacy: .public)")
    }

    @objc private func copyClicked(_ sender: Any?) {
        guard let report = currentReport else { return }
        mailer.copyToClipboard(report.fullText)
        showFeedback("Report copied to the clipboard.")
        log.notice("Problem report copied: entry=\(entryPoint, privacy: .public), path=copy")
        leaveAnswerField()
    }

    @objc private func doneClicked(_ sender: Any?) { close() }

    /// A click on a button leaves the cursor in the answer, where Return adds a line and does not press Done.
    private func leaveAnswerField() { window?.makeFirstResponder(nil) }

    /// The message shows together with Done, which is then the default button.
    private func showFeedback(_ message: String?) {
        feedbackLabel.stringValue = message ?? ""
        feedbackLabel.isHidden = message == nil
        doneButton.isHidden = message == nil
        emailButton.keyEquivalent = message == nil ? "\r" : ""
        doneButton.keyEquivalent = message == nil ? "" : "\r"
    }

    private func buildContent(in window: NSWindow) {
        guard let content = window.contentView else { return }

        let answerTitle = NSTextField(labelWithString: "What were you doing?")
        answerTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        let answerOptional = NSTextField(labelWithString: "Optional")
        answerOptional.font = .systemFont(ofSize: 12, weight: .regular)
        answerOptional.textColor = .secondaryLabelColor
        let answerHeader = NSStackView(views: [answerTitle, answerOptional])
        answerHeader.orientation = .horizontal
        answerHeader.alignment = .firstBaseline
        answerHeader.spacing = 6

        answerTextView.isEditable = true
        answerTextView.isSelectable = true
        answerTextView.isRichText = false
        answerTextView.allowsUndo = true
        answerTextView.font = .systemFont(ofSize: 13)
        answerTextView.textContainerInset = NSSize(width: 8, height: 8)
        answerTextView.isVerticallyResizable = true
        answerTextView.isHorizontallyResizable = false
        answerTextView.autoresizingMask = [.width]
        answerTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        answerTextView.textContainer?.widthTracksTextView = true
        answerTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        answerTextView.delegate = self
        answerTextView.setAccessibilityLabel("What were you doing?")

        answerScrollView.documentView = answerTextView
        answerScrollView.hasVerticalScroller = true
        answerScrollView.hasHorizontalScroller = false
        answerScrollView.borderType = .bezelBorder

        let reportTitle = NSTextField(labelWithString: "Report")
        reportTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        let reportSubtitle = NSTextField(labelWithString: "Everything below will be included.")
        reportSubtitle.font = .systemFont(ofSize: 12, weight: .regular)
        reportSubtitle.textColor = .secondaryLabelColor
        let reportHeader = NSStackView(views: [reportTitle, reportSubtitle])
        reportHeader.orientation = .horizontal
        reportHeader.alignment = .firstBaseline
        reportHeader.spacing = 6

        reportTextView.isEditable = false
        reportTextView.isSelectable = true
        reportTextView.isRichText = false
        reportTextView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        reportTextView.textContainerInset = NSSize(width: 10, height: 10)
        reportTextView.isVerticallyResizable = true
        reportTextView.isHorizontallyResizable = false
        reportTextView.autoresizingMask = [.width]
        reportTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        reportTextView.textContainer?.widthTracksTextView = true
        reportTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        reportTextView.usesFindBar = true
        reportTextView.isIncrementalSearchingEnabled = true
        reportTextView.setAccessibilityLabel("Full problem report")

        reportScrollView.documentView = reportTextView
        reportScrollView.hasVerticalScroller = true
        reportScrollView.hasHorizontalScroller = false
        reportScrollView.borderType = .bezelBorder
        reportScrollView.findBarPosition = .aboveContent

        privacyLabel.font = .systemFont(ofSize: 12)
        privacyLabel.textColor = .secondaryLabelColor
        privacyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        feedbackLabel.font = .systemFont(ofSize: 12)
        feedbackLabel.textColor = .labelColor
        feedbackLabel.isSelectable = true
        feedbackLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for (button, action) in [(copyButton, #selector(copyClicked(_:))), (emailButton, #selector(emailClicked(_:))),
                                 (doneButton, #selector(doneClicked(_:)))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        showFeedback(nil)

        let notes = NSStackView(views: [privacyLabel, feedbackLabel])
        notes.orientation = .vertical
        notes.alignment = .leading
        notes.spacing = 6

        let buttons = NSStackView(views: [copyButton, emailButton, doneButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10

        for view in [answerHeader, answerScrollView, reportHeader, reportScrollView, notes, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }

        let margin: CGFloat = 20
        NSLayoutConstraint.activate([
            answerHeader.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            answerHeader.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -margin),
            answerHeader.topAnchor.constraint(equalTo: content.topAnchor, constant: margin),

            answerScrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            answerScrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            answerScrollView.topAnchor.constraint(equalTo: answerHeader.bottomAnchor, constant: 6),
            answerScrollView.heightAnchor.constraint(equalToConstant: 84),

            reportHeader.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            reportHeader.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -margin),
            reportHeader.topAnchor.constraint(equalTo: answerScrollView.bottomAnchor, constant: 16),

            reportScrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            reportScrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            reportScrollView.topAnchor.constraint(equalTo: reportHeader.bottomAnchor, constant: 6),
            reportScrollView.bottomAnchor.constraint(equalTo: notes.topAnchor, constant: -12),

            notes.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            notes.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            notes.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -14),

            buttons.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: margin),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -margin),
        ])
    }
}
