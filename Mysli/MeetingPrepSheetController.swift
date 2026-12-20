import Cocoa

/// Native macOS sheet for preparing for an upcoming calendar meeting.
/// Uses zero window-local key equivalents; Edit shortcuts route through `StatusMenu.applicationMenu()`.
@MainActor
final class MeetingPrepSheetController: NSWindowController, NSTextViewDelegate {
    let occurrence: CalendarOccurrence
    let titleLabel = NSTextField(wrappingLabelWithString: "")
    let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    let doneButton = NSButton(title: "Done", target: nil, action: nil)
    let autoRecordSwitch = NSSwitch()
    let loadingRow = NSStackView()
    let loadingSpinner = NSProgressIndicator()
    let lastTimeContainer = NSView()
    let relatedDocsContainer = NSView()
    let notesTextView = NSTextView()
    let draftBriefButton = NSButton(title: "Draft Brief", target: nil, action: nil)
    let briefSpinner = NSProgressIndicator()
    let briefErrorLabel = NSTextField(wrappingLabelWithString: "")
    let briefResultLabel = NSTextField(wrappingLabelWithString: "")
    let recordNowButton = NSButton(title: "Record Now", target: nil, action: nil)

    private(set) var context: MeetingPrepContext = .empty
    private(set) var actionCheckboxes: [(item: MeetingActionItem, button: NSButton)] = []
    private(set) var relatedDocButtons: [(doc: PrepRelatedDoc, button: NSButton)] = []
    private(set) var openFullNotesButton: NSButton?
    private(set) var loadTask: Task<Void, Never>?
    private(set) var briefTask: Task<Void, Never>?

    var isLoadingContext: Bool { loadTask != nil }
    var isGeneratingBrief: Bool { briefTask != nil }

    private let now: Date
    private let calendar: Calendar
    private let summaryTool: SummaryTool
    private let summaryEngines: @MainActor () async -> [SummaryEngine]
    private let loadContext: @Sendable () async -> MeetingPrepContext
    private let briefGenerator: any MeetingPrepBriefGenerating
    private let saveDebounce: Duration
    private let onSetAutoRecord: (Bool) -> Void
    private let onSaveNotes: (String) -> Void
    private let toggleActionItem: @MainActor (MeetingActionItem, Bool) throws -> Void
    private let openURL: (URL) -> Void
    private let onOpenMeeting: (MeetingFolder) -> Void
    private let onRecordNow: (String?) -> Void
    private let onDismiss: (NSWindow) -> Void

    private var completedActionItemKeys: Set<String> = []
    private var notesDirty = false
    private var notesSaveTask: Task<Void, Never>?
    private var dismissed = false
    private var displayOptions = SettingsDisplayOptions.current
    private var buttonHandlers: [ObjectIdentifier: () -> Void] = [:]

    init(occurrence: CalendarOccurrence,
         now: Date = Date(),
         calendar: Calendar = .current,
         isAutoRecordEnabled: Bool,
         initialNotes: String,
         summaryTool: SummaryTool,
         summaryEngines: @escaping @MainActor () async -> [SummaryEngine],
         loadContext: @escaping @Sendable () async -> MeetingPrepContext,
         briefGenerator: any MeetingPrepBriefGenerating,
         saveDebounce: Duration = .milliseconds(350),
         onSetAutoRecord: @escaping (Bool) -> Void,
         onSaveNotes: @escaping (String) -> Void,
         toggleActionItem: @escaping @MainActor (MeetingActionItem, Bool) throws -> Void = { item, done in
             try MeetingActionItemStateStore.setDone(done, for: item)
         },
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
         onOpenMeeting: @escaping (MeetingFolder) -> Void,
         onRecordNow: @escaping (String?) -> Void,
         onDismiss: @escaping (NSWindow) -> Void) {
        self.occurrence = occurrence
        self.now = now
        self.calendar = calendar
        self.summaryTool = summaryTool
        self.summaryEngines = summaryEngines
        self.loadContext = loadContext
        self.briefGenerator = briefGenerator
        self.saveDebounce = saveDebounce
        self.onSetAutoRecord = onSetAutoRecord
        self.onSaveNotes = onSaveNotes
        self.toggleActionItem = toggleActionItem
        self.openURL = openURL
        self.onOpenMeeting = onOpenMeeting
        self.onRecordNow = onRecordNow
        self.onDismiss = onDismiss

        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 620),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: true
        )
        sheet.isReleasedWhenClosed = false
        sheet.autorecalculatesKeyViewLoop = true
        sheet.minSize = NSSize(width: 500, height: 480)
        sheet.title = "Meeting Prep"
        super.init(window: sheet)

        buildUI(isAutoRecordEnabled: isAutoRecordEnabled, initialNotes: initialNotes)
        configureBriefAvailability()
        applyDisplayOptions(.current)
        startLoadingContext()
    }

    isolated deinit {
        notesSaveTask?.cancel()
        loadTask?.cancel()
        briefTask?.cancel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func focusInitialResponder() {
        window?.makeFirstResponder(notesTextView)
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        guard let root = window?.contentView else { return }
        SettingsDisplayOptions.apply(options, to: root)
    }

    override func cancelOperation(_ sender: Any?) {
        doneClicked()
    }

    func textDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextView) === notesTextView else { return }
        notesDirty = true
        scheduleNotesSave()
    }

    @discardableResult
    func startBriefGeneration() -> Task<Void, Never>? {
        if let briefTask { return briefTask }
        guard !isBriefUnsupportedOnDevice else { return nil }
        showBriefError(nil)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performBriefGeneration()
        }
        briefTask = task
        updateBriefBusyState()
        return task
    }

    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        flushPendingNotesSave()
        loadTask?.cancel()
        loadTask = nil
        briefTask?.cancel()
        briefTask = nil
        if let window { onDismiss(window) }
    }

    private func scheduleNotesSave() {
        notesSaveTask?.cancel()
        if saveDebounce <= .zero {
            flushPendingNotesSave()
            return
        }
        let delay = saveDebounce
        notesSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, !self.dismissed else { return }
            self.flushPendingNotesSave()
        }
    }

    private func flushPendingNotesSave() {
        notesSaveTask?.cancel()
        notesSaveTask = nil
        guard notesDirty else { return }
        notesDirty = false
        onSaveNotes(notesTextView.string)
    }

    private func startLoadingContext() {
        loadingRow.isHidden = false
        loadingSpinner.startAnimation(nil)
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self, loadContext] in
            let loaded = await loadContext()
            guard !Task.isCancelled, let self, !self.dismissed else { return }
            self.loadTask = nil
            self.loadingSpinner.stopAnimation(nil)
            self.loadingRow.isHidden = true
            self.renderContext(loaded)
        }
    }

    private func renderContext(_ loaded: MeetingPrepContext) {
        context = loaded
        completedActionItemKeys = Set(loaded.lastMeeting?.openActionItems.filter(\.isDone).map(\.key) ?? [])
        actionCheckboxes.removeAll()
        relatedDocButtons.removeAll()
        openFullNotesButton = nil
        buttonHandlers.removeAll()

        if let lastMeeting = loaded.lastMeeting {
            SettingsLayout.replaceContent(in: lastTimeContainer, with: buildLastTimeCard(lastMeeting))
            lastTimeContainer.isHidden = false
        } else {
            SettingsLayout.replaceContent(in: lastTimeContainer, with: nil)
            lastTimeContainer.isHidden = true
        }

        if !loaded.relatedDocs.isEmpty {
            SettingsLayout.replaceContent(in: relatedDocsContainer, with: buildRelatedDocsCard(loaded.relatedDocs))
            relatedDocsContainer.isHidden = false
        } else {
            SettingsLayout.replaceContent(in: relatedDocsContainer, with: nil)
            relatedDocsContainer.isHidden = true
        }

        applyDisplayOptions(displayOptions)
    }

    private func contextForBrief() -> MeetingPrepContext {
        guard let last = context.lastMeeting else { return context }
        let remainingOpen = last.openActionItems.filter { !completedActionItemKeys.contains($0.key) }
        let filteredLast = PreviousMeetingPrep(
            folder: last.folder,
            title: last.title,
            date: last.date,
            summaryExcerpt: last.summaryExcerpt,
            summaryBody: last.summaryBody,
            openActionItems: remainingOpen,
            carriedOverItems: last.carriedOverItems
        )
        return MeetingPrepContext(lastMeeting: filteredLast, relatedDocs: context.relatedDocs)
    }

    private var isBriefUnsupportedOnDevice: Bool {
        summaryTool == .appleOnDevice
    }

    private func configureBriefAvailability() {
        if isBriefUnsupportedOnDevice {
            draftBriefButton.isEnabled = false
            showBriefError(SummaryFailure.unsupportedOnDevice(.prepBrief).description)
        } else {
            draftBriefButton.isEnabled = true
            showBriefError(nil)
        }
    }

    private func performBriefGeneration() async {
        defer {
            briefTask = nil
            updateBriefBusyState()
        }

        if let pendingLoad = loadTask {
            await pendingLoad.value
        }
        guard !Task.isCancelled, !dismissed else { return }

        let engines = await summaryEngines()
        guard !Task.isCancelled, !dismissed else { return }
        if let unsupported = engines.unsupportedOnDeviceFailure(for: .prepBrief) {
            showBriefError(unsupported.map(\.description).joined(separator: "\n"))
            return
        }

        let outcome = await briefGenerator.generate(
            occurrence: occurrence,
            context: contextForBrief(),
            prepNotes: notesTextView.string,
            engines: engines
        )
        guard !Task.isCancelled, !dismissed else { return }

        switch outcome {
        case .generated(let markdown):
            showBriefError(nil)
            briefResultLabel.stringValue = Self.renderBriefBullets(markdown)
            briefResultLabel.isHidden = false
            draftBriefButton.title = "Regenerate"
        case .failed(let failures):
            if !failures.isEmpty {
                showBriefError(failures.map(\.description).joined(separator: "\n"))
            }
        case .cancelled:
            break
        }
    }

    private func updateBriefBusyState() {
        let busy = briefTask != nil
        draftBriefButton.isEnabled = !busy && !isBriefUnsupportedOnDevice
        if busy {
            briefSpinner.isHidden = false
            briefSpinner.startAnimation(nil)
        } else {
            briefSpinner.stopAnimation(nil)
            briefSpinner.isHidden = true
        }
    }

    private func showBriefError(_ message: String?) {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = trimmed?.isEmpty == false
        briefErrorLabel.stringValue = trimmed ?? ""
        briefErrorLabel.isHidden = !visible
    }

    @objc private func doneClicked() {
        dismiss()
    }

    @objc private func autoRecordToggled() {
        onSetAutoRecord(autoRecordSwitch.state == .on)
    }

    @objc private func draftBriefClicked() {
        startBriefGeneration()
    }

    @objc private func recordNowClicked() {
        flushPendingNotesSave()
        let trimmed = notesTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let notesToPass = trimmed.isEmpty ? nil : trimmed
        dismiss()
        onRecordNow(notesToPass)
    }

    @objc private func dynamicButtonClicked(_ sender: NSButton) {
        buttonHandlers[ObjectIdentifier(sender)]?()
    }

    private func buildUI(isAutoRecordEnabled: Bool, initialNotes: String) {
        guard let contentView = window?.contentView else { return }

        titleLabel.stringValue = occurrence.displayTitle
        titleLabel.font = .systemFont(ofSize: 18, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.stringValue = Self.formattedHeaderSubtitle(occurrence: occurrence, now: now, calendar: calendar)
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = ""
        doneButton.target = self
        doneButton.action = #selector(doneClicked)
        doneButton.setAccessibilityLabel("Done")
        doneButton.setContentHuggingPriority(.required, for: .horizontal)
        doneButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let titleColumn = SettingsLayout.column([titleLabel, subtitleLabel], spacing: 3)
        titleColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleColumn.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        (titleColumn as? NSStackView)?.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let header = NSStackView(views: [titleColumn, doneButton])
        header.orientation = .horizontal
        header.alignment = .top
        header.distribution = .fill
        header.spacing = 12

        autoRecordSwitch.controlSize = .mini
        autoRecordSwitch.state = isAutoRecordEnabled ? .on : .off
        autoRecordSwitch.target = self
        autoRecordSwitch.action = #selector(autoRecordToggled)
        autoRecordSwitch.setAccessibilityLabel("Auto-record when this meeting starts")

        let startClock = HomeFormatting.clockTime(occurrence.start, calendar: calendar)
        let autoRecordRow = SettingsLayout.row(
            "Auto-record when this meeting starts",
            detail: "Starts recording at \(startClock) with this title, series link, and your prep notes below.",
            control: autoRecordSwitch
        )
        let autoRecordCard = SettingsLayout.group([autoRecordRow])

        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .small
        loadingSpinner.isDisplayedWhenStopped = false
        let loadingLabel = SettingsLayout.label("Loading context from past meetings and knowledge bases…", size: 12, secondary: true)
        loadingRow.orientation = .horizontal
        loadingRow.alignment = .centerY
        loadingRow.spacing = 8
        loadingRow.setViews([loadingSpinner, loadingLabel], in: .leading)

        lastTimeContainer.isHidden = true
        relatedDocsContainer.isHidden = true

        let notesHeader = SettingsLayout.sectionTitle("Your Prep Notes")
        let notesScroll = Self.makeNotesScrollView(textView: notesTextView)
        notesTextView.string = initialNotes
        notesTextView.undoManager?.removeAllActions()
        notesTextView.delegate = self
        notesScroll.heightAnchor.constraint(equalToConstant: 96).isActive = true

        let notesCaption = SettingsLayout.label("Copied into notes.md when recording starts", size: 11, secondary: true)
        let notesSection = SettingsLayout.column([notesHeader, notesScroll, notesCaption], spacing: 6)

        let briefCard = buildAIBriefCard()

        let bodyStack = SettingsLayout.stack(spacing: 12)
        bodyStack.detachesHiddenViews = true
        for view in [autoRecordCard, loadingRow, lastTimeContainer, relatedDocsContainer, notesSection, briefCard] as [NSView] {
            SettingsLayout.add(view, to: bodyStack)
        }

        let scroll = SettingsLayout.scroll(bodyStack)

        let footerSeparator = NSBox()
        footerSeparator.boxType = .separator

        let privacyNote = SettingsLayout.label("Stays local unless you click Draft Brief.", size: 11.5, secondary: true)
        privacyNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        privacyNote.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        recordNowButton.bezelStyle = .rounded
        recordNowButton.bezelColor = .controlAccentColor
        recordNowButton.tintProminence = .primary
        recordNowButton.keyEquivalent = ""
        recordNowButton.target = self
        recordNowButton.action = #selector(recordNowClicked)
        recordNowButton.setAccessibilityLabel("Record Now")
        recordNowButton.setContentHuggingPriority(.required, for: .horizontal)
        recordNowButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let footerRow = NSStackView(views: [privacyNote, recordNowButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.distribution = .fill
        footerRow.spacing = 12

        let headerSeparator = NSBox()
        headerSeparator.boxType = .separator

        for view in [header, headerSeparator, scroll, footerSeparator, footerRow] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            header.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            header.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),

            headerSeparator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            headerSeparator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            headerSeparator.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),

            scroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor),

            footerSeparator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            footerSeparator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            footerRow.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            footerRow.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            footerRow.topAnchor.constraint(equalTo: footerSeparator.bottomAnchor, constant: 12),
            footerRow.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16)
        ])
    }

    private func buildLastTimeCard(_ last: PreviousMeetingPrep) -> SettingsGlass {
        let glass = SettingsGlass()
        let stack = SettingsLayout.stack(spacing: 8)

        let headingText: String
        if let date = last.date {
            headingText = "From Last Time (\(HomeFormatting.shortDate(date, calendar: calendar)))"
        } else {
            headingText = "From Last Time"
        }
        let heading = SettingsLayout.label(headingText, size: 13)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let openButton = NSButton(title: "Open full notes ›", target: nil, action: nil)
        openButton.isBordered = false
        openButton.font = .systemFont(ofSize: 12, weight: .medium)
        openButton.contentTintColor = .controlAccentColor
        openButton.keyEquivalent = ""
        openButton.setAccessibilityLabel("Open full notes from \(last.title)")
        openButton.setContentHuggingPriority(.required, for: .horizontal)
        openButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        bind(openButton) { [weak self] in
            guard let self else { return }
            self.dismiss()
            self.onOpenMeeting(last.folder)
        }
        openFullNotesButton = openButton

        let headerRow = NSStackView(views: [heading, openButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.distribution = .fill
        headerRow.spacing = 8
        SettingsLayout.add(headerRow, to: stack)

        if !last.summaryExcerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let excerpt = SettingsLayout.label(last.summaryExcerpt, size: 12.5)
            SettingsLayout.add(excerpt, to: stack)
        }

        if !last.openActionItems.isEmpty || !last.carriedOverItems.isEmpty {
            let divider = NSBox()
            divider.boxType = .separator
            SettingsLayout.add(divider, to: stack)

            let itemsHeading = SettingsLayout.label("Open action items", size: 11.5, secondary: true)
            itemsHeading.font = .systemFont(ofSize: 11.5, weight: .semibold)
            SettingsLayout.add(itemsHeading, to: stack)

            for item in last.openActionItems {
                let text = Self.formatActionItem(owner: item.owner, task: item.task)
                let checkbox = NSButton(checkboxWithTitle: text, target: nil, action: nil)
                checkbox.state = item.isDone ? .on : .off
                checkbox.keyEquivalent = ""
                checkbox.lineBreakMode = .byWordWrapping
                checkbox.setAccessibilityLabel(text)
                Self.styleCheckbox(checkbox, text: text, done: item.isDone)
                bind(checkbox) { [weak self, weak checkbox] in
                    guard let self, let checkbox else { return }
                    let nextDone = checkbox.state == .on
                    do {
                        try self.toggleActionItem(item, nextDone)
                        if nextDone {
                            self.completedActionItemKeys.insert(item.key)
                        } else {
                            self.completedActionItemKeys.remove(item.key)
                        }
                        Self.styleCheckbox(checkbox, text: text, done: nextDone)
                    } catch {
                        checkbox.state = nextDone ? .off : .on
                        Self.styleCheckbox(checkbox, text: text, done: !nextDone)
                    }
                }
                SettingsLayout.add(checkbox, to: stack)
                actionCheckboxes.append((item: item, button: checkbox))
            }

            for carried in last.carriedOverItems {
                let text = "• \(Self.formatActionItem(owner: carried.owner, task: carried.task))"
                let bullet = SettingsLayout.label(text, size: 12, secondary: true)
                SettingsLayout.add(bullet, to: stack)
            }
        }

        SettingsLayout.fill(stack, in: glass.content, inset: SettingsLayout.groupInset)
        return glass
    }

    private func buildRelatedDocsCard(_ docs: [PrepRelatedDoc]) -> SettingsGlass {
        let glass = SettingsGlass()
        let stack = SettingsLayout.stack(spacing: 8)

        let heading = SettingsLayout.label("Related in Knowledge Base", size: 13)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        SettingsLayout.add(heading, to: stack)

        for (index, doc) in docs.enumerated() {
            if index > 0 {
                let separator = NSBox()
                separator.boxType = .separator
                SettingsLayout.add(separator, to: stack)
            }
            let row = PrepRelatedDocRowButton(doc: doc)
            if let url = doc.fileURL {
                bind(row) { [weak self] in self?.openURL(url) }
            }
            SettingsLayout.add(row, to: stack)
            relatedDocButtons.append((doc: doc, button: row))
        }

        SettingsLayout.fill(stack, in: glass.content, inset: SettingsLayout.groupInset)
        return glass
    }

    private func buildAIBriefCard() -> SettingsGlass {
        let glass = SettingsGlass()
        let stack = SettingsLayout.stack(spacing: 8)
        stack.detachesHiddenViews = true

        let heading = SettingsLayout.label("AI Prep Brief", size: 13)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        heading.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        briefSpinner.style = .spinning
        briefSpinner.controlSize = .small
        briefSpinner.isDisplayedWhenStopped = false
        briefSpinner.isHidden = true

        draftBriefButton.bezelStyle = .rounded
        draftBriefButton.controlSize = .small
        draftBriefButton.keyEquivalent = ""
        draftBriefButton.target = self
        draftBriefButton.action = #selector(draftBriefClicked)
        draftBriefButton.setAccessibilityLabel("Draft AI Prep Brief")
        draftBriefButton.setContentHuggingPriority(.required, for: .horizontal)
        draftBriefButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let controlsStack = NSStackView(views: [briefSpinner, draftBriefButton])
        controlsStack.orientation = .horizontal
        controlsStack.alignment = .centerY
        controlsStack.spacing = 6

        let headerRow = NSStackView(views: [heading, controlsStack])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.distribution = .fill
        headerRow.spacing = 8

        let description = SettingsLayout.label(
            "Generates 3–5 prep bullets from the previous meeting, open action items, AI-enabled knowledge base excerpts, and your prep notes.",
            size: 11.5,
            secondary: true
        )

        briefErrorLabel.font = .systemFont(ofSize: 11.5)
        briefErrorLabel.textColor = .systemRed
        briefErrorLabel.isHidden = true

        briefResultLabel.font = .systemFont(ofSize: 12.5)
        briefResultLabel.textColor = .labelColor
        briefResultLabel.isSelectable = true
        briefResultLabel.isHidden = true

        for view in [headerRow, description, briefErrorLabel, briefResultLabel] as [NSView] {
            SettingsLayout.add(view, to: stack)
        }

        SettingsLayout.fill(stack, in: glass.content, inset: SettingsLayout.groupInset)
        return glass
    }

    private func bind(_ button: NSButton, handler: @escaping () -> Void) {
        button.target = self
        button.action = #selector(dynamicButtonClicked(_:))
        buttonHandlers[ObjectIdentifier(button)] = handler
    }

    static func formattedHeaderSubtitle(occurrence: CalendarOccurrence,
                                        now: Date,
                                        calendar: Calendar,
                                        locale: Locale = .current) -> String {
        let dayPrefix = calendar.isDate(occurrence.start, inSameDayAs: now)
            ? "Today"
            : HomeFormatting.weekdayShortDate(occurrence.start, calendar: calendar, locale: locale)
        let range = HomeFormatting.timeRange(start: occurrence.start, end: occurrence.end, calendar: calendar)
        var parts = ["\(dayPrefix), \(range)"]
        if occurrence.videoLink { parts.append("Video link") }
        if occurrence.seriesID != nil { parts.append("Recurring") }
        return parts.joined(separator: " · ")
    }

    private static func formatActionItem(owner: String?, task: String) -> String {
        if let owner = owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
            return "\(owner): \(task)"
        }
        return task
    }

    private static func styleCheckbox(_ button: NSButton, text: String, done: Bool) {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: done ? NSColor.secondaryLabelColor : NSColor.labelColor
        ]
        if done {
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        button.attributedTitle = NSAttributedString(string: text, attributes: attributes)
    }

    private static func renderBriefBullets(_ markdown: String) -> String {
        markdown
            .components(separatedBy: .newlines)
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    let body = SummaryPage.stripInlineMarkdown(String(trimmed.dropFirst(2)))
                    return "• \(body)"
                }
                return SummaryPage.stripInlineMarkdown(trimmed)
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func makeNotesScrollView(textView: NSTextView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.masksToBounds = true

        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = .systemFont(ofSize: 12.5)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel("Your prep notes")

        scroll.documentView = textView
        return scroll
    }
}
