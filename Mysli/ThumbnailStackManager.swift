import Cocoa

@MainActor
class ThumbnailStackManager {
    private(set) var entries: [(panel: ThumbnailPanel, result: CaptureResult)] = []
    private(set) var canAttachToMeeting = false
    var onEdit: ((CaptureResult, NSRect) -> Void)?
    /// Gets the frame of the thumbnail. Returns `true` when the screenshot was attached and the thumbnail should be dismissed.
    var onAttachToMeeting: ((CaptureResult, NSRect) -> Bool)?
    private let store: ImageStoring
    private let screens: Screens
    private let alertSaveFailure: @MainActor (Error) -> Void
    private let alertDeleteFailure: @MainActor (Error) -> Void
    private let reduceMotion: () -> Bool
    private var combineButtons: [CombineButton] = []
    private var mergingPanels: [ThumbnailPanel] = []
    private var currentDuration: TimeInterval = 5.0
    private var currentVisibleFrame: CGRect?
    private static let maxCount = 5

    init(store: ImageStoring, screens: Screens = SystemScreens(),
         alertSaveFailure: @escaping @MainActor (Error) -> Void = CaptureFlow.showSaveFailureAlert,
         alertDeleteFailure: @escaping @MainActor (Error) -> Void = CaptureFlow.showDeleteFailureAlert,
         reduceMotion: @escaping () -> Bool = { Motion.isReduced }) {
        self.store = store
        self.screens = screens
        self.alertSaveFailure = alertSaveFailure
        self.alertDeleteFailure = alertDeleteFailure
        self.reduceMotion = reduceMotion
    }

    /// Window IDs of all active floating thumbnail panels and Combine buttons,
    /// used to exclude the stack from new ScreenCaptureKit captures without hiding it.
    var activeWindowIDs: Set<CGWindowID> {
        let windows: [NSWindow] = entries.map(\.panel) + combineButtons + mergingPanels
        return Set(windows.compactMap { window in
            guard window.windowNumber > 0 else { return nil }
            return CGWindowID(exactly: window.windowNumber)
        })
    }

    func setCanAttachToMeeting(_ canAttach: Bool) {
        guard canAttachToMeeting != canAttach else { return }
        canAttachToMeeting = canAttach
        for entry in entries {
            entry.panel.showsAttachToMeeting = canAttach
        }
    }

    func add(image: NSImage, result: CaptureResult, screen: ScreenGeometry, duration: TimeInterval) {
        currentDuration = duration
        currentVisibleFrame = screen.visibleFrame

        let panel = makePanel(image: image)
        entries.insert((panel: panel, result: result), at: 0)

        // Enforce max count — drop oldest (last in array)
        if entries.count > Self.maxCount {
            let oldest = entries.removeLast()
            oldest.panel.cancelDismissTimer()
            oldest.panel.close()
        }

        // Timer logic
        if entries.count > 1 {
            for entry in entries { entry.panel.cancelDismissTimer() }
        } else if duration > 0 {
            panel.startDismissTimer(duration: duration)
        }

        let reduced = reduceMotion()
        let frames = repositionAll(animated: !reduced, excluding: panel)
        let targetFrame = frames.first ?? panel.frame

        if reduced {
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 0
            panel.orderFront(nil)
            panel.animateEntrance(reducedMotion: true)
        } else {
            let startFrame = ScreenshotMotion.flyInStartFrame(for: targetFrame, in: screen.visibleFrame)
            panel.setFrame(startFrame, display: false)
            panel.alphaValue = 0
            panel.orderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = ScreenshotMotion.flyInDuration
                ctx.timingFunction = ScreenshotMotion.springCurve
                panel.animator().setFrame(targetFrame, display: true)
            }
            panel.animateEntrance(reducedMotion: false)
        }
    }

    func remove(panel: ThumbnailPanel) {
        panel.cancelDismissTimer()
        panel.close()
        entries.removeAll(where: { $0.panel === panel })

        startDismissTimerIfAlone()

        if entries.isEmpty {
            // The stack holds the full-resolution captures; once the last
            // panel closes they deallocate, so hand the freed pages back
            // to the OS.
            MemoryReclaim.schedule()
        }

        repositionAll(animated: !reduceMotion())
    }

    func combine(upperIndex: Int, lowerIndex: Int) {
        guard upperIndex < entries.count, lowerIndex < entries.count else { return }

        // entries: index 0 = newest (visual top), last = oldest (visual bottom)
        // Chronological: older on top in combined image
        let olderEntry = entries[max(upperIndex, lowerIndex)]
        let newerEntry = entries[min(upperIndex, lowerIndex)]

        // A combined image that is not saved has no file, so it gets no
        // thumbnail, and the two source thumbnails stay.
        let stored: CaptureResult?
        do {
            stored = try store.storeCombined(top: olderEntry.result.image, bottom: newerEntry.result.image)
        } catch {
            Log.capture.error("Combined screenshot not saved: \(ErrorTag(error))")
            alertSaveFailure(error)
            return
        }
        guard let combinedResult = stored else {
            Log.capture.error("Screenshots not combined: no picture was made")
            return
        }

        let upperFrame = newerEntry.panel.frame
        let lowerFrame = olderEntry.panel.frame
        let sourcePanels = [olderEntry.panel, newerEntry.panel]
        for p in sourcePanels {
            p.cancelDismissTimer()
        }
        entries.removeAll(where: { e in e.panel === olderEntry.panel || e.panel === newerEntry.panel })

        // Insert combined at the upper position
        let panel = makePanel(image: combinedResult.image)
        let safeIndex = min(min(upperIndex, lowerIndex), entries.count)
        entries.insert((panel: panel, result: combinedResult), at: safeIndex)

        startDismissTimerIfAlone()

        let reduced = reduceMotion()
        let frames = repositionAll(animated: !reduced, excluding: panel)
        let targetFrame = safeIndex < frames.count ? frames[safeIndex] : panel.frame
        let visible = currentVisibleFrame ?? screens.mainOrPrimary?.visibleFrame ?? .zero

        if reduced {
            for p in sourcePanels { p.close() }
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 0
            panel.orderFront(nil)
            panel.animateEntrance(reducedMotion: true)
        } else {
            animateSourcePanelsMerging(sourcePanels, upper: upperFrame, lower: lowerFrame, in: visible)

            let mergeStart = ScreenshotMotion.combineMergeFrame(for: targetFrame, upper: upperFrame, lower: lowerFrame, in: visible)
            panel.setFrame(mergeStart, display: false)
            panel.alphaValue = 0
            panel.orderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = ScreenshotMotion.combineSettleDuration
                ctx.timingFunction = ScreenshotMotion.springCurve
                panel.animator().setFrame(targetFrame, display: true)
            }
            panel.fadeIn(duration: 0.16, timingFunction: Motion.easeOut)
            panel.playCombineSheen(reducedMotion: false)
        }
    }

    func closeAll() {
        for entry in entries {
            entry.panel.cancelDismissTimer()
            entry.panel.close()
        }
        entries.removeAll()
        for btn in combineButtons { btn.close() }
        combineButtons.removeAll()
        for panel in mergingPanels { panel.close() }
        mergingPanels.removeAll()
    }

    // MARK: - Private

    /// Only the last thumbnail goes away by itself.
    private func startDismissTimerIfAlone() {
        guard entries.count == 1, currentDuration > 0 else { return }
        entries[0].panel.startDismissTimer(duration: currentDuration)
    }

    private func animateSourcePanelsMerging(_ panels: [ThumbnailPanel], upper: NSRect, lower: NSRect, in visibleFrame: CGRect) {
        for p in panels {
            p.ignoresMouseEvents = true
            mergingPanels.append(p)
            let mergeTarget = ScreenshotMotion.combineMergeFrame(for: p.frame, upper: upper, lower: lower, in: visibleFrame)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = ScreenshotMotion.combineMergeDuration
                ctx.timingFunction = Motion.easeInOut
                p.animator().setFrame(mergeTarget, display: true)
                p.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak p] in
                Task { @MainActor in
                    guard let p else { return }
                    p.close()
                    self?.mergingPanels.removeAll(where: { $0 === p })
                }
            })
        }
    }

    private func makePanel(image: NSImage) -> ThumbnailPanel {
        let visible = currentVisibleFrame ?? screens.mainOrPrimary?.visibleFrame ?? .zero
        let layout = ThumbnailPanel.layout(for: image.size, in: visible)
        let size = layout.panel
        let frame = NSRect(
            x: visible.maxX - size.width - ThumbnailPanel.padding,
            y: visible.minY + ThumbnailPanel.padding,
            width: size.width,
            height: size.height
        )

        let panel = ThumbnailPanel(image: image, frame: frame, imageSize: layout.image,
                                   showsAttachToMeeting: canAttachToMeeting)

        panel.onDismiss = { [weak self, weak panel] in
            guard let self, let panel else { return }
            self.remove(panel: panel)
        }
        panel.onEdit = { [weak self, weak panel] in
            guard let self, let panel else { return }
            let result = self.entries.first(where: { $0.panel === panel })?.result
            let sourceFrame = panel.frame
            self.remove(panel: panel)
            if let result { self.onEdit?(result, sourceFrame) }
        }

        panel.onDelete = { [weak self, weak panel] in
            guard let self, let panel,
                  let result = self.entries.first(where: { $0.panel === panel })?.result else { return }
            do {
                try self.store.delete(at: result.fileURL)
                self.remove(panel: panel)
            } catch {
                Log.capture.error("Screenshot not moved to the Trash: \(ErrorTag(error))")
                panel.cancelDismissTimer()
                self.alertDeleteFailure(error)
                self.startDismissTimerIfAlone()
            }
        }

        panel.onAttachToMeeting = { [weak self, weak panel] in
            guard let self, let panel,
                  let result = self.entries.first(where: { $0.panel === panel })?.result else { return }
            if self.onAttachToMeeting?(result, panel.frame) == true {
                self.remove(panel: panel)
            }
        }

        return panel
    }

    /// Makes the tallest thumbnails lower until the stack fits the screen, and larger again when there is room.
    private func fitStackHeight(in visible: CGRect) {
        let naturalHeights = entries
            .map { ThumbnailPanel.layout(for: $0.result.image.size, in: visible).panel.height }
            .sorted()
        var limit = ThumbnailPanel.maxImageHeight
        var room = visible.height - 2 * ThumbnailPanel.padding - CGFloat(entries.count - 1) * ThumbnailPanel.gap
        for (index, height) in naturalHeights.enumerated() {
            let share = room / CGFloat(naturalHeights.count - index)
            if height > share {
                limit = floor(share)
                break
            }
            room -= height
        }
        for entry in entries {
            let layout = ThumbnailPanel.layout(for: entry.result.image.size, in: visible, heightLimit: limit)
            if entry.panel.frame.size != layout.panel {
                entry.panel.resize(to: layout, image: entry.result.image)
            }
        }
    }

    @discardableResult
    private func repositionAll(animated: Bool, excluding excludedPanel: ThumbnailPanel? = nil) -> [NSRect] {
        guard let visible = currentVisibleFrame else { return [] }

        // Remove old combine buttons
        for btn in combineButtons { btn.close() }
        combineButtons.removeAll()

        fitStackHeight(in: visible)

        let rightEdge = visible.maxX - ThumbnailPanel.padding
        var y = visible.minY + ThumbnailPanel.padding
        var frames = Array(repeating: NSRect.zero, count: entries.count)

        // Stack from bottom: oldest (last) at bottom, newest (first) at top
        let reversed = Array(entries.enumerated()).reversed()

        for (i, entry) in reversed {
            let size = entry.panel.frame.size
            let newFrame = NSRect(x: rightEdge - size.width, y: y, width: size.width, height: size.height)
            frames[i] = newFrame

            if entry.panel !== excludedPanel {
                if animated {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = ScreenshotMotion.repositionDuration
                        ctx.timingFunction = ScreenshotMotion.springCurve
                        entry.panel.animator().setFrame(newFrame, display: true)
                    }
                } else {
                    entry.panel.setFrame(newFrame, display: true)
                }
            }

            y += size.height

            // Add combine button between this panel and the next one above
            let aboveIndex = i - 1
            if aboveIndex >= 0 {
                // Two narrow panels are narrower than the button, so the
                // centred button can reach past the edge of the screen.
                let pairWidth = max(size.width, entries[aboveIndex].panel.frame.width)
                let centredX = rightEdge - pairWidth / 2 - CombineButton.buttonWidth / 2
                let btnFrame = NSRect(
                    x: min(max(centredX, visible.minX), visible.maxX - CombineButton.buttonWidth),
                    y: y + (ThumbnailPanel.gap - CombineButton.buttonHeight) / 2,
                    width: CombineButton.buttonWidth,
                    height: CombineButton.buttonHeight
                )
                let btn = CombineButton(frame: btnFrame)
                let lower = i
                let upper = aboveIndex
                btn.onCombine = { [weak self] in
                    self?.combine(upperIndex: upper, lowerIndex: lower)
                }
                combineButtons.append(btn)
                if animated {
                    btn.alphaValue = 0
                    btn.orderFront(nil)
                    btn.fadeIn(duration: 0.16, timingFunction: Motion.easeOut)
                } else {
                    btn.orderFront(nil)
                }
            }

            y += ThumbnailPanel.gap
        }

        return frames
    }
}
