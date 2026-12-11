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
            spin.isRemovedOnCompletion = false
            rimGradient.add(spin, forKey: Constants.rotationKey)
        }
    }

    private func stopAnimations() {
        rimGradient.removeAnimation(forKey: Constants.rotationKey)
    }
}

/// 2 pt Aurora shimmer seam between the floating pill and the live transcript drawer.
/// Falls back to a quiet `separatorColor` hairline when inactive or under Reduce Motion.
@MainActor
final class MeetingAuroraSeamView: NSView {
    private static let sweepKey = "meeting.seam.sweep"

    private let baseLine = CALayer()
    private let shimmerLayer = CAGradientLayer()
    private(set) var isShimmering = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerLayer.colors = [
            NSColor.clear.cgColor,
            NSColor(srgbRed: 0.22, green: 0.91, blue: 1.0, alpha: 0.72).cgColor,
            NSColor(srgbRed: 0.76, green: 0.42, blue: 1.0, alpha: 0.82).cgColor,
            NSColor(srgbRed: 1.0, green: 0.42, blue: 0.62, alpha: 0.72).cgColor,
            NSColor.clear.cgColor,
        ]
        shimmerLayer.locations = [0, 0.25, 0.5, 0.75, 1]
        shimmerLayer.opacity = 0
        layer?.addSublayer(baseLine)
        layer?.addSublayer(shimmerLayer)
        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseLine.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
        shimmerLayer.frame = CGRect(x: -bounds.width, y: 0, width: bounds.width * 2, height: bounds.height)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    func setActive(_ active: Bool, reducedMotion: Bool) {
        let shouldAnimate = active && !reducedMotion
        isShimmering = shouldAnimate
        if shouldAnimate {
            shimmerLayer.opacity = 1
            if shimmerLayer.animation(forKey: Self.sweepKey) == nil {
                let sweep = CABasicAnimation(keyPath: "transform.translation.x")
                sweep.fromValue = 0
                sweep.toValue = max(bounds.width, 380)
                sweep.duration = 2.6
                sweep.repeatCount = .infinity
                sweep.isRemovedOnCompletion = false
                shimmerLayer.add(sweep, forKey: Self.sweepKey)
            }
        } else {
            shimmerLayer.removeAnimation(forKey: Self.sweepKey)
            shimmerLayer.opacity = active ? 0.55 : 0
        }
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

    private let shimmerLayer = CAGradientLayer()
    private let titleLabel = NSTextField.makeLabel(size: 15, weight: .semibold)
    private let subtitleLabel = NSTextField.makeWrappingLabel(size: 13, color: .secondaryLabelColor)
    private let transcribePill = StepPill(title: "Transcribing")
    private let summarizePill = StepPill(title: "Summarizing")
    private let readyPill = StepPill(title: "Ready")
    private(set) var step: Step = .transcribing

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.2)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.8)
        shimmerLayer.colors = [
            NSColor.clear.cgColor,
            NSColor(srgbRed: 0.22, green: 0.91, blue: 1.0, alpha: 0.09).cgColor,
            NSColor(srgbRed: 0.76, green: 0.42, blue: 1.0, alpha: 0.13).cgColor,
            NSColor(srgbRed: 1.0, green: 0.42, blue: 0.62, alpha: 0.08).cgColor,
            NSColor.clear.cgColor,
        ]
        shimmerLayer.locations = [0, 0.35, 0.5, 0.65, 1]
        layer?.addSublayer(shimmerLayer)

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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.frame = CGRect(x: -bounds.width, y: 0, width: bounds.width * 2, height: bounds.height)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    func show(step: Step, reducedMotion: Bool) {
        self.step = step
        switch step {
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

        if reducedMotion {
            shimmerLayer.removeAnimation(forKey: Self.sweepKey)
            shimmerLayer.opacity = 0
        } else {
            shimmerLayer.opacity = 1
            if shimmerLayer.animation(forKey: Self.sweepKey) == nil {
                let sweep = CABasicAnimation(keyPath: "transform.translation.x")
                sweep.fromValue = 0
                sweep.toValue = 440
                sweep.duration = 2.8
                sweep.repeatCount = .infinity
                sweep.isRemovedOnCompletion = false
                shimmerLayer.add(sweep, forKey: Self.sweepKey)
            }
        }
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.045)
                : NSColor.black.withAlphaComponent(0.035)).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.47, green: 0.59, blue: 1.0, alpha: isDark ? 0.30 : 0.38).cgColor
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
                    label.textColor = .secondaryLabelColor
                    layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
                    layer?.borderColor = NSColor.clear.cgColor
                case .active:
                    label.textColor = .labelColor
                    layer?.backgroundColor = NSColor(srgbRed: 0.39, green: 0.51, blue: 1.0, alpha: 0.22).cgColor
                    layer?.borderColor = NSColor(srgbRed: 0.39, green: 0.51, blue: 1.0, alpha: 0.52).cgColor
                case .done:
                    label.textColor = NSColor.systemGreen
                    layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.14).cgColor
                    layer?.borderColor = NSColor.clear.cgColor
                }
            }
        }
    }
}
