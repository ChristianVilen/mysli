import Cocoa

/// Calm Aurora conic rim overlay for `MeetingControlsPanel`.
/// Draws a crisp 1.5 pt conic gradient rim plus a soft inner-edge glow inside `bounds`,
/// keeping the panel's exact frame geometry and native window shadow intact.
@MainActor
final class MeetingAuroraRimView: NSView {
    enum Mode: Equatable {
        case hidden
        case recording
        case paused
        case saved
    }

    private enum Constants {
        static let rotationKey = "meeting.aurora.rotation"
        static let rotationDuration: CFTimeInterval = 6.5
        static let rimWidth: CGFloat = 1.25
    }

    private let rimContainer = CALayer()
    private let rimGradient = CAGradientLayer()
    private let rimMask = CAShapeLayer()

    private let cornerRadius: CGFloat
    private(set) var mode: Mode = .hidden

    var isRotating: Bool {
        rimGradient.animation(forKey: Constants.rotationKey) != nil
    }

    init(cornerRadius: CGFloat = MeetingControlsPanel.Layout.cornerRadius) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous

        rimGradient.type = .conic
        rimGradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        rimGradient.endPoint = CGPoint(x: 0.5, y: 0)

        rimMask.fillColor = nil
        rimMask.strokeColor = NSColor.white.cgColor
        rimMask.lineWidth = Constants.rimWidth
        rimContainer.mask = rimMask
        rimContainer.opacity = 0
        rimContainer.addSublayer(rimGradient)

        layer?.addSublayer(rimContainer)
        applyColors(for: .recording)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    func setMode(_ newMode: Mode, reducedMotion: Bool) {
        let modeChanged = mode != newMode
        mode = newMode
        if modeChanged {
            applyColors(for: newMode)
        }

        switch newMode {
        case .hidden:
            stopAnimations()
            Motion.animate(duration: reducedMotion ? 0 : 0.16) {
                rimContainer.opacity = 0
            }

        case .recording:
            Motion.animate(duration: reducedMotion ? 0 : 0.22) {
                rimContainer.opacity = 0.58
            }
            if reducedMotion {
                stopAnimations()
            } else {
                startRecordingAnimationsIfNeeded()
            }

        case .paused:
            stopAnimations()
            Motion.animate(duration: reducedMotion ? 0 : 0.20) {
                rimContainer.opacity = 0.42
            }

        case .saved:
            stopAnimations()
            Motion.animate(duration: reducedMotion ? 0 : 0.18) {
                rimContainer.opacity = 0.78
            }
        }
    }

    private func applyColors(for mode: Mode) {
        let colors: [CGColor]
        switch mode {
        case .hidden, .recording:
            let cyan = NSColor(srgbRed: 0.22, green: 0.91, blue: 1.0, alpha: 1).cgColor
            colors = [
                cyan,
                NSColor(srgbRed: 0.39, green: 0.51, blue: 1.0, alpha: 1).cgColor,
                NSColor(srgbRed: 0.76, green: 0.42, blue: 1.0, alpha: 1).cgColor,
                NSColor(srgbRed: 1.0, green: 0.42, blue: 0.62, alpha: 1).cgColor,
                NSColor(srgbRed: 1.0, green: 0.72, blue: 0.42, alpha: 1).cgColor,
                cyan,
            ]
        case .paused:
            let amber = NSColor(srgbRed: 0.96, green: 0.73, blue: 0.26, alpha: 1).cgColor
            let silver = NSColor(srgbRed: 0.71, green: 0.76, blue: 0.84, alpha: 0.85).cgColor
            colors = [amber, silver, amber]
        case .saved:
            let emerald = NSColor(srgbRed: 0.22, green: 0.90, blue: 0.61, alpha: 1).cgColor
            colors = [
                emerald,
                NSColor(srgbRed: 0.17, green: 0.78, blue: 0.66, alpha: 1).cgColor,
                NSColor(srgbRed: 0.32, green: 0.95, blue: 0.68, alpha: 1).cgColor,
                emerald,
            ]
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rimGradient.colors = colors
        CATransaction.commit()
    }

    private func updateGeometry() {
        guard bounds.width > 2, bounds.height > 2 else { return }
        let side = hypot(bounds.width, bounds.height) + 8
        let square = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        let rimRect = bounds.insetBy(dx: Constants.rimWidth / 2, dy: Constants.rimWidth / 2)
        let rimRadius = max(0, cornerRadius - Constants.rimWidth / 2)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rimContainer.frame = bounds
        rimGradient.frame = square
        rimMask.frame = bounds
        rimMask.path = CGPath(roundedRect: rimRect, cornerWidth: rimRadius, cornerHeight: rimRadius, transform: nil)
        CATransaction.commit()
    }

    private func startRecordingAnimationsIfNeeded() {
        if rimGradient.animation(forKey: Constants.rotationKey) == nil {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -CGFloat.pi * 2
            spin.duration = Constants.rotationDuration
            spin.repeatCount = .infinity
            spin.timingFunction = CAMediaTimingFunction(name: .linear)
            spin.preferredFrameRateRange = AuroraWave.frameRateRange
            spin.isRemovedOnCompletion = false
            rimGradient.add(spin, forKey: Constants.rotationKey)
        }
    }

    private func stopAnimations() {
        rimGradient.removeAnimation(forKey: Constants.rotationKey)
    }
}

/// Builds a 3-cycle cosine-feathered sRGB gradient so translating by one spatial period (`1/3` of the layer width)
/// wraps with zero visual seam, zero Mach-band creases, and no sublayer edge ever crossing the visible view.
private enum AuroraWave {
    static let cycles = 3
    private static let stepsPerCycle = 12
    static let frameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)

    struct Stop {
        var r: CGFloat
        var g: CGFloat
        var b: CGFloat
        var peakAlpha: CGFloat
    }

    static func apply(to layer: CAGradientLayer, cyan: Stop, violet: Stop, rose: Stop) {
        let totalSteps = cycles * stepsPerCycle
        var colors: [CGColor] = []
        var locations: [NSNumber] = []
        colors.reserveCapacity(totalSteps + 1)
        locations.reserveCapacity(totalSteps + 1)

        for index in 0...totalSteps {
            let phase = CGFloat(index % stepsPerCycle) / CGFloat(stepsPerCycle)
            let envelope = pow(sin(.pi * phase), 2.6)
            let color: Stop
            if phase <= 0.5 {
                let t = smoothstep(phase * 2)
                color = mix(cyan, violet, t: t)
            } else {
                let t = smoothstep((phase - 0.5) * 2)
                color = mix(violet, rose, t: t)
            }
            let alpha = phase == 0 ? 0 : color.peakAlpha * envelope
            let rgb = phase == 0 ? mix(cyan, rose, t: 0.5) : color
            colors.append(NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: alpha).cgColor)
            locations.append(NSNumber(value: Double(index) / Double(totalSteps)))
        }

        layer.colors = colors
        layer.locations = locations
    }

    static func makeSweepAnimation(period: CGFloat, duration: CFTimeInterval) -> CABasicAnimation {
        let sweep = CABasicAnimation(keyPath: "transform.translation.x")
        sweep.fromValue = 0
        sweep.toValue = period
        sweep.duration = duration
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .linear)
        sweep.preferredFrameRateRange = frameRateRange
        sweep.isRemovedOnCompletion = false
        return sweep
    }

    private static func smoothstep(_ x: CGFloat) -> CGFloat {
        let clamped = min(max(x, 0), 1)
        return clamped * clamped * (3 - 2 * clamped)
    }

    private static func mix(_ a: Stop, _ b: Stop, t: CGFloat) -> Stop {
        Stop(
            r: a.r + (b.r - a.r) * t,
            g: a.g + (b.g - a.g) * t,
            b: a.b + (b.b - a.b) * t,
            peakAlpha: a.peakAlpha + (b.peakAlpha - a.peakAlpha) * t
        )
    }
}

/// 2 pt Aurora shimmer seam between the floating pill and the live transcript drawer.
/// Falls back to a quiet `separatorColor` hairline when inactive or under Reduce Motion.
@MainActor
final class MeetingAuroraSeamView: NSView {
    private static let sweepKey = "meeting.seam.sweep"
    private static let sweepDuration: CFTimeInterval = 3.2

    private let baseLine = CALayer()
    private let shimmerLayer = CAGradientLayer()
    private var active = false
    private var reducedMotion = false
    private var activeSweepPeriod: CGFloat = 0

    var isShimmering: Bool {
        shimmerLayer.animation(forKey: Self.sweepKey) != nil
    }

    private(set) var sweepPeriod: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        AuroraWave.apply(
            to: shimmerLayer,
            cyan: .init(r: 0.22, g: 0.91, b: 1.0, peakAlpha: 0.72),
            violet: .init(r: 0.76, g: 0.42, b: 1.0, peakAlpha: 0.82),
            rose: .init(r: 1.0, g: 0.42, b: 0.62, peakAlpha: 0.72)
        )
        shimmerLayer.opacity = 0
        layer?.addSublayer(baseLine)
        layer?.addSublayer(shimmerLayer)
        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        updateGeometry()
        syncAnimation()
    }

    override func viewDidHide() {
        super.viewDidHide()
        syncAnimation()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncAnimation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    func setActive(_ active: Bool, reducedMotion: Bool) {
        self.active = active
        self.reducedMotion = reducedMotion
        updateGeometry()
        syncAnimation()
    }

    private func updateGeometry() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let period = max(480, ceil(bounds.width * 1.35 / 32) * 32)
        sweepPeriod = period
        let totalWidth = period * CGFloat(AuroraWave.cycles)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseLine.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
        shimmerLayer.frame = CGRect(x: bounds.midX - totalWidth / 2, y: 0, width: totalWidth, height: bounds.height)
        CATransaction.commit()
    }

    private func syncAnimation() {
        let shouldAnimate = active && !reducedMotion && !isHiddenOrHasHiddenAncestor && bounds.width > 0 && bounds.height > 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if shouldAnimate {
            shimmerLayer.opacity = 1
            if shimmerLayer.animation(forKey: Self.sweepKey) == nil || activeSweepPeriod != sweepPeriod {
                activeSweepPeriod = sweepPeriod
                shimmerLayer.add(AuroraWave.makeSweepAnimation(period: sweepPeriod, duration: Self.sweepDuration),
                                 forKey: Self.sweepKey)
            }
        } else {
            shimmerLayer.removeAnimation(forKey: Self.sweepKey)
            activeSweepPeriod = 0
            shimmerLayer.opacity = active ? 0.55 : 0
        }
        CATransaction.commit()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            baseLine.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}

/// Liquid Glass Aurora-shimmering progress card shown in the Meeting Viewer while Whisper
/// transcribes or the AI tool writes `summary.md`.
@MainActor
final class MeetingProcessingCardView: NSView {
    enum Step: Equatable {
        case transcribing
        case summarizing
    }

    private static let sweepKey = "meeting.processing.sweep"
    private static let sweepDuration: CFTimeInterval = 4.0
    private static let tiltAngle: CGFloat = 16 * .pi / 180

    private let shimmerTiltLayer = CALayer()
    private let shimmerLayer = CAGradientLayer()
    private let titleLabel = NSTextField.makeLabel(size: 15, weight: .semibold)
    private let subtitleLabel = NSTextField.makeWrappingLabel(size: 13, color: ReadableColor.quiet)
    private let transcribePill = StepPill(title: "Transcribing")
    private let summarizePill = StepPill(title: "Summarizing")
    private let readyPill = StepPill(title: "Ready")
    private var reducedMotion = false
    private var activeSweepPeriod: CGFloat = 0
    private(set) var step: Step = .transcribing
    private(set) var isWaiting = false
    private(set) var sweepPeriod: CGFloat = 0

    var isShimmering: Bool {
        shimmerLayer.animation(forKey: Self.sweepKey) != nil
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        shimmerTiltLayer.transform = CATransform3DMakeRotation(Self.tiltAngle, 0, 0, 1)
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerTiltLayer.addSublayer(shimmerLayer)
        layer?.addSublayer(shimmerTiltLayer)

        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let steps = NSStackView(views: [transcribePill, summarizePill, readyPill])
        steps.orientation = .horizontal
        steps.spacing = 8

        let stack = NSStackView(views: [titleLabel, subtitleLabel, steps])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(16, after: subtitleLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -22),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])
        updateAppearanceColors()
        show(step: .transcribing, reducedMotion: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        updateGeometry()
        syncAnimation()
    }

    override func viewDidHide() {
        super.viewDidHide()
        syncAnimation()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncAnimation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    /// `isWaiting`: the step starts after the job of another meeting.
    func show(step: Step, isWaiting: Bool = false, reducedMotion: Bool) {
        self.step = step
        self.isWaiting = isWaiting
        self.reducedMotion = reducedMotion
        switch step {
        case _ where isWaiting:
            titleLabel.stringValue = "Waiting for another meeting…"
            subtitleLabel.stringValue = "\(Bundle.main.appName) works on one meeting at a time. This one starts by itself."
            transcribePill.setState(step == .transcribing ? .pending : .done,
                                    title: step == .transcribing ? "Transcribing" : "✓ Transcribed")
            summarizePill.setState(.pending, title: "Summarizing")
            readyPill.setState(.pending, title: "Ready")
        case .transcribing:
            titleLabel.stringValue = "✦ Transcribing meeting…"
            subtitleLabel.stringValue = "Whisper is transcribing the recording on this Mac. The summary will follow automatically."
            transcribePill.setState(.active, title: "Transcribing")
            summarizePill.setState(.pending, title: "Summarizing")
            readyPill.setState(.pending, title: "Ready")
        case .summarizing:
            titleLabel.stringValue = "✦ Writing meeting summary…"
            subtitleLabel.stringValue = "Transcript is ready. Summarizing key decisions and action items."
            transcribePill.setState(.done, title: "✓ Transcribed")
            summarizePill.setState(.active, title: "Summarizing")
            readyPill.setState(.pending, title: "Ready")
        }
        updateGeometry()
        syncAnimation()
    }

    /// Renders the card's tilted shimmer layer at `translationX` into `context` for loop-continuity tests.
    func renderShimmerForTesting(in context: CGContext, translationX: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.transform = CATransform3DMakeTranslation(translationX, 0, 0)
        CATransaction.commit()
        context.saveGState()
        context.translateBy(x: shimmerTiltLayer.position.x, y: shimmerTiltLayer.position.y)
        context.rotate(by: Self.tiltAngle)
        shimmerTiltLayer.render(in: context)
        context.restoreGState()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    private func updateGeometry() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let diagonal = hypot(bounds.width, bounds.height)
        let period = max(640, ceil(diagonal * 1.3 / 32) * 32)
        let bandHeight = max(560, ceil(diagonal + 48))
        let totalWidth = period * CGFloat(AuroraWave.cycles)
        sweepPeriod = period

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerTiltLayer.bounds = CGRect(x: -bounds.width / 2, y: -bounds.height / 2,
                                         width: bounds.width, height: bounds.height)
        shimmerTiltLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        shimmerLayer.frame = CGRect(x: -totalWidth / 2, y: -bandHeight / 2, width: totalWidth, height: bandHeight)
        CATransaction.commit()
    }

    private func syncAnimation() {
        let shouldAnimate = !reducedMotion && !isHiddenOrHasHiddenAncestor && bounds.width > 0 && bounds.height > 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if shouldAnimate {
            shimmerLayer.opacity = 1
            if shimmerLayer.animation(forKey: Self.sweepKey) == nil || activeSweepPeriod != sweepPeriod {
                activeSweepPeriod = sweepPeriod
                shimmerLayer.add(AuroraWave.makeSweepAnimation(period: sweepPeriod, duration: Self.sweepDuration),
                                 forKey: Self.sweepKey)
            }
        } else {
            shimmerLayer.removeAnimation(forKey: Self.sweepKey)
            activeSweepPeriod = 0
            shimmerLayer.opacity = 0
        }
        CATransaction.commit()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.045)
                : NSColor.black.withAlphaComponent(0.035)).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.47, green: 0.59, blue: 1.0, alpha: isDark ? 0.30 : 0.38).cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            AuroraWave.apply(
                to: shimmerLayer,
                cyan: .init(r: 0.22, g: 0.91, b: 1.0, peakAlpha: isDark ? 0.10 : 0.09),
                violet: .init(r: 0.76, g: 0.42, b: 1.0, peakAlpha: isDark ? 0.14 : 0.12),
                rose: .init(r: 1.0, g: 0.42, b: 0.62, peakAlpha: isDark ? 0.09 : 0.08)
            )
            CATransaction.commit()
        }
    }

    private final class StepPill: NSView {
        enum State { case pending, active, done }

        private let label = NSTextField.makeLabel(size: 11.5, weight: .semibold)
        private var state: State = .pending

        init(title: String) {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = 11
            layer?.borderWidth = 1
            label.stringValue = title
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
                label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            ])
            applyStyle()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyStyle()
        }

        func setState(_ newState: State, title: String) {
            state = newState
            label.stringValue = title
            applyStyle()
        }

        private func applyStyle() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                switch state {
                case .pending:
                    label.textColor = ReadableColor.quiet
                    layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
                    layer?.borderColor = NSColor.clear.cgColor
                case .active:
                    label.textColor = .labelColor
                    layer?.backgroundColor = NSColor(srgbRed: 0.39, green: 0.51, blue: 1.0, alpha: 0.22).cgColor
                    layer?.borderColor = NSColor(srgbRed: 0.39, green: 0.51, blue: 1.0, alpha: 0.52).cgColor
                case .done:
                    label.textColor = ReadableColor.text(.systemGreen, on: .button)
                    layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.14).cgColor
                    layer?.borderColor = NSColor.clear.cgColor
                }
            }
        }
    }
}
