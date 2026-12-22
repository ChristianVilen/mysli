import Carbon.HIToolbox
import Cocoa

/// Reads recording state from `recorder.controls` and owns only presentation.
/// Writes `Settings` only when a user drag or resize ends: tests run in the app with the
/// user's defaults, so launch and automatic moves must not write them.
///
/// It never calls `NSApp.activate` and never makes itself key when it appears, so the meeting
/// app keeps the keyboard. Unlike `ClipboardPanel`, it does not close on `resignKey`.
final class MeetingControlsPanel: FloatingPanel, MeetingNotesSlot {
    /// What the user asked to see. Transcript and Notes toggle independently; each new recording starts compact.
    private var showsTranscript = false
    private var showsNotes = false
    private var notesCount = 0
    private var splitStartRatio: CGFloat?
    private struct Placement {
        let frame: CGRect
        let pillHeight: CGFloat
        let pillTopRight: CGPoint
        /// Where the drawer is, or would be when it opens.
        let drawerAbove: Bool
    }

    private struct Shape: Equatable {
        /// What the pill draws.
        let status: MeetingControls.Status
        let content: PanelContent
        let liveStatus: LiveTranscript.Status?
        let hasSilentMicrophone: Bool
        let hasUnsavedNotes: Bool

        var isOpen: Bool { content != .none }
    }

    private let recorder: MeetingRecorder
    var onWriteNotes: (() -> Void)?
    var onSnapScreenshot: (() -> Void)?
    var onOpenUnsavedNotes: ((MeetingFolder) -> Void)?
    var onReportProblem: (() -> Void)?
    /// Written only when a user drag, resize, or translation choice ends, or by Restore Default
    /// Position, so a launch or the panel's own move never rewrites the saved preferences.
    private let settings: Settings
    private let screens: Screens
    private let liveTranslation: LiveTranslationController
    private let announce: (String, NSAccessibilityPriorityLevel) -> Void
    private let displayOptions: () -> (reduceMotion: Bool, reduceTransparency: Bool)
    private let constrainFrame: ((NSRect) -> NSRect)?

    /// Used only to announce changes; button actions read the recorder.
    private var announcedStatus: MeetingControls.Status?
    private var announcedSilentMicrophone = false
    private var sessionID: UUID?
    /// Reused during drag, resize, and screen changes to avoid rebuilding transcript rows.
    private var drawnShape: Shape?
    private var placement: Placement?
    private var targetFrame: CGRect?
    private var dragStart: CGPoint?
    private var dragCorner: CGPoint?
    private var resizeStart: (height: CGFloat, width: CGFloat, drawerAbove: Bool)?
    private var resizeHeight: CGFloat?
    private var notesWidth: CGFloat = 460

    private let root = RootView()
    let auroraRim = MeetingAuroraRimView()
    private var pillBackground: NSView?
    private let pill = MeetingPillView()
    private let spinner = NSProgressIndicator()
    private let mark = MeetingStatusMark()
    private let timeLabel = NSTextField.makeLabel(size: 13, weight: .semibold, digits: true)
    private let wordLabel = NSTextField.makeLabel(size: 13, weight: .semibold)
    private let statusStack = NSStackView()
    private let buttonsStack = NSStackView()
    private lazy var pauseButton = MeetingPanelButton(target: self, action: #selector(pauseClicked))
    private lazy var stopButton = MeetingPanelButton(target: self, action: #selector(stopClicked))
    private lazy var closeButton = MeetingPanelButton(target: self, action: #selector(closeClicked))
    private lazy var transcriptButton = MeetingPanelButton(target: self, action: #selector(transcriptClicked))
    private lazy var notesButton = MeetingPanelButton(target: self, action: #selector(notesClicked))
    private lazy var hideButton = MeetingPanelButton(target: self, action: #selector(hideClicked))
    private let buttonSeparator = MeetingPanelFill(color: .separatorColor, rounded: .none)
    private let noteLabel = NSTextField.makeWrappingLabel(size: 12, color: .secondaryLabelColor)
    /// The buttons below the note.
    private let actionsStack = NSStackView()
    private lazy var recordRestButton = MeetingPanelButton(target: self, action: #selector(recordRestClicked))
    private lazy var openNotesButton = MeetingPanelButton(target: self, action: #selector(openNotesClicked))
    private lazy var reportProblemButton = MeetingPanelButton(target: self, action: #selector(reportProblemClicked))
    private let drawer: MeetingTranscriptDrawer
    private let notesGrip = MeetingDrawerGrip()
    private let splitDivider = MeetingDrawerGrip()
    private var notesView: MeetingTypedNotesView?
    private var isClosingNotes = false
    var onCloseNotes: (() -> Void)?

    private var drawerGrip: MeetingDrawerGrip? {
        drawer.subviews.lazy.compactMap { $0 as? MeetingDrawerGrip }.first
    }

    /// Shows `view` in the floating panel (independently of the live transcript) and gives it the keyboard.
    func attachNotes(_ view: MeetingTypedNotesView) {
        // The user asked for the notes, so hidden controls show, also on a shared screen.
        if recorder.isControlsHidden { recorder.showControls() }
        if notesView !== view {
            notesView?.removeFromSuperview()
            notesView = view
            root.addSubview(view, positioned: .below, relativeTo: auroraRim)
            root.notes = view
        }
        let isCapturing = recorder.phase.isCapturing
        view.showsPinButton = isCapturing
        view.onSnapScreenshot = isCapturing ? onSnapScreenshot : nil
        view.onTimestampClick = isCapturing ? { [weak self] time in self?.jumpLiveTranscript(to: time) } : nil
        view.onContentCountChanged = { [weak self] count in self?.updateNotesCount(count) }
        updateNotesCount(view.session.contentCount)
        showsNotes = true
        drawnShape = nil
        reload()
        makeKeyAndOrderFront(nil)
        view.focus()
    }

    func detachNotes() {
        guard let view = notesView else { return }
        view.showsPinButton = false
        view.onSnapScreenshot = nil
        view.onTimestampClick = nil
        view.onContentCountChanged = nil
        notesView = nil
        showsNotes = false
        updateNotesCount(0)
        root.notes = nil
        view.removeFromSuperview()
        view.isHidden = false
        drawnShape = nil
        reload()
    }

    /// Brief visual feedback on the Notes button when a screenshot is attached while recording.
    func noteAttached(count: Int? = nil) {
        if let count {
            updateNotesCount(count)
        } else if let view = notesView {
            updateNotesCount(view.session.contentCount)
        } else {
            updateNotesCount(notesCount + 1)
        }
        guard !displayOptions().reduceMotion, let layer = notesButton.layer else { return }
        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 1.22
        pop.toValue = 1.0
        pop.damping = 14
        pop.stiffness = 320
        pop.duration = pop.settlingDuration
        layer.add(pop, forKey: "notes.attached.pop")
    }

    init(recorder: MeetingRecorder, settings: Settings, screens: Screens = SystemScreens(),
         liveTranslator: any LiveTranslating = AppleLiveTranslator(),
         liveRemoteWorker: LiveRemoteWhisperWorker? = nil,
         announce: @escaping (String, NSAccessibilityPriorityLevel) -> Void = MeetingControlsPanel.postAnnouncement,
         displayOptions: @escaping () -> (reduceMotion: Bool, reduceTransparency: Bool) = MeetingControlsPanel.systemDisplayOptions,
         mouseLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation },
         constrainFrame: ((NSRect) -> NSRect)? = nil) {
        self.recorder = recorder
        self.settings = settings
        self.screens = screens
        self.liveTranslation = LiveTranslationController(translator: liveTranslator,
                                                         targetLanguage: settings.liveTranslationTarget,
                                                         remoteWorker: liveRemoteWorker)
        self.announce = announce
        self.displayOptions = displayOptions
        self.constrainFrame = constrainFrame
        drawer = MeetingTranscriptDrawer(mouseLocation: mouseLocation, reduceMotion: { displayOptions().reduceMotion })
        super.init(contentRect: NSRect(x: 0, y: 0, width: Layout.recordingWidth, height: Layout.pillHeight))
        pill.mouseLocation = mouseLocation
        // Mysli never activates, and an NSPanel hides when its app deactivates.
        hidesOnDeactivate = false
        // A click on Pause or Stop leaves the keyboard with the meeting app.
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        autorecalculatesKeyViewLoop = true

        buildPill()
        liveTranslation.onChange = { [weak self] in self?.reload() }
        drawer.onHide = { [weak self] in
            self?.showsTranscript = false
            self?.reload()
        }
        drawer.onLiveLanguageOverrideChanged = { [weak self] code in
            self?.recorder.setLiveLanguageOverride(code)
        }
        drawer.onTranslationTargetChanged = { [weak self] target in
            guard let self else { return }
            self.settings.liveTranslationTarget = target
            self.liveTranslation.setTargetLanguage(target)
        }
        drawer.onResizeBegan = { [weak self] in self?.resizeBegan() }
        drawer.onResizeMoved = { [weak self] in self?.resizeMoved(by: $0) }
        drawer.onResizeEnded = { [weak self] in self?.resizeEnded() }
        notesGrip.onBegan = { [weak self] in self?.resizeBegan() }
        notesGrip.onMoved = { [weak self] in self?.resizeMoved(by: $0) }
        notesGrip.onEnded = { [weak self] in self?.resizeEnded() }
        notesGrip.setAccessibilityElement(true)
        notesGrip.setAccessibilityLabel("Resize meeting notes")
        notesGrip.toolTip = "Drag to resize meeting notes"
        root.addSubview(notesGrip)
        root.notesGrip = notesGrip
        splitDivider.mouseLocation = mouseLocation
        splitDivider.onBegan = { [weak self] in self?.splitBegan() }
        splitDivider.onMoved = { [weak self] in self?.splitMoved(by: $0) }
        splitDivider.onEnded = { [weak self] in self?.splitStartRatio = nil }
        splitDivider.setAccessibilityElement(true)
        splitDivider.setAccessibilityLabel("Resize transcript and notes split")
        splitDivider.toolTip = "Drag to adjust the split between live transcript and notes"
        splitDivider.isHidden = true
        root.addSubview(splitDivider)
        root.splitDivider = splitDivider
        root.wantsLayer = true
        root.layer?.cornerRadius = Layout.cornerRadius
        root.layer?.cornerCurve = .continuous
        root.layer?.masksToBounds = true
        contentView = root
        // A zero frame would break every inner constraint until the first layout.
        drawer.frame = root.bounds
        root.addSubview(drawer)
        root.drawer = drawer
        auroraRim.frame = root.bounds
        root.addSubview(auroraRim)
        root.auroraRim = auroraRim
        applyAccessibilityDisplay()

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    /// Claims both recorder slots for the panel. The owner calls this once, at launch, before any
    /// meeting.
    func bindRecorder() {
        recorder.onControlsChange = { [weak self] in self?.reload() }
        recorder.onControlsRequest = { [weak self] in self?.handle($0) }
    }

    func setLiveTranslationTarget(_ target: Locale.Language?) {
        liveTranslation.setTargetLanguage(target)
        reload()
    }

    /// For keyboard use after Show Meeting Controls. A click on a button never makes it key.
    override var canBecomeKey: Bool { true }

    /// AppKit moves a frame that overlaps the menu bar of a real screen down below it. A test
    /// gives its own rule, because its fake `screens` can put the panel where a real menu bar is.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        constrainFrame?(frameRect) ?? super.constrainFrameRect(frameRect, to: screen)
    }

    override func cancelOperation(_ sender: Any?) {
        let hadNotesAfterStop = !recorder.phase.isCapturing && notesView != nil
        showsTranscript = false
        showsNotes = false
        let releasedNotes = releaseHiddenStoppedNotesIfNeeded()
        if hadNotesAfterStop, let controls = recorder.controls, controls.status == .saved, !controls.hasUnsavedNotes {
            recorder.dismissControls()
        } else if !releasedNotes {
            reload()
        }
    }

    @discardableResult
    private func releaseHiddenStoppedNotesIfNeeded() -> Bool {
        guard !isClosingNotes, !recorder.phase.isCapturing, !showsNotes, notesView != nil else { return false }
        isClosingNotes = true
        defer { isClosingNotes = false }
        onCloseNotes?()
        if notesView != nil {
            detachNotes()
        }
        return true
    }

    /// End returns to live from any control. Keys a control does not use come here.
    override func keyDown(with event: NSEvent) {
        guard Int(event.keyCode) == kVK_End else { return super.keyDown(with: event) }
        drawer.returnToLive()
    }

    static func postAnnouncement(_ text: String, priority: NSAccessibilityPriorityLevel) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: priority.rawValue])
    }

    static func systemDisplayOptions() -> (reduceMotion: Bool, reduceTransparency: Bool) {
        (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
         NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ||
         NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    func reload() {
        if let activeSession = recorder.activeSessionID, activeSession != sessionID {
            sessionID = activeSession
            showsTranscript = false
            showsNotes = false
            updateNotesCount(0)
            liveTranslation.reset()
        }
        if releaseHiddenStoppedNotesIfNeeded() { return }
        let controls = recorder.controls
        if let announcement = MeetingPanelCopy.announcement(from: announcedStatus, to: controls?.status,
                                                            hasUnsavedNotes: controls?.hasUnsavedNotes == true) {
            announce(announcement.text, announcement.priority)
        }
        announcedStatus = controls?.status
        let hasSilentMicrophone = controls?.hasSilentMicrophone == true
        if hasSilentMicrophone, !announcedSilentMicrophone { announce(MeetingPanelCopy.silentMicrophone, .high) }
        announcedSilentMicrophone = hasSilentMicrophone
        if controls == nil, recorder.activeSessionID != nil || recorder.hidesMeetingText {
            liveTranslation.cancelInFlight()
            return disappear()
        }
        // After the saved notice ends, open notes keep the saved look.
        guard let controls = controls ?? (notesView == nil ? nil : MeetingControls(status: .saved, recordedTime: nil)) else {
            liveTranslation.reset()
            return disappear()
        }
        let status = controls.status
        let isRecording = status == .recording || status == .paused
        let rawPreview = content(for: status).showsTranscript ? recorder.livePreview : nil
        let preview = liveTranslation.apply(
            preview: rawPreview,
            fallbackSource: recorder.activeLanguage?.locale?.language,
            remoteAudioURL: recorder.usesAppleLiveTranscript ? recorder.activeMeeting?.audioURL(.system) : nil,
            isRecording: isRecording)
        let isAppearing = !isVisible
        draw(controls, preview: preview, isAppearing: isAppearing)
        if isAppearing { appear() }
    }

    /// Only a new `Shape` needs layout; ticks and new text update their views directly.
    private func draw(_ controls: MeetingControls, preview: LivePreview?, isAppearing: Bool) {
        let shape = Shape(status: controls.status, content: content(for: controls.status), liveStatus: preview?.status,
                          hasSilentMicrophone: controls.hasSilentMicrophone, hasUnsavedNotes: controls.hasUnsavedNotes)
        let wasOpen = !drawer.isHidden
        renderTime(controls.recordedTime)
        drawer.showBehind(preview?.behind)
        if shape.content.showsTranscript {
            drawer.showLiveLanguage(visible: recorder.isAutomaticLiveLanguage,
                                    override: recorder.liveLanguageOverride,
                                    detected: preview?.latestDetectedLanguage)
            drawer.showTranslation(target: liveTranslation.targetLanguage,
                                   supported: liveTranslation.supportedLanguages,
                                   status: liveTranslation.status)
        }
        if isAppearing || shape != drawnShape {
            drawnShape = shape
            render(shape)
            relayout(shape, animated: !isAppearing && !displayOptions().reduceMotion)
        }
        drawer.showRows(preview?.rows ?? [])
        if !drawer.isHidden, !wasOpen { drawer.opened() }
    }

    /// The live transcript exists only while recording, and notes show only while attached.
    private func content(for status: MeetingControls.Status) -> PanelContent {
        let isRecording = status == .recording || status == .paused
        let transcript = isRecording && showsTranscript
        let notes = showsNotes && notesView != nil && status != .starting && !recorder.hidesMeetingText
        switch (transcript, notes) {
        case (false, false): return .none
        case (true, false): return .transcript
        case (false, true): return .notesOnly
        case (true, true): return .transcriptAndNotes
        }
    }

    private func renderTime(_ recorded: TimeInterval?) {
        guard let recorded else { return }
        let time = RecordedTime.format(recorded)
        guard time != timeLabel.stringValue else { return }
        timeLabel.stringValue = time
        timeLabel.setAccessibilityLabel(MeetingPanelCopy.timeLabel(recorded))
    }

    private func render(_ shape: Shape) {
        let status = shape.status
        let isStarting = status == .starting
        let isPaused = status == .paused
        let showsTime = isPaused || status == .recording
        let isRecorder = isStarting || showsTime
        let reduced = displayOptions().reduceMotion
        mark.status = status
        mark.reduceMotion = reduced
        let rimMode: MeetingAuroraRimView.Mode = switch status {
        case .recording: .recording
        case .paused: .paused
        case .saved: .saved
        case .starting, .interrupted: .hidden
        }
        auroraRim.setMode(rimMode, reducedMotion: reduced)
        spinner.isHidden = !isStarting
        mark.isHidden = isStarting
        if isStarting, !displayOptions().reduceMotion { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

        timeLabel.isHidden = !showsTime
        timeLabel.textColor = isPaused ? .secondaryLabelColor : .labelColor
        wordLabel.show(MeetingPanelCopy.word(for: status))

        for view in [pauseButton, stopButton, notesButton, transcriptButton, hideButton, buttonSeparator] { view.isHidden = !isRecorder }
        closeButton.isHidden = isRecorder
        pauseButton.isEnabled = !isStarting
        stopButton.isEnabled = !isStarting
        transcriptButton.isEnabled = !isStarting
        notesButton.isEnabled = !isStarting
        hideButton.isEnabled = !isStarting
        pauseButton.configure(symbol: isPaused ? Self.symbol("circle.fill", size: 9, color: .systemRed)
                                               : Self.symbol("pause.fill", size: 12, color: .labelColor),
                              copy: MeetingPanelCopy.pauseButton(isPaused: isPaused))

        // Open notes after Stop show their own save state.
        let isInterrupted = if case .interrupted = status { true } else { false }
        noteLabel.show(shape.isOpen && status == .saved ? nil
            : MeetingPanelCopy.note(for: status, hasSilentMicrophone: shape.hasSilentMicrophone,
                                    hasUnsavedNotes: shape.hasUnsavedNotes))
        noteLabel.textColor = shape.hasSilentMicrophone ? .labelColor : .secondaryLabelColor
        recordRestButton.isHidden = !isInterrupted
        openNotesButton.isHidden = !shape.hasUnsavedNotes || shape.isOpen
        // The notice has room for two buttons, and unsaved notes come first. The menu also has the report.
        reportProblemButton.isHidden = !isInterrupted || !openNotesButton.isHidden
        actionsStack.isHidden = recordRestButton.isHidden && openNotesButton.isHidden

        let isCapturing = status == .recording || status == .paused
        root.content = shape.content
        notesView?.isHidden = !shape.content.showsNotes
        notesView?.showsPinButton = isCapturing
        notesView?.onSnapScreenshot = isCapturing ? onSnapScreenshot : nil
        if isCapturing {
            if notesView?.onTimestampClick == nil {
                notesView?.onTimestampClick = { [weak self] time in self?.jumpLiveTranscript(to: time) }
            }
        } else if notesView?.onTimestampClick != nil {
            notesView?.onTimestampClick = nil
        }
        notesGrip.isHidden = !shape.content.showsNotes
        splitDivider.isHidden = shape.content != .transcriptAndNotes
        drawerGrip?.isHidden = shape.content == .transcriptAndNotes
        drawer.isHidden = !shape.content.showsTranscript
        drawer.showMessage(for: shape.liveStatus)
    }

    private func pillSize(for shape: Shape) -> CGSize {
        let baseWidth: CGFloat
        if shape.isOpen {
            baseWidth = shape.content.showsNotes ? notesWidth : Layout.openWidth
        } else {
            switch shape.status {
            case .starting: baseWidth = Layout.startingWidth
            case .recording: baseWidth = Layout.recordingWidth
            case .paused: baseWidth = Layout.pausedWidth
            case .saved, .interrupted: baseWidth = Layout.noticeWidth
            }
        }
        let width = max(baseWidth, minimumCompactWidth())
        guard !noteLabel.isHidden else { return CGSize(width: width, height: Layout.pillHeight) }
        noteLabel.preferredMaxLayoutWidth = width - Layout.noteLeading - Layout.noteTrailing
        let noteHeight = ceil(noteLabel.intrinsicContentSize.height)
        let actionsHeight = actionsStack.isHidden ? 0 : Layout.noteActionSpacing + Layout.buttonSize
        return CGSize(width: width, height: Layout.noteTop + noteHeight + actionsHeight + Layout.noteBottom)
    }

    private func minimumCompactWidth() -> CGFloat {
        ceil(Layout.pillLeading + statusStack.fittingSize.width + Layout.buttonSpacing
             + buttonsStack.fittingSize.width + Layout.pillTrailing)
    }

    private func drawerHeight(for shape: Shape) -> CGFloat {
        let height = resizeHeight ?? MeetingPanelPlacement.clampedDrawerHeight(CGFloat(settings.meetingTranscriptHeight))
        return shape.content.showsNotes ? max(MeetingPanelPlacement.minimumNotesDrawerHeight, height) : height
    }

    private func placement(for shape: Shape) -> Placement? {
        let size = pillSize(for: shape)
        let layout = screens.all
        guard let corner = MeetingPanelPlacement.pillTopRight(saved: dragCorner ?? settings.meetingControlsTopRight,
                                                              pillSize: size, screens: layout) else { return nil }
        let open = MeetingPanelPlacement.frame(pillTopRight: corner, pillSize: size,
                                               drawerHeight: drawerHeight(for: shape), screens: layout)
        var frame = shape.isOpen
            ? open.frame
            : MeetingPanelPlacement.frame(pillTopRight: corner, pillSize: size, drawerHeight: nil, screens: layout).frame
        var pillTopRight = corner
        if shape.content.showsNotes {
            (frame, pillTopRight) = MeetingPanelPlacement.fitted(frame, pillTopRight: corner,
                                                                 drawerAbove: open.drawerAbove, screens: layout)
        }
        return Placement(frame: frame, pillHeight: size.height, pillTopRight: pillTopRight, drawerAbove: open.drawerAbove)
    }

    private func relayout(_ shape: Shape, animated: Bool) {
        guard let placement = placement(for: shape) else { return }
        apply(placement, isOpen: shape.isOpen, animated: animated)
    }

    private func apply(_ placement: Placement, isOpen: Bool, animated: Bool) {
        self.placement = placement
        let above = placement.drawerAbove
        root.pillHeight = placement.pillHeight
        root.drawerAbove = above
        drawer.setAbovePill(above)
        (pillBackground as? NSGlassEffectView)?.cornerRadius = isOpen ? 0 : Layout.cornerRadius
        (pillBackground as? MeetingPanelFill)?.rounded = isOpen ? (above ? .bottom : .top) : .all
        let transcriptOpen = drawnShape?.content.showsTranscript == true
        let points = transcriptOpen != above ? "chevron.up" : "chevron.down"
        transcriptButton.configure(symbol: Self.symbol(points, size: 11, color: .labelColor),
                                   copy: MeetingPanelCopy.transcriptButton(isOpen: transcriptOpen))

        setFrame(placement.frame, animated: animated)
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        invalidateShadow()
    }

    private func setFrame(_ frame: CGRect, animated: Bool) {
        guard frame != targetFrame else { return }
        targetFrame = frame
        drawer.ignoringScroll { setFrame(frame, display: true, animate: animated) }
    }

    /// Reduce Motion: the frame changes at once, and only the drawer fades.
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval {
        displayOptions().reduceMotion ? 0 : Layout.resizeDuration
    }

    private func appear() {
        setAlphaImmediately(0)
        orderFrontRegardless()
        fadeIn(duration: Layout.fadeDuration)
    }

    private func disappear() {
        guard isVisible else { return }
        orderOut(nil)
        setAlphaImmediately(1)
        dragStart = nil
        dragCorner = nil
        resizeStart = nil
        resizeHeight = nil
    }

    private func handle(_ request: MeetingControlsRequest) {
        switch request {
        case .focus:
            makeKeyAndOrderFront(nil)
        case .restoreDefaultPosition:
            settings.meetingControlsTopRight = nil
            guard isVisible, let drawnShape else { return }
            relayout(drawnShape, animated: !displayOptions().reduceMotion)
        }
    }

    @objc private func pauseClicked() { recorder.togglePause() }
    @objc private func stopClicked() { recorder.stopRecording(source: .panel) }
    @objc private func hideClicked() { recorder.dismissControls() }
    @objc private func closeClicked() {
        // Notes that a share hides stay attached, so they come back when it ends.
        if notesView != nil, !recorder.hidesMeetingText {
            onCloseNotes?()
            // The notice is the way back to a draft that is not saved.
            if recorder.endedMeetingWithUnsavedNotes != nil { return }
        }
        recorder.dismissControls()
    }
    @objc private func recordRestClicked() { Task { await recorder.recordRest() } }
    @objc private func reportProblemClicked() { onReportProblem?() }
    @objc private func openNotesClicked() {
        if let meeting = recorder.endedMeetingWithUnsavedNotes { onOpenUnsavedNotes?(meeting) }
    }

    @objc private func transcriptClicked() {
        guard recorder.phase.isCapturing else { return }
        showsTranscript.toggle()
        reload()
    }

    func openTranscript() {
        guard recorder.phase.isCapturing else { return }
        showsTranscript = true
        reload()
    }

    @objc private func notesClicked() {
        guard recorder.activeMeeting != nil else { return }
        if let notesView {
            if showsNotes {
                showsNotes = false
                reload()
            } else {
                attachNotes(notesView)
            }
            return
        }
        onWriteNotes?()
    }

    private func jumpLiveTranscript(to time: TimeInterval) {
        guard recorder.phase.isCapturing else { return }
        if !showsTranscript {
            showsTranscript = true
            reload()
        }
        drawer.scrollTo(time: time)
    }

    private func updateNotesCount(_ count: Int) {
        guard notesCount != count else { return }
        notesCount = count
        let title = count > 0 ? "\(count)" : nil
        notesButton.configure(
            symbol: Self.symbol("square.and.pencil", size: 12, color: .labelColor),
            copy: MeetingPanelCopy.Button(title: title,
                                          label: MeetingPanelCopy.notesButton.label,
                                          tooltip: MeetingPanelCopy.notesButton.tooltip))
        if isVisible, let drawnShape, !drawnShape.isOpen {
            relayout(drawnShape, animated: false)
        }
    }

    private func splitBegan() {
        splitStartRatio = root.notesRatio
    }

    private func splitMoved(by offset: CGSize) {
        guard let start = splitStartRatio else { return }
        let contentHeight = max(1, root.bounds.height - root.pillHeight)
        let delta = (placement?.drawerAbove == true ? -offset.height : offset.height) / contentHeight
        let next = min(max(start + delta, 0.25), 0.75)
        root.notesRatio = next
        root.needsLayout = true
    }

    private func dragBegan() {
        dragStart = placement?.pillTopRight
    }

    private func dragMoved(by offset: CGSize) {
        guard let dragStart, let drawnShape else { return }
        dragCorner = CGPoint(x: dragStart.x + offset.width, y: dragStart.y + offset.height)
        relayout(drawnShape, animated: false)
    }

    /// Saves the corner as placed, so on a screen. A click without a move saves nothing.
    private func dragEnded() {
        dragStart = nil
        guard dragCorner != nil else { return }
        dragCorner = nil
        if let corner = placement?.pillTopRight { settings.meetingControlsTopRight = corner }
    }

    private func resizeBegan() {
        guard let placement, let drawnShape else { return }
        resizeStart = (drawerHeight(for: drawnShape), notesWidth, placement.drawerAbove)
    }

    /// Keeps the drawer on its side: a height that would flip it is not taken.
    private func resizeMoved(by offset: CGSize) {
        guard let start = resizeStart, let drawnShape else { return }
        let previous = resizeHeight
        let previousWidth = notesWidth
        resizeHeight = MeetingPanelPlacement.clampedDrawerHeight(start.height + (start.drawerAbove ? offset.height : -offset.height))
        if drawnShape.content.showsNotes { notesWidth = MeetingPanelPlacement.clampedNotesWidth(start.width - offset.width) }
        guard let placement = placement(for: drawnShape), placement.drawerAbove == start.drawerAbove else {
            resizeHeight = previous
            notesWidth = previousWidth
            return
        }
        apply(placement, isOpen: drawnShape.isOpen, animated: false)
    }

    private func resizeEnded() {
        resizeStart = nil
        guard let height = resizeHeight else { return }
        resizeHeight = nil
        settings.meetingTranscriptHeight = Double(height)
    }

    @objc private func screensChanged() {
        guard isVisible, let drawnShape else { return }
        relayout(drawnShape, animated: false)
    }

    @objc private func displayOptionsChanged() {
        applyAccessibilityDisplay()
        guard isVisible else { return }
        drawnShape = nil
        reload()
    }

    private func applyAccessibilityDisplay() {
        let solid = displayOptions().reduceTransparency
        drawer.setReduceTransparency(solid)
        if let pillBackground, solid == (pillBackground is MeetingPanelFill) { return }
        (pillBackground as? NSGlassEffectView)?.contentView = nil
        pill.removeFromSuperview()
        pillBackground?.removeFromSuperview()
        let background: NSView
        if solid {
            background = MeetingPanelFill(color: Colors.solid, radius: Layout.cornerRadius)
            background.addSubview(pill)
        } else {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = Layout.cornerRadius
            glass.contentView = pill
            background = glass
        }
        background.frame = NSRect(x: 0, y: 0, width: root.bounds.width, height: root.pillHeight)
        root.addSubview(background, positioned: .below, relativeTo: auroraRim)
        root.pill = background
        pillBackground = background
        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            pill.topAnchor.constraint(equalTo: background.topAnchor),
            pill.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        if let placement { apply(placement, isOpen: drawnShape?.isOpen == true, animated: false) }
    }

    private func buildPill() {
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.onBegan = { [weak self] in self?.dragBegan() }
        pill.onMoved = { [weak self] in self?.dragMoved(by: $0) }
        pill.onEnded = { [weak self] in self?.dragEnded() }

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = true
        spinner.setAccessibilityElement(false)
        wordLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [spinner, mark, timeLabel, wordLabel] { statusStack.addArrangedSubview(view) }
        statusStack.orientation = .horizontal
        statusStack.alignment = .centerY
        statusStack.spacing = Layout.statusSpacing
        statusStack.detachesHiddenViews = true
        statusStack.translatesAutoresizingMaskIntoConstraints = false

        stopButton.configure(symbol: Self.symbol("stop.fill", size: 11, color: .systemRed), copy: MeetingPanelCopy.stopButton)
        closeButton.configure(symbol: Self.symbol("xmark", size: 11, color: .labelColor), copy: MeetingPanelCopy.closeButton)
        notesButton.configure(symbol: Self.symbol("square.and.pencil", size: 13, color: .labelColor),
                              copy: MeetingPanelCopy.notesButton)
        hideButton.configure(symbol: Self.symbol("eye.slash", size: 11, color: .labelColor),
                             copy: MeetingPanelCopy.hidePanelButton)
        buttonSeparator.translatesAutoresizingMaskIntoConstraints = false
        for view in [pauseButton, stopButton, closeButton, buttonSeparator, notesButton, transcriptButton, hideButton] {
            buttonsStack.addArrangedSubview(view)
        }
        buttonsStack.orientation = .horizontal
        buttonsStack.alignment = .centerY
        buttonsStack.spacing = Layout.buttonSpacing
        buttonsStack.detachesHiddenViews = true
        buttonsStack.translatesAutoresizingMaskIntoConstraints = false

        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        recordRestButton.configure(symbol: nil, copy: MeetingPanelCopy.recordRestButton)
        openNotesButton.configure(symbol: nil, copy: MeetingPanelCopy.openNotesButton)
        reportProblemButton.configure(symbol: nil, copy: MeetingPanelCopy.reportProblemButton)
        actionsStack.setViews([recordRestButton, openNotesButton, reportProblemButton], in: .leading)
        actionsStack.orientation = .horizontal
        actionsStack.spacing = Layout.buttonSpacing
        actionsStack.detachesHiddenViews = true
        actionsStack.translatesAutoresizingMaskIntoConstraints = false

        for view in [statusStack, buttonsStack, noteLabel, actionsStack] { pill.addSubview(view) }
        NSLayoutConstraint.activate([
            statusStack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: Layout.pillLeading),
            statusStack.centerYAnchor.constraint(equalTo: pill.topAnchor, constant: Layout.pillHeight / 2),
            statusStack.trailingAnchor.constraint(lessThanOrEqualTo: buttonsStack.leadingAnchor, constant: -Layout.buttonSpacing),
            buttonsStack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -Layout.pillTrailing),
            buttonsStack.centerYAnchor.constraint(equalTo: pill.topAnchor, constant: Layout.pillHeight / 2),
            buttonSeparator.widthAnchor.constraint(equalToConstant: 0.5),
            buttonSeparator.heightAnchor.constraint(equalToConstant: 18),
            noteLabel.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: Layout.noteLeading),
            noteLabel.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -Layout.noteTrailing),
            noteLabel.topAnchor.constraint(equalTo: pill.topAnchor, constant: Layout.noteTop),
            actionsStack.leadingAnchor.constraint(equalTo: noteLabel.leadingAnchor),
            actionsStack.topAnchor.constraint(equalTo: noteLabel.bottomAnchor, constant: Layout.noteActionSpacing),
        ])
    }
}

/// What shows below the pill.
fileprivate enum PanelContent: Equatable {
    case none, transcript, transcriptAndNotes, notesOnly

    var showsTranscript: Bool { self == .transcript || self == .transcriptAndNotes }
    var showsNotes: Bool { self == .transcriptAndNotes || self == .notesOnly }
}

/// Puts the pill at its edge of the window and gives the drawer and the notes the rest, at
/// every size while the window's frame animates.
private final class RootView: NSView {
    private static let gripHeight: CGFloat = 16
    private static let splitHeight: CGFloat = 10

    var pillHeight = MeetingControlsPanel.Layout.pillHeight
    var drawerAbove = false
    var notesRatio: CGFloat = 0.5
    var content = PanelContent.none { didSet { needsDisplay = true } }
    weak var pill: NSView?
    weak var drawer: NSView?
    weak var notes: NSView?
    weak var notesGrip: NSView?
    weak var splitDivider: NSView?
    weak var auroraRim: NSView?

    override func draw(_ dirtyRect: NSRect) {
        if content.showsNotes {
            MeetingControlsPanel.Colors.drawer.setFill()
            dirtyRect.fill()
        }
    }

    override func layout() {
        pill?.frame = NSRect(x: 0, y: drawerAbove ? 0 : bounds.height - pillHeight, width: bounds.width, height: pillHeight)
        let contentHeight = max(0, bounds.height - pillHeight)
        let notesHeight: CGFloat = switch content {
        case .notesOnly: contentHeight
        case .transcriptAndNotes: (contentHeight * notesRatio).rounded()
        case .none, .transcript: 0
        }
        let dividerHeight: CGFloat = content == .transcriptAndNotes ? Self.splitHeight : 0
        let drawerHeight = max(0, contentHeight - notesHeight - dividerHeight)
        if drawerAbove {
            drawer?.frame = NSRect(x: 0, y: pillHeight, width: bounds.width, height: drawerHeight)
            if dividerHeight > 0 {
                splitDivider?.frame = NSRect(x: 0, y: pillHeight + drawerHeight, width: bounds.width, height: dividerHeight)
            }
            if notesHeight > 0 {
                let notesY = pillHeight + drawerHeight + dividerHeight
                let grip = min(Self.gripHeight, notesHeight)
                let notesBodyHeight = max(0, notesHeight - grip)
                notes?.frame = NSRect(x: 0, y: notesY, width: bounds.width, height: notesBodyHeight)
                notesGrip?.frame = NSRect(x: 0, y: notesY + notesBodyHeight, width: bounds.width, height: grip)
            }
        } else {
            if notesHeight > 0 {
                let grip = min(Self.gripHeight, notesHeight)
                notesGrip?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: grip)
                notes?.frame = NSRect(x: 0, y: grip, width: bounds.width, height: max(0, notesHeight - grip))
            }
            if dividerHeight > 0 {
                splitDivider?.frame = NSRect(x: 0, y: notesHeight, width: bounds.width, height: dividerHeight)
            }
            drawer?.frame = NSRect(x: 0, y: notesHeight + dividerHeight, width: bounds.width, height: drawerHeight)
        }
        auroraRim?.frame = bounds
        super.layout()
    }
}

#if DEBUG
extension MeetingControlsPanel {
    func previewContent(status: MeetingControls.Status, recordedTime: TimeInterval? = nil,
                        transcript: LivePreview? = nil, notes: MeetingTypedNotesView? = nil,
                        hasSilentMicrophone: Bool = false, hasUnsavedNotes: Bool = false) -> NSView {
        if let notes {
            notesView = notes
            root.addSubview(notes, positioned: .below, relativeTo: auroraRim)
            root.notes = notes
            showsNotes = true
            showsTranscript = transcript != nil
        } else if transcript != nil {
            showsTranscript = true
        }
        // The panel stays off screen like one that is about to appear: full layout, no animation.
        draw(MeetingControls(status: status, recordedTime: recordedTime, hasSilentMicrophone: hasSilentMicrophone,
                             hasUnsavedNotes: hasUnsavedNotes),
             preview: transcript, isAppearing: true)
        contentView = nil
        return root
    }
}
#endif
