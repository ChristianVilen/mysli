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
    private struct NotesCount {
        var total = 0
        /// Attachments in `total` that the button does not show yet.
        var inFlight = 0
        var shown: Int { max(0, total - inFlight) }
    }
    private var notesCount = NotesCount() {
        didSet { if notesCount.shown != oldValue.shown { showNotesCount() } }
    }
    /// Runs after each redraw that a change of the recorder causes.
    var onControlsReloaded: (() -> Void)?
    private var splitStartRatio: CGFloat?

    private struct Shape: Equatable {
        /// What the pill draws.
        let status: MeetingControls.Status
        let content: MeetingPanelContent
        let liveStatus: LiveTranscript.Status?
        let microphoneWarning: MicrophoneWarning?
        let hasUnsavedNotes: Bool
        /// A longer time can need a wider pill.
        let timeLength: Int

        var isOpen: Bool { content != .none }
    }

    private let recorder: MeetingRecorder
    var onWriteNotes: (() -> Void)?
    var onSnapScreenshot: (() -> Void)?
    var onOpenUnsavedNotes: ((MeetingFolder) -> Void)?
    var onReportProblem: (() -> Void)?
    /// Both read the connected devices, which can block, so never call them at a tick.
    var hasOtherMicrophone: () -> Bool = { false }
    var microphoneMenuItems: (AnyObject, Selector) -> [NSMenuItem] = { _, _ in [] }
    var onSelectMicrophone: ((MicrophoneDevice?) -> Void)?
    /// Where the menu bar icon of the app is, in screen coordinates. Nil when it is not on screen.
    var statusIconFrame: (() -> CGRect?)?
    /// Written only when a user drag, resize, or translation choice ends, or by Restore Default
    /// Position, so a launch or the panel's own move never rewrites the saved preferences.
    private let settings: Settings
    private let screens: Screens
    private let liveTranslation: LiveTranslationController
    private let announce: (String, NSAccessibilityPriorityLevel) -> Void
    private let displayOptions: () -> (reduceMotion: Bool, reduceTransparency: Bool)
    private let constrainFrame: ((NSRect) -> NSRect)?
    private let presentMenu: (NSMenu, NSView) -> Void

    /// Used only to announce changes; button actions read the recorder.
    private var announcedStatus: MeetingControls.Status?
    private var hasAnnouncedMicrophoneWarning = false
    private var sessionID: UUID?
    /// Reused during drag, resize, and screen changes to avoid rebuilding transcript rows.
    private var drawnShape: Shape?
    private var dragStart: CGPoint?
    private var dragCorner: CGPoint?
    private var resizeStart: (height: CGFloat, width: CGFloat, drawerAbove: Bool)?
    private var resizeHeight: CGFloat?
    private var notesWidth: CGFloat = 460

    private let root: MeetingPanelView
    private var motion: MeetingPanelMotion!
    private let savedPillFlight: SavedPillFlight
    var auroraRim: MeetingAuroraRimView { root.auroraRim }
    private let pill = MeetingPillView()
    private let spinner = NSProgressIndicator()
    private let mark = MeetingStatusMark()
    private let timeLabel = NSTextField.makeLabel(size: 13, weight: .semibold, digits: true)
    private let wordLabel = NSTextField.makeLabel(size: 13, weight: .semibold)
    private lazy var microphoneMark = MeetingPanelButton(fill: .clear, target: self, action: #selector(microphoneWarningClicked))
    private lazy var microphoneNotice = MeetingMicrophoneNotice(target: self, switchAction: #selector(microphoneWarningClicked))
    private var shownMicrophoneWarning: MicrophoneWarning?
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
    private var notesView: MeetingTypedNotesView? {
        didSet {
            oldValue?.drawsBackground = true
            notesView?.drawsBackground = false
            root.body.notes = notesView
        }
    }
    private var isClosingNotes = false
    var onCloseNotes: (() -> Void)?

    /// Shows `view` in the floating panel (independently of the live transcript) and gives it the keyboard.
    func attachNotes(_ view: MeetingTypedNotesView) {
        // The user asked for the notes, so hidden controls show, also on a shared screen.
        if recorder.isControlsHidden { recorder.showControls() }
        notesView = view
        let isCapturing = recorder.phase.isCapturing
        view.showsPinButton = isCapturing
        view.onSnapScreenshot = isCapturing ? onSnapScreenshot : nil
        view.onTimestampClick = isCapturing ? { [weak self] time in self?.jumpLiveTranscript(to: time) } : nil
        view.onContentCountChanged = { [weak self] count in self?.notesCount.total = count }
        notesCount.total = view.session.contentCount
        showsNotes = true
        drawnShape = nil
        reload()
        makeKeyAndOrderFront(nil)
        view.focus()
    }

    func detachNotes() {
        guard let view = notesView else { return }
        // The view leaves at once, because another window can take it now.
        if isVisible, !changesAtOnce { motion.keepPicture() }
        notesView = nil
        view.showsPinButton = false
        view.onSnapScreenshot = nil
        view.onTimestampClick = nil
        view.onContentCountChanged = nil
        showsNotes = false
        notesCount.total = 0
        drawnShape = nil
        reload()
    }

    /// Where the button is after a motion that runs now. Nil while it is not on screen, and while the panel fades out.
    var notesButtonScreenFrame: CGRect? {
        guard isVisible, !motion.isLeaving, !notesButton.isHiddenOrHasHiddenAncestor,
              let corner = motion.place?.pillTopRight else { return nil }
        // The width of the pill can still change, but its buttons keep their distance to its top right corner.
        return notesButton.convert(notesButton.bounds, to: pill)
            .offsetBy(dx: corner.x - pill.bounds.maxX, dy: corner.y - pill.bounds.maxY)
    }

    /// Call before the save, because open notes report their new count during it. The button shows the attachment
    /// only at the matching `attachmentLanded()`.
    func expectAttachment() {
        notesCount = NotesCount(total: notesCount.total + 1, inFlight: notesCount.inFlight + 1)
    }

    func attachmentFailed() {
        notesCount = NotesCount(total: notesView?.session.contentCount ?? max(0, notesCount.total - 1),
                                inFlight: notesCount.inFlight - 1)
    }

    /// Shows the attachment in the number on the Notes button, with a short pop.
    func attachmentLanded() {
        notesCount.inFlight -= 1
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
         constrainFrame: ((NSRect) -> NSRect)? = nil,
         runMotion: @escaping MeetingPanelMotion.Runner = MeetingPanelMotion.runAnimation,
         runFlight: @escaping FlightPanel.Runner = { flight, completion in flight.animate(completion: completion) },
         presentMenu: @escaping (NSMenu, NSView) -> Void = { menu, anchor in
             _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
         }) {
        self.recorder = recorder
        self.settings = settings
        self.screens = screens
        self.liveTranslation = LiveTranslationController(translator: liveTranslator,
                                                         targetLanguage: settings.liveTranslationTarget,
                                                         remoteWorker: liveRemoteWorker)
        self.announce = announce
        self.displayOptions = displayOptions
        self.constrainFrame = constrainFrame
        self.presentMenu = presentMenu
        savedPillFlight = SavedPillFlight(run: runFlight)
        drawer = MeetingTranscriptDrawer(mouseLocation: mouseLocation, reduceMotion: { displayOptions().reduceMotion })
        root = MeetingPanelView(pill: pill, body: MeetingPanelBody(drawer: drawer))
        super.init(contentRect: root.frame)
        motion = MeetingPanelMotion(panel: self, view: root, run: runMotion)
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
        let notesGrip = root.body.notesGrip
        notesGrip.onBegan = { [weak self] in self?.resizeBegan() }
        notesGrip.onMoved = { [weak self] in self?.resizeMoved(by: $0) }
        notesGrip.onEnded = { [weak self] in self?.resizeEnded() }
        notesGrip.setAccessibilityElement(true)
        notesGrip.setAccessibilityLabel("Resize meeting notes")
        notesGrip.toolTip = "Drag to resize meeting notes"
        let splitDivider = root.body.splitDivider
        splitDivider.mouseLocation = mouseLocation
        splitDivider.onBegan = { [weak self] in self?.splitBegan() }
        splitDivider.onMoved = { [weak self] in self?.splitMoved(by: $0) }
        splitDivider.onEnded = { [weak self] in self?.splitStartRatio = nil }
        splitDivider.setAccessibilityElement(true)
        splitDivider.setAccessibilityLabel("Resize transcript and notes split")
        splitDivider.toolTip = "Drag to adjust the split between live transcript and notes"
        contentView = root
        root.setReduceTransparency(displayOptions().reduceTransparency)

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    /// Claims both recorder slots for the panel. The owner calls this once, at launch, before any
    /// meeting.
    func bindRecorder() {
        recorder.onControlsChange = { [weak self] in
            self?.reload()
            self?.onControlsReloaded?()
        }
        recorder.onControlsRequest = { [weak self] in self?.handle($0) }
    }

    func setLiveTranslationTarget(_ target: Locale.Language?) {
        liveTranslation.setTargetLanguage(target)
        reload()
    }

    /// For keyboard use after Show Meeting Controls. A click on a button never makes it key.
    override var canBecomeKey: Bool { true }

    /// A panel that fades out takes no new clicks and keys. Not through `ignoresMouseEvents`: to set it, also back to
    /// false, can change for good how AppKit passes clicks through the clear areas of a window.
    override func sendEvent(_ event: NSEvent) {
        if motion.isLeaving, [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].contains(event.type) { return }
        super.sendEvent(event)
    }

    /// Key equivalents do not come through `sendEvent`. The main menu gets the ones that the key window does not take.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        motion.isLeaving || super.performKeyEquivalent(with: event)
    }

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
            hasAnnouncedMicrophoneWarning = false
            // The text of the meeting before leaves without a fade.
            motion.clear()
            notesCount.total = 0
            liveTranslation.reset()
        }
        if releaseHiddenStoppedNotesIfNeeded() { return }
        let controls = recorder.controls
        if let announcement = MeetingPanelCopy.announcement(from: announcedStatus, to: controls?.status,
                                                            hasUnsavedNotes: controls?.hasUnsavedNotes == true) {
            announce(announcement.text, announcement.priority)
        }
        announcedStatus = controls?.status
        // A hidden panel has no controls, and showing it again is not a new warning.
        if let controls {
            if let warning = controls.microphoneWarning, !hasAnnouncedMicrophoneWarning {
                announce(MeetingPanelCopy.microphoneWarning(warning), .high)
            }
            hasAnnouncedMicrophoneWarning = controls.microphoneWarning != nil
        }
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
        let isAppearing = !isVisible || motion.isLeaving
        draw(controls, preview: preview, isAppearing: isAppearing)
        if isAppearing {
            savedPillFlight.end()
            motion.appear()
        }
    }

    /// Only a new `Shape` needs layout; ticks and new text update their views directly.
    private func draw(_ controls: MeetingControls, preview: LivePreview?, isAppearing: Bool) {
        renderTime(controls.recordedTime)
        let shape = Shape(status: controls.status, content: content(for: controls.status), liveStatus: preview?.status,
                          microphoneWarning: controls.microphoneWarning, hasUnsavedNotes: controls.hasUnsavedNotes,
                          timeLength: timeLabel.stringValue.count)
        if shape.content.showsTranscript {
            drawer.showBehind(preview?.behind)
            drawer.showLiveLanguage(visible: recorder.isAutomaticLiveLanguage,
                                    override: recorder.liveLanguageOverride,
                                    detected: preview?.latestDetectedLanguage)
            drawer.showTranslation(target: liveTranslation.targetLanguage,
                                   supported: liveTranslation.supportedLanguages,
                                   status: liveTranslation.status)
        }
        let needsLayout = isAppearing || shape != drawnShape || (motion.isResizing && changesAtOnce)
        let animated = !isAppearing && !changesAtOnce
        if needsLayout {
            drawnShape = shape
            render(shape, animated: animated)
        }
        if shape.content.showsTranscript { drawer.showRows(preview?.rows ?? [], animated: animated) }
        if needsLayout { relayout(shape, animated: animated) }
    }

    /// Also true when meeting text must go now, because a fade would still show it.
    private var changesAtOnce: Bool {
        displayOptions().reduceMotion || recorder.hidesMeetingText
            || (recorder.activeSessionID != nil && recorder.activeSessionID != sessionID)
    }

    /// The live transcript exists only while recording, and notes show only while attached.
    private func content(for status: MeetingControls.Status) -> MeetingPanelContent {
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

    private func render(_ shape: Shape, animated: Bool) {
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
        pauseButton.configure(symbol: isPaused ? MeetingPanelSymbol(name: "circle.fill", size: 9, color: .systemRed)
                                               : MeetingPanelSymbol(name: "pause.fill", size: 12),
                              copy: MeetingPanelCopy.pauseButton(isPaused: isPaused), change: animated ? .replaces : .atOnce)

        // Open notes after Stop show their own save state.
        let isInterrupted = if case .interrupted = status { true } else { false }
        noteLabel.show(shape.isOpen && status == .saved ? nil
            : MeetingPanelCopy.note(for: status, hasUnsavedNotes: shape.hasUnsavedNotes))
        showMicrophoneWarning(shape.microphoneWarning)
        recordRestButton.isHidden = !isInterrupted
        openNotesButton.isHidden = !shape.hasUnsavedNotes || shape.isOpen
        // The notice has room for two buttons, and unsaved notes come first. The menu also has the report.
        reportProblemButton.isHidden = !isInterrupted || !openNotesButton.isHidden
        actionsStack.isHidden = recordRestButton.isHidden && openNotesButton.isHidden

        let isCapturing = status == .recording || status == .paused
        notesView?.showsPinButton = isCapturing
        notesView?.onSnapScreenshot = isCapturing ? onSnapScreenshot : nil
        if isCapturing {
            if notesView?.onTimestampClick == nil {
                notesView?.onTimestampClick = { [weak self] time in self?.jumpLiveTranscript(to: time) }
            }
        } else if notesView?.onTimestampClick != nil {
            notesView?.onTimestampClick = nil
        }
        if shape.content.showsTranscript { drawer.showMessage(for: shape.liveStatus) }
    }

    private func showMicrophoneWarning(_ warning: MicrophoneWarning?) {
        guard warning != shownMicrophoneWarning else { return }
        shownMicrophoneWarning = warning
        microphoneMark.isHidden = warning == nil
        microphoneNotice.isHidden = warning?.showsText != true
        statusStack.setCustomSpacing(warning == nil ? NSStackView.useDefaultSpacing : Layout.microphoneMarkSpacing, after: timeLabel)
        guard let warning else { return }
        microphoneMark.configure(symbol: MeetingPanelSymbol(name: "exclamationmark.triangle.fill", size: 14,
                                                            color: .systemOrange, inner: .white),
                                 copy: MeetingPanelCopy.microphoneMark(warning))
        if warning.showsText { microphoneNotice.show(warning, canSwitch: hasOtherMicrophone()) }
    }

    private func pillSize(for shape: Shape) -> CGSize {
        let baseWidth: CGFloat
        if shape.isOpen {
            baseWidth = shape.content.showsNotes ? notesWidth : Layout.openWidth
        } else if !microphoneNotice.isHidden {
            baseWidth = Layout.openWidth
        } else {
            switch shape.status {
            case .starting: baseWidth = Layout.startingWidth
            case .recording: baseWidth = Layout.recordingWidth
            case .paused: baseWidth = Layout.pausedWidth
            case .saved, .interrupted: baseWidth = Layout.noticeWidth
            }
        }
        let width = max(baseWidth, minimumCompactWidth())
        if !microphoneNotice.isHidden {
            return CGSize(width: width, height: Layout.microphoneNoticeTop + microphoneNotice.fit(pillWidth: width)
                          + Layout.microphoneNoticeBottom)
        }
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

    private func place(for shape: Shape) -> MeetingPanelPlace? {
        let size = pillSize(for: shape)
        let layout = screens.all
        guard let corner = MeetingPanelPlacement.pillTopRight(saved: dragCorner ?? settings.meetingControlsTopRight,
                                                              pillSize: size, screens: layout) else { return nil }
        let gap = displayOptions().reduceTransparency ? 0 : MeetingPanelPlacement.drawerGap
        let open = MeetingPanelPlacement.frame(pillTopRight: corner, pillSize: size,
                                               drawerHeight: drawerHeight(for: shape), gap: gap, screens: layout)
        var frame = shape.isOpen
            ? open.frame
            : MeetingPanelPlacement.frame(pillTopRight: corner, pillSize: size, drawerHeight: nil, gap: gap, screens: layout).frame
        var pillTopRight = corner
        if shape.content.showsNotes {
            (frame, pillTopRight) = MeetingPanelPlacement.fitted(frame, pillTopRight: corner,
                                                                 drawerAbove: open.drawerAbove, screens: layout)
        }
        return MeetingPanelPlace(frame: frame, pillHeight: size.height, gap: gap, pillTopRight: pillTopRight,
                                 drawerAbove: open.drawerAbove)
    }

    private func relayout(_ shape: Shape, animated: Bool) {
        guard let place = place(for: shape) else { return }
        show(shape.content, at: place, animated: animated)
    }

    private func show(_ content: MeetingPanelContent, at place: MeetingPanelPlace, animated: Bool) {
        let moves = motion.show(content, at: place, animated: animated)
        let points = content.showsTranscript != place.drawerAbove ? "chevron.up" : "chevron.down"
        transcriptButton.configure(symbol: MeetingPanelSymbol(name: points, size: 11),
                                   copy: MeetingPanelCopy.transcriptButton(isOpen: content.showsTranscript),
                                   change: moves ? .turns : .atOnce)
    }

    private func disappear() {
        if changesAtOnce { savedPillFlight.end() }
        guard isVisible else { return }
        dragStart = nil
        dragCorner = nil
        resizeStart = nil
        resizeHeight = nil
        if let path = pathToStatusIcon {
            // The copy comes first, so that no frame is without a pill.
            savedPillFlight.start(root.makePillCopy(), along: path)
            motion.leave(animated: false)
        } else {
            motion.leave(animated: !changesAtOnce)
        }
        if recorder.hidesMeetingText { drawer.clear() }
    }

    /// The way of a pill that says that the meeting is saved. Nil when the panel must leave without a flight.
    private var pathToStatusIcon: FlightPath? {
        guard let drawnShape, drawnShape.status == .saved, !drawnShape.isOpen,
              !motion.isResizing, !motion.isLeaving, !changesAtOnce,
              let icon = statusIconFrame?(), screens.all.contains(where: { $0.hasInMenuBar(icon) }) else { return nil }
        return FlightPath.resolve(from: frame, to: icon, in: screens.all)
    }

    private func handle(_ request: MeetingControlsRequest) {
        switch request {
        case .focus:
            makeKeyAndOrderFront(nil)
        case .restoreDefaultPosition:
            settings.meetingControlsTopRight = nil
            guard isVisible, let drawnShape else { return }
            relayout(drawnShape, animated: !changesAtOnce)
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

    @objc private func microphoneWarningClicked(_ sender: NSButton) {
        guard let warning = shownMicrophoneWarning else { return }
        presentMenu(makeMicrophoneMenu(for: warning), sender)
    }

    private func makeMicrophoneMenu(for warning: MicrophoneWarning) -> NSMenu {
        let menu = NSMenu(title: "Microphone")
        // `microphoneMenuItems` turns off a choice that is not connected.
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: MeetingPanelCopy.noSound(from: warning.microphone)))
        if warning.isLidClosed {
            let cause = NSMenuItem(title: MeetingPanelCopy.closedLid, action: nil, keyEquivalent: "")
            cause.isEnabled = false
            menu.addItem(cause)
            menu.addItem(.separator())
        }
        for item in microphoneMenuItems(self, #selector(microphoneChosen(_:))) { menu.addItem(item) }
        menu.addItem(.separator())
        let ignore = NSMenuItem(title: MeetingPanelCopy.ignoreMicrophoneWarning,
                                action: #selector(ignoreMicrophoneWarningClicked), keyEquivalent: "")
        ignore.target = self
        menu.addItem(ignore)
        return menu
    }

    @objc private func microphoneChosen(_ item: NSMenuItem) {
        guard let option = MicrophoneOption(menuItem: item) else { return }
        onSelectMicrophone?(option.device)
    }

    @objc private func ignoreMicrophoneWarningClicked() { recorder.ignoreMicrophoneWarning() }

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

    private func showNotesCount() {
        let title = notesCount.shown > 0 ? "\(notesCount.shown)" : nil
        notesButton.configure(
            symbol: MeetingPanelSymbol(name: "square.and.pencil", size: 12),
            copy: MeetingPanelCopy.Button(title: title,
                                          label: MeetingPanelCopy.notesButton.label,
                                          tooltip: MeetingPanelCopy.notesButton.tooltip))
        if isVisible, let drawnShape, !drawnShape.isOpen {
            relayout(drawnShape, animated: motion.isResizing && !changesAtOnce)
        }
    }

    private func splitBegan() {
        splitStartRatio = root.body.notesRatio
    }

    private func splitMoved(by offset: CGSize) {
        guard let start = splitStartRatio, let place = motion.place else { return }
        motion.finish()
        let delta = (place.drawerAbove ? -offset.height : offset.height) / max(1, place.drawerHeight)
        root.body.notesRatio = min(max(start + delta, 0.25), 0.75)
    }

    private func dragBegan() {
        dragStart = motion.place?.pillTopRight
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
        if let corner = motion.place?.pillTopRight { settings.meetingControlsTopRight = corner }
    }

    private func resizeBegan() {
        guard let place = motion.place, let drawnShape else { return }
        resizeStart = (drawerHeight(for: drawnShape), notesWidth, place.drawerAbove)
    }

    /// Keeps the drawer on its side: a height that would flip it is not taken.
    private func resizeMoved(by offset: CGSize) {
        guard let start = resizeStart, let drawnShape else { return }
        let previous = resizeHeight
        let previousWidth = notesWidth
        resizeHeight = MeetingPanelPlacement.clampedDrawerHeight(start.height + (start.drawerAbove ? offset.height : -offset.height))
        if drawnShape.content.showsNotes { notesWidth = MeetingPanelPlacement.clampedNotesWidth(start.width - offset.width) }
        guard let place = place(for: drawnShape), place.drawerAbove == start.drawerAbove else {
            resizeHeight = previous
            notesWidth = previousWidth
            return
        }
        show(drawnShape.content, at: place, animated: false)
    }

    private func resizeEnded() {
        resizeStart = nil
        guard let height = resizeHeight else { return }
        resizeHeight = nil
        settings.meetingTranscriptHeight = Double(height)
    }

    @objc private func screensChanged() {
        savedPillFlight.end()
        guard isVisible, let drawnShape else { return }
        relayout(drawnShape, animated: false)
    }

    @objc private func displayOptionsChanged() {
        if changesAtOnce { savedPillFlight.end() }
        motion.finish()
        root.setReduceTransparency(displayOptions().reduceTransparency)
        guard isVisible else { return }
        drawnShape = nil
        reload()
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
        microphoneMark.isHidden = true
        microphoneNotice.isHidden = true
        for view in [spinner, mark, timeLabel, microphoneMark, wordLabel] { statusStack.addArrangedSubview(view) }
        statusStack.orientation = .horizontal
        statusStack.alignment = .centerY
        statusStack.spacing = Layout.statusSpacing
        statusStack.detachesHiddenViews = true
        statusStack.translatesAutoresizingMaskIntoConstraints = false

        stopButton.configure(symbol: MeetingPanelSymbol(name: "stop.fill", size: 11, color: .systemRed), copy: MeetingPanelCopy.stopButton)
        closeButton.configure(symbol: MeetingPanelSymbol(name: "xmark", size: 11), copy: MeetingPanelCopy.closeButton)
        notesButton.configure(symbol: MeetingPanelSymbol(name: "square.and.pencil", size: 13), copy: MeetingPanelCopy.notesButton)
        hideButton.configure(symbol: MeetingPanelSymbol(name: "eye.slash", size: 11), copy: MeetingPanelCopy.hidePanelButton)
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

        for view in [statusStack, buttonsStack, microphoneNotice, noteLabel, actionsStack] { pill.addSubview(view) }
        NSLayoutConstraint.activate([
            // Its width is already the final one, so a pill that still grows to the left only uncovers it.
            microphoneNotice.trailingAnchor.constraint(equalTo: pill.trailingAnchor),
            microphoneNotice.topAnchor.constraint(equalTo: pill.topAnchor, constant: Layout.microphoneNoticeTop),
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

#if DEBUG
extension MeetingControlsPanel {
    func previewContent(status: MeetingControls.Status, recordedTime: TimeInterval? = nil,
                        transcript: LivePreview? = nil, notes: MeetingTypedNotesView? = nil,
                        microphoneWarning: MicrophoneWarning? = nil, hasUnsavedNotes: Bool = false) -> NSView {
        if let notes {
            notesView = notes
            showsNotes = true
            showsTranscript = transcript != nil
        } else if transcript != nil {
            showsTranscript = true
        }
        // The panel stays off screen like one that is about to appear: full layout, no animation.
        draw(MeetingControls(status: status, recordedTime: recordedTime, microphoneWarning: microphoneWarning,
                             hasUnsavedNotes: hasUnsavedNotes),
             preview: transcript, isAppearing: true)
        contentView = nil
        return root
    }
}
#endif
