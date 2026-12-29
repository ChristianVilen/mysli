import Cocoa

@MainActor
final class HomeView: NSView {
    var actions = HomeActions()
    var onControlsChanged: (() -> Void)?
    private(set) var snapshot = HomeSnapshot()
    private(set) var controls: [NSView] = []

    private var displayOptions = SettingsDisplayOptions.current
    private let rootStack = SettingsLayout.stack(spacing: 14)
    private let titleLabel = SettingsLayout.label("Home", size: 28)
    private let dateLabel = SettingsLayout.label("", size: 13, secondary: true)
    private let attentionStrip = HomeChipFlowView()
    private let quickAskContainer = NSView()
    private var quickAskBarStorage: HomeQuickAskBarView?
    private let quickActionsSection = SettingsLayout.stack(spacing: 6)
    private let quickActionsStrip = HomeChipFlowView()
    private let dictationHintLabel = SettingsLayout.label("", size: 11.5, secondary: true)
    private let liveRecordingContainer = NSView()
    private let heroContainer = NSView()
    private let recentHeader = NSView()
    private let allMeetingsButton = NSButton(title: "All Meetings ›", target: nil, action: nil)
    private let recentContainer = NSView()
    private let dictationSection = SettingsLayout.stack(spacing: 8)
    private let dictationContainer = NSView()

    var askField: NSTextField { ensureQuickAskBar().questionField }
    var askButton: NSButton { ensureQuickAskBar().askButton }

    /// What a button is for. It stays the same when a render makes the button again, also when its
    /// title or its row changes.
    private enum ControlID: Hashable {
        case named(String)
        case occurrence(CalendarOccurrence.ID, String)
        case meeting(MeetingFolder, String)
    }

    private var buttonHandlers: [ObjectIdentifier: () -> Void] = [:]
    private var controlIDs: [ObjectIdentifier: ControlID] = [:]
    private var hasRendered = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildSkeleton()
        render(snapshot)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        SettingsDisplayOptions.apply(options, to: self)
    }

    func render(_ snapshot: HomeSnapshot) {
        guard !hasRendered || snapshot != self.snapshot else { return }
        hasRendered = true
        self.snapshot = snapshot
        let focused = (window?.firstResponder as? NSButton).flatMap { controlIDs[ObjectIdentifier($0)] }
        buttonHandlers.removeAll()
        controlIDs.removeAll()
        var nextControls: [NSView] = []

        dateLabel.stringValue = HomeFormatting.headerDate(snapshot.now, calendar: snapshot.calendar)

        let chipButtons = snapshot.attentionItems.map { makeAttentionChip(for: $0) }
        attentionStrip.setChips(chipButtons)
        attentionStrip.isHidden = chipButtons.isEmpty
        nextControls.append(contentsOf: chipButtons)

        if snapshot.canAsk {
            let askBar = ensureQuickAskBar()
            askBar.updatePlaceholder(hasKnowledgeBases: snapshot.hasAskKnowledgeBases)
            quickAskContainer.isHidden = false
            nextControls.append(contentsOf: askBar.focusableControls)
        } else {
            quickAskContainer.isHidden = true
        }

        let quickButtons = snapshot.quickActions.map { makeQuickActionChip(for: $0) }
        quickActionsStrip.setChips(quickButtons)
        quickActionsStrip.isHidden = quickButtons.isEmpty
        let trimmedHint = snapshot.dictationHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasHint = trimmedHint?.isEmpty == false
        dictationHintLabel.stringValue = trimmedHint ?? ""
        dictationHintLabel.isHidden = !hasHint
        quickActionsSection.isHidden = quickButtons.isEmpty && !hasHint
        nextControls.append(contentsOf: quickButtons)

        if let live = snapshot.liveRecording {
            let (liveCard, liveControls) = buildLiveRecordingCard(live)
            SettingsLayout.replaceContent(in: liveRecordingContainer, with: liveCard)
            liveRecordingContainer.isHidden = false
            nextControls.append(contentsOf: liveControls)
        } else {
            SettingsLayout.replaceContent(in: liveRecordingContainer, with: nil)
            liveRecordingContainer.isHidden = true
        }

        if let (heroCard, heroControls) = buildHeroCard(for: snapshot) {
            SettingsLayout.replaceContent(in: heroContainer, with: heroCard)
            heroContainer.isHidden = false
            nextControls.append(contentsOf: heroControls)
        } else {
            SettingsLayout.replaceContent(in: heroContainer, with: nil)
            heroContainer.isHidden = true
        }

        nextControls.append(allMeetingsButton)
        // The first read is short, so its result comes without a loading mark before it.
        let recent = snapshot.recentMeetingsState == .loading ? nil : buildRecentMeetingsCard(for: snapshot)
        SettingsLayout.replaceContent(in: recentContainer, with: recent?.0)
        recentContainer.isHidden = recent == nil
        nextControls.append(contentsOf: recent?.1 ?? [])

        let trimmedDictation = snapshot.lastDictationText?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawDictation = trimmedDictation, !rawDictation.isEmpty {
            let (dictationCard, copyButton) = buildLastDictationCard(text: rawDictation)
            SettingsLayout.replaceContent(in: dictationContainer, with: dictationCard)
            dictationSection.isHidden = false
            nextControls.append(copyButton)
        } else {
            SettingsLayout.replaceContent(in: dictationContainer, with: nil)
            dictationSection.isHidden = true
        }

        SettingsDisplayOptions.apply(displayOptions, to: self)
        controls = nextControls
        onControlsChanged?()
        if let focused, let control = controls.first(where: { controlIDs[ObjectIdentifier($0)] == focused }) {
            window?.makeFirstResponder(control)
        }
    }

    private func buildSkeleton() {
        rootStack.detachesHiddenViews = true

        titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
        SettingsLayout.add(SettingsLayout.column([titleLabel, dateLabel], spacing: 2), to: rootStack)

        attentionStrip.isHidden = true
        SettingsLayout.add(attentionStrip, to: rootStack)

        quickAskContainer.isHidden = true
        SettingsLayout.add(quickAskContainer, to: rootStack)

        quickActionsSection.detachesHiddenViews = true
        quickActionsStrip.isHidden = true
        dictationHintLabel.isHidden = true
        SettingsLayout.add(quickActionsStrip, to: quickActionsSection)
        SettingsLayout.add(dictationHintLabel, to: quickActionsSection)
        quickActionsSection.isHidden = true
        SettingsLayout.add(quickActionsSection, to: rootStack)

        liveRecordingContainer.isHidden = true
        SettingsLayout.add(liveRecordingContainer, to: rootStack)
        SettingsLayout.add(heroContainer, to: rootStack)

        let recentTitle = SettingsLayout.sectionTitle("Recent Meetings")
        allMeetingsButton.isBordered = false
        allMeetingsButton.keyEquivalent = ""
        allMeetingsButton.font = .systemFont(ofSize: 12, weight: .medium)
        allMeetingsButton.contentTintColor = ReadableColor.text(.controlAccentColor, onFillAlpha: 0)
        allMeetingsButton.target = self
        allMeetingsButton.action = #selector(allMeetingsClicked)
        allMeetingsButton.setAccessibilityLabel("All Meetings")
        allMeetingsButton.setContentHuggingPriority(.required, for: .horizontal)
        allMeetingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        recentTitle.translatesAutoresizingMaskIntoConstraints = false
        allMeetingsButton.translatesAutoresizingMaskIntoConstraints = false
        recentHeader.addSubview(recentTitle)
        recentHeader.addSubview(allMeetingsButton)
        NSLayoutConstraint.activate([
            recentTitle.leadingAnchor.constraint(equalTo: recentHeader.leadingAnchor),
            recentTitle.centerYAnchor.constraint(equalTo: recentHeader.centerYAnchor),
            recentTitle.topAnchor.constraint(greaterThanOrEqualTo: recentHeader.topAnchor),
            recentTitle.bottomAnchor.constraint(lessThanOrEqualTo: recentHeader.bottomAnchor),
            allMeetingsButton.trailingAnchor.constraint(equalTo: recentHeader.trailingAnchor),
            allMeetingsButton.centerYAnchor.constraint(equalTo: recentHeader.centerYAnchor),
            allMeetingsButton.leadingAnchor.constraint(greaterThanOrEqualTo: recentTitle.trailingAnchor, constant: 8),
            allMeetingsButton.topAnchor.constraint(greaterThanOrEqualTo: recentHeader.topAnchor),
            allMeetingsButton.bottomAnchor.constraint(lessThanOrEqualTo: recentHeader.bottomAnchor)
        ])

        SettingsLayout.add(SettingsLayout.column([recentHeader, recentContainer], spacing: 8), to: rootStack)

        let dictationTitle = SettingsLayout.sectionTitle("Last Dictation")
        SettingsLayout.add(dictationTitle, to: dictationSection)
        SettingsLayout.add(dictationContainer, to: dictationSection)
        dictationSection.isHidden = true
        SettingsLayout.add(dictationSection, to: rootStack)

        SettingsLayout.fill(rootStack, in: self)
    }

    private func ensureQuickAskBar() -> HomeQuickAskBarView {
        if let quickAskBarStorage { return quickAskBarStorage }
        let bar = HomeQuickAskBarView()
        bar.onSubmit = { [weak self] query in
            self?.actions.onSubmitAsk(query)
        }
        SettingsLayout.fill(bar, in: quickAskContainer)
        quickAskBarStorage = bar
        return bar
    }

    private func makeAttentionChip(for item: HomeAttentionItem) -> NSButton {
        let tint: NSColor = switch item.kind {
        case .missingPermissions, .missingAITool: .systemOrange
        case .wordsToCheck: .controlAccentColor
        case .keepAwakeActive: .systemTeal
        case .updateReady: .controlAccentColor
        }
        let chip = HomeAttentionChipButton(title: item.title, symbolName: item.symbolName, tint: tint)
        chip.setAccessibilityLabel(item.accessibilityLabel)
        let id = switch item.kind {
        case .missingPermissions: "permissions"
        case .missingAITool: "AI tool"
        case .wordsToCheck: "words"
        case .keepAwakeActive: "stay awake"
        case .updateReady: "update"
        }
        if case .updateReady(_, waitingForIdle: true) = item.kind {
            chip.isEnabled = false
        }
        bind(chip, as: .named(id)) { [weak self] in
            guard let self else { return }
            switch item.kind {
            case .missingPermissions: self.actions.onOpenPermissions()
            case .missingAITool: self.actions.onOpenAI()
            case .wordsToCheck: self.actions.onOpenWordReview()
            case .keepAwakeActive: self.actions.onTurnOffKeepAwake()
            case .updateReady(_, waitingForIdle: false): self.actions.onRestartToUpdate()
            case .updateReady(_, waitingForIdle: true): break
            }
        }
        return chip
    }

    private func makeQuickActionChip(for action: HomeQuickAction) -> NSButton {
        let chip = HomeQuickActionChipButton(action: action)
        let id = switch action.kind {
        case .recordMeeting: "quick record"
        case .keepAwake: "quick keep awake"
        case .screenshot: "quick screenshot"
        case .clipboard: "quick clipboard"
        case .launcher: "quick launcher"
        }
        bind(chip, as: .named(id)) { [weak self] in
            guard let self else { return }
            switch action.kind {
            case .recordMeeting: self.actions.onStartAdHocRecording()
            case .keepAwake: self.actions.onToggleKeepAwake()
            case .screenshot: self.actions.onTakeScreenshot()
            case .clipboard: self.actions.onOpenClipboard()
            case .launcher: self.actions.onOpenLauncher()
            }
        }
        return chip
    }

    private func buildHeroCard(for snapshot: HomeSnapshot) -> (SettingsGlass, [NSView])? {
        if !snapshot.meetingsEnabled {
            return snapshot.liveRecording == nil ? buildMeetingsDisabledCard() : nil
        }
        if snapshot.calendarAccess == .full {
            if !snapshot.upcomingMeetings.isEmpty {
                return buildUpcomingMeetingsCard(
                    snapshot.upcomingMeetings,
                    now: snapshot.now,
                    calendar: snapshot.calendar,
                    isRecording: snapshot.liveRecording != nil
                )
            }
            return snapshot.liveRecording == nil ? buildNoMoreMeetingsCard() : nil
        }
        return snapshot.liveRecording == nil ? buildCalendarConnectCard() : nil
    }

    private func buildLiveRecordingCard(_ live: HomeLiveRecording) -> (SettingsGlass, [NSView]) {
        let glass = SettingsGlass()
        glass.setTint(.systemRed)

        let status = makeKickerLabel(
            symbolName: live.isPaused ? "pause.circle.fill" : "record.circle.fill",
            text: live.isPaused ? "Paused" : "Recording",
            color: .systemRed
        )
        let title = SettingsLayout.label(live.title, size: 16)
        title.font = .systemFont(ofSize: 16, weight: .semibold)

        let pauseTitle = live.isPaused ? "Resume" : "Pause"
        let pauseButton = makeActionButton(
            title: pauseTitle,
            symbolName: live.isPaused ? "play.fill" : "pause.fill",
            accessibilityLabel: live.isPaused ? "Resume Recording" : "Pause Recording"
        )
        bind(pauseButton, as: .named("pause")) { [weak self] in self?.actions.onTogglePauseRecording() }

        let showControls = makeActionButton(title: "Show Controls", accessibilityLabel: "Show Meeting Controls")
        bind(showControls, as: .named("controls")) { [weak self] in self?.actions.onShowRecordingControls() }

        let stop = makeActionButton(
            title: "Stop",
            symbolName: "stop.fill",
            prominentColor: .systemRed,
            accessibilityLabel: "Stop Recording"
        )
        bind(stop, as: .named("stop")) { [weak self] in self?.actions.onStopRecording() }

        let buttons = NSStackView(views: [pauseButton, showControls, stop])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let body = SettingsLayout.stack(spacing: 6)
        SettingsLayout.add(status, to: body)
        SettingsLayout.add(title, to: body)
        body.setCustomSpacing(10, after: title)
        body.addArrangedSubview(buttons)

        SettingsLayout.fill(body, in: glass.content, inset: SettingsLayout.groupInset)
        return (glass, [pauseButton, showControls, stop])
    }

    private func buildMeetingsDisabledCard() -> (SettingsGlass, [NSView]) {
        makeMessageCard(
            title: "Meetings is turned off",
            subtitle: "Turn Meetings on to record calls, see upcoming meetings, and write summaries.",
            buttonTitle: "Open Meetings",
            buttonAccessibilityLabel: "Open Meetings settings",
            action: { [weak self] in self?.actions.onOpenMeetingsSettings() }
        )
    }

    private func buildUpcomingMeetingsCard(_ upcoming: [HomeUpcomingMeeting],
                                           now: Date,
                                           calendar: Calendar,
                                           isRecording: Bool) -> (SettingsGlass, [NSView]) {
        let glass = SettingsGlass()
        glass.setTint(.controlAccentColor)

        var cardControls: [NSView] = []
        let stack = SettingsLayout.stack(spacing: 10)

        let (primaryView, primaryControls) = buildPrimaryUpcomingView(
            upcoming[0],
            now: now,
            calendar: calendar,
            isRecording: isRecording
        )
        SettingsLayout.add(primaryView, to: stack)
        cardControls.append(contentsOf: primaryControls)

        for later in upcoming.dropFirst().prefix(2) {
            let separator = NSBox()
            separator.boxType = .separator
            SettingsLayout.add(separator, to: stack)

            let (rowView, rowControls) = buildLaterUpcomingRow(later, calendar: calendar)
            SettingsLayout.add(rowView, to: stack)
            cardControls.append(contentsOf: rowControls)
        }

        SettingsLayout.fill(stack, in: glass.content, inset: SettingsLayout.groupInset)
        return (glass, cardControls)
    }

    private func buildPrimaryUpcomingView(_ item: HomeUpcomingMeeting,
                                          now: Date,
                                          calendar: Calendar,
                                          isRecording: Bool) -> (NSView, [NSView]) {
        let occurrence = item.occurrence
        var kickerParts: [String] = []
        if occurrence.start <= now {
            kickerParts.append("Now")
        } else if let countdown = HomeFormatting.relativeCountdown(until: occurrence.start, now: now) {
            kickerParts.append("Up next · \(countdown)")
        } else {
            kickerParts.append("Up next")
        }
        if item.isAutoRecordEnabled {
            kickerParts.append("Auto-record on")
        }

        let kicker = makeKickerLabel(
            symbolName: "calendar",
            text: kickerParts.joined(separator: " · "),
            color: .controlAccentColor
        )
        let title = SettingsLayout.label(occurrence.displayTitle, size: 16)
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        let meta = SettingsLayout.label(
            HomeFormatting.eventMetadata(occurrence, calendar: calendar, hasPrepNotes: item.hasPrepNotes),
            size: 12,
            secondary: true
        )

        let prep = makeActionButton(title: "Prep", accessibilityLabel: "Prep for \(occurrence.displayTitle)")
        bind(prep, as: .occurrence(occurrence.id, "prep")) { [weak self] in self?.actions.onPrepOccurrence(occurrence) }

        var actionButtons: [NSView] = [prep]
        if isRecording {
            if occurrence.start > now {
                let autoButton = makeAutoRecordButton(for: occurrence, enabled: item.isAutoRecordEnabled)
                bind(autoButton, as: .occurrence(occurrence.id, "auto-record")) { [weak self] in
                    self?.actions.onToggleAutoRecord(occurrence, !item.isAutoRecordEnabled)
                }
                actionButtons.append(autoButton)
            }
        } else if HomeFormatting.isImminent(occurrence, now: now) {
            let record = makeActionButton(
                title: "Record",
                symbolName: "record.circle",
                prominentColor: .controlAccentColor,
                accessibilityLabel: "Record \(occurrence.displayTitle)"
            )
            bind(record, as: .occurrence(occurrence.id, "record")) { [weak self] in self?.actions.onRecordOccurrence(occurrence) }
            actionButtons.append(record)
        } else {
            let autoButton = makeAutoRecordButton(for: occurrence, enabled: item.isAutoRecordEnabled)
            bind(autoButton, as: .occurrence(occurrence.id, "auto-record")) { [weak self] in
                self?.actions.onToggleAutoRecord(occurrence, !item.isAutoRecordEnabled)
            }
            actionButtons.append(autoButton)
        }

        let buttonRow = NSStackView(views: actionButtons)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        let container = SettingsLayout.stack(spacing: 4)
        SettingsLayout.add(kicker, to: container)
        SettingsLayout.add(title, to: container)
        SettingsLayout.add(meta, to: container)
        container.setCustomSpacing(10, after: meta)
        container.addArrangedSubview(buttonRow)
        return (container, actionButtons)
    }

    private func buildLaterUpcomingRow(_ item: HomeUpcomingMeeting,
                                       calendar: Calendar) -> (NSView, [NSView]) {
        let occurrence = item.occurrence
        let timeString = HomeFormatting.clockTime(occurrence.start, calendar: calendar)

        let timeLabel = NSTextField(labelWithString: timeString)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: occurrence.displayTitle)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let textColumn = SettingsLayout.stack(spacing: 2)
        textColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textColumn.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        textColumn.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        SettingsLayout.add(titleLabel, to: textColumn)

        var detailParts: [String] = []
        let extraMeta = HomeFormatting.eventMetadata(occurrence, hasPrepNotes: item.hasPrepNotes)
        if !extraMeta.isEmpty { detailParts.append(extraMeta) }
        if item.isAutoRecordEnabled {
            detailParts.append("Auto-record at \(timeString)")
        }
        if !detailParts.isEmpty {
            let detail = NSTextField(labelWithString: detailParts.joined(separator: " · "))
            detail.font = .systemFont(ofSize: 11, weight: item.isAutoRecordEnabled ? .medium : .regular)
            detail.textColor = item.isAutoRecordEnabled ? ReadableColor.text(.controlAccentColor) : .secondaryLabelColor
            detail.lineBreakMode = .byTruncatingTail
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            SettingsLayout.add(detail, to: textColumn)
        }

        let prep = makeActionButton(
            title: "Prep",
            controlSize: .small,
            accessibilityLabel: "Prep for \(occurrence.displayTitle)"
        )
        bind(prep, as: .occurrence(occurrence.id, "prep")) { [weak self] in self?.actions.onPrepOccurrence(occurrence) }

        let autoButton = makeAutoRecordButton(for: occurrence, enabled: item.isAutoRecordEnabled, controlSize: .small)
        bind(autoButton, as: .occurrence(occurrence.id, "auto-record")) { [weak self] in
            self?.actions.onToggleAutoRecord(occurrence, !item.isAutoRecordEnabled)
        }

        let actionsStack = NSStackView(views: [prep, autoButton])
        actionsStack.orientation = .horizontal
        actionsStack.spacing = 6
        actionsStack.setHuggingPriority(.required, for: .horizontal)
        actionsStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [timeLabel, textColumn, actionsStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        return (row, [prep, autoButton])
    }

    private func buildCalendarConnectCard() -> (SettingsGlass, [NSView]) {
        let glass = SettingsGlass()
        glass.setTint(.controlAccentColor)

        let title = SettingsLayout.label("Record a meeting or connect your calendar", size: 15)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let subtitle = SettingsLayout.label(
            "Turn on Calendar reminders in Meetings to see upcoming calls, prep from past notes, or auto-record at start.",
            size: 12,
            secondary: true
        )

        let calendarButton = makeActionButton(title: "Calendar", accessibilityLabel: "Open Calendar settings in Meetings")
        bind(calendarButton, as: .named("calendar")) { [weak self] in self?.actions.onOpenCalendarSettings() }

        let recordButton = makeActionButton(
            title: "Record",
            symbolName: "record.circle",
            prominentColor: .controlAccentColor,
            accessibilityLabel: "Start Recording Meeting"
        )
        bind(recordButton, as: .named("record")) { [weak self] in self?.actions.onStartAdHocRecording() }

        let buttons = NSStackView(views: [calendarButton, recordButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let body = SettingsLayout.stack(spacing: 6)
        SettingsLayout.add(title, to: body)
        SettingsLayout.add(subtitle, to: body)
        body.setCustomSpacing(10, after: subtitle)
        body.addArrangedSubview(buttons)

        SettingsLayout.fill(body, in: glass.content, inset: SettingsLayout.groupInset)
        return (glass, [calendarButton, recordButton])
    }

    private func buildNoMoreMeetingsCard() -> (SettingsGlass, [NSView]) {
        makeMessageCard(
            title: "No more meetings today",
            subtitle: "Start a recording anytime an ad-hoc call comes up.",
            buttonTitle: "Record",
            buttonSymbol: "record.circle",
            prominentColor: .controlAccentColor,
            buttonAccessibilityLabel: "Start Recording Meeting",
            action: { [weak self] in self?.actions.onStartAdHocRecording() }
        )
    }

    private func buildRecentMeetingsCard(for snapshot: HomeSnapshot) -> (SettingsGlass, [NSView]) {
        if snapshot.recentMeetingsState == .unreadable {
            return makeMessageCard(
                title: "The meetings folder cannot be read",
                subtitle: "Your meetings are not deleted. Check the permissions of the folder in Finder, or choose another folder.",
                titleSize: 13,
                titleWeight: .medium,
                subtitleSize: 11,
                buttonTitle: "Open Settings",
                buttonControlSize: .small,
                buttonAccessibilityLabel: "Open Meetings settings",
                action: { [weak self] in self?.actions.onOpenMeetingsSettings() }
            )
        }
        let visibleRecent = snapshot.liveRecording == nil
            ? snapshot.recentMeetings
            : snapshot.recentMeetings.filter { $0.status != .recording }
        let limited = Array(visibleRecent.prefix(HomeRecentMeetingLoader.limit))
        if limited.isEmpty {
            let showStartButton = snapshot.meetingsEnabled && snapshot.liveRecording == nil
            return makeMessageCard(
                title: "No meetings recorded yet",
                subtitle: "Recorded meetings appear here with summaries and word review.",
                titleSize: 13,
                titleWeight: .medium,
                subtitleSize: 11,
                buttonTitle: showStartButton ? "Start Recording" : nil,
                buttonControlSize: .small,
                buttonAccessibilityLabel: "Start Recording Meeting",
                action: showStartButton ? { [weak self] in self?.actions.onStartAdHocRecording() } : nil
            )
        }

        let glass = SettingsGlass()
        let stack = SettingsLayout.stack(spacing: 4)
        var rowControls: [NSView] = []

        var grouped: [(HomeFormatting.RecencyGroup, [HomeRecentMeeting])] = []
        for bucket in HomeFormatting.RecencyGroup.allCases {
            let matches = limited.filter {
                HomeFormatting.recencyGroup(for: $0.date, now: snapshot.now, calendar: snapshot.calendar) == bucket
            }
            if !matches.isEmpty {
                grouped.append((bucket, matches))
            }
        }

        let rowHorizontalInset: CGFloat = 6
        func insetHorizontally(_ child: NSView) -> NSView {
            let container = NSView()
            SettingsLayout.fill(child, in: container, insets: NSEdgeInsets(top: 0, left: rowHorizontalInset, bottom: 0, right: rowHorizontalInset))
            return container
        }

        for (groupIndex, (bucket, meetings)) in grouped.enumerated() {
            if groupIndex > 0 {
                let spacer = NSBox()
                spacer.boxType = .separator
                let wrappedSpacer = insetHorizontally(spacer)
                SettingsLayout.add(wrappedSpacer, to: stack)
                stack.setCustomSpacing(8, after: wrappedSpacer)
            }
            let heading = NSTextField(labelWithString: bucket.title.uppercased())
            heading.font = .systemFont(ofSize: 10.5, weight: .semibold)
            heading.textColor = ReadableColor.quiet
            SettingsLayout.add(insetHorizontally(heading), to: stack)

            for (rowIndex, meeting) in meetings.enumerated() {
                if rowIndex > 0 {
                    let separator = NSBox()
                    separator.boxType = .separator
                    SettingsLayout.add(insetHorizontally(separator), to: stack)
                }
                let timeLabel = HomeFormatting.recentMeetingTime(meeting.date, now: snapshot.now, calendar: snapshot.calendar)
                let showSendToKB = snapshot.canSendToKnowledgeBase
                    && meeting.status.isFinished
                    && meeting.filedInKnowledgeBases.isEmpty
                let rowView = HomeRecentMeetingRowView(
                    meeting: meeting,
                    timeText: timeLabel,
                    showSendToKB: showSendToKB
                )
                bind(rowView.rowButton, as: .meeting(meeting.folder, "open")) { [weak self] in self?.actions.onOpenMeeting(meeting.folder) }
                SettingsLayout.add(rowView, to: stack)
                rowControls.append(rowView.rowButton)
                if let sendButton = rowView.sendToKBButton {
                    bind(sendButton, as: .meeting(meeting.folder, "send")) { [weak self] in self?.actions.onSendMeetingToKB(meeting.folder) }
                    rowControls.append(sendButton)
                }
            }
        }

        let cardInset = SettingsLayout.groupInset - rowHorizontalInset
        SettingsLayout.fill(
            stack,
            in: glass.content,
            insets: NSEdgeInsets(top: SettingsLayout.groupInset - 2, left: cardInset, bottom: cardInset, right: cardInset)
        )
        return (glass, rowControls)
    }

    private func buildLastDictationCard(text: String) -> (SettingsGlass, NSButton) {
        let glass = SettingsGlass()
        let singleLine = HomeFormatting.collapsedSingleLine(text)
        let quote = NSTextField(labelWithString: "“\(singleLine)”")
        quote.font = .systemFont(ofSize: 12.5)
        quote.textColor = .labelColor
        quote.lineBreakMode = .byTruncatingTail
        quote.maximumNumberOfLines = 1
        quote.toolTip = text
        quote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        quote.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let copyButton = makeActionButton(title: "Copy", controlSize: .small, accessibilityLabel: "Copy last dictation")
        bind(copyButton, as: .named("copy dictation")) { [weak self] in self?.actions.onCopyLastDictation(text) }

        let row = NSStackView(views: [quote, copyButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 10

        SettingsLayout.fill(row, in: glass.content, inset: SettingsLayout.groupInset)
        return (glass, copyButton)
    }

    private func makeMessageCard(title: String,
                                 subtitle: String,
                                 titleSize: CGFloat = 15,
                                 titleWeight: NSFont.Weight = .semibold,
                                 subtitleSize: CGFloat = 12,
                                 buttonTitle: String? = nil,
                                 buttonSymbol: String? = nil,
                                 prominentColor: NSColor? = nil,
                                 buttonControlSize: NSControl.ControlSize = .regular,
                                 buttonAccessibilityLabel: String? = nil,
                                 action: (() -> Void)? = nil) -> (SettingsGlass, [NSView]) {
        let glass = SettingsGlass()
        let titleField = SettingsLayout.label(title, size: titleSize)
        titleField.font = .systemFont(ofSize: titleSize, weight: titleWeight)
        let subtitleField = SettingsLayout.label(subtitle, size: subtitleSize, secondary: true)

        let copy = SettingsLayout.column([titleField, subtitleField], spacing: titleSize <= 13 ? 2 : 3)
        copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copy.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        (copy as? NSStackView)?.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        if let buttonTitle, let action {
            let button = makeActionButton(
                title: buttonTitle,
                symbolName: buttonSymbol,
                prominentColor: prominentColor,
                controlSize: buttonControlSize,
                accessibilityLabel: buttonAccessibilityLabel ?? buttonTitle
            )
            bind(button, as: .named(title), handler: action)
            let row = NSStackView(views: [copy, button])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.distribution = .fill
            row.spacing = 12
            SettingsLayout.fill(row, in: glass.content, inset: SettingsLayout.groupInset)
            return (glass, [button])
        }

        SettingsLayout.fill(copy, in: glass.content, inset: SettingsLayout.groupInset)
        return (glass, [])
    }

    private func makeKickerLabel(symbolName: String, text: String, color: NSColor) -> NSView {
        let icon = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        icon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        icon.contentTintColor = color
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setAccessibilityElement(false)

        let label = SettingsLayout.label(text, size: 11.5)
        label.font = .systemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = ReadableColor.text(color)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [icon, label])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        return row
    }

    private func makeActionButton(title: String,
                                  symbolName: String? = nil,
                                  prominentColor: NSColor? = nil,
                                  controlSize: NSControl.ControlSize = .regular,
                                  accessibilityLabel: String) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = controlSize
        button.keyEquivalent = ""
        if let symbolName {
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            button.symbolConfiguration = NSImage.SymbolConfiguration(
                scale: controlSize == .small ? .small : .medium
            )
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
        }
        if let prominentColor {
            button.bezelColor = prominentColor
            button.tintProminence = .primary
        }
        button.setAccessibilityLabel(accessibilityLabel)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    private func makeAutoRecordButton(for occurrence: CalendarOccurrence,
                                      enabled: Bool,
                                      controlSize: NSControl.ControlSize = .regular) -> NSButton {
        let title = enabled ? "✓ Auto-record" : "Auto-record"
        let button = NSButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = controlSize
        button.keyEquivalent = ""
        // Accent blue signals an armed meeting; red is reserved for live recording.
        if enabled {
            button.bezelColor = .controlAccentColor
            button.tintProminence = .secondary
            let textColor = ReadableColor.text(.controlAccentColor, on: .button)
            button.contentTintColor = textColor
            button.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.systemFontSize(for: controlSize), weight: .medium),
                    .foregroundColor: textColor
                ]
            )
        }
        let stateDescription = enabled ? "on" : "off"
        button.setAccessibilityLabel("Auto-record \(occurrence.displayTitle), \(stateDescription)")
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    private func bind(_ button: NSButton, as id: ControlID, handler: @escaping () -> Void) {
        button.target = self
        button.action = #selector(dynamicButtonClicked(_:))
        controlIDs[ObjectIdentifier(button)] = id
        buttonHandlers[ObjectIdentifier(button)] = handler
    }

    @objc private func dynamicButtonClicked(_ sender: NSButton) {
        buttonHandlers[ObjectIdentifier(sender)]?()
    }

    @objc private func allMeetingsClicked() {
        actions.onOpenAllMeetings()
    }
}
