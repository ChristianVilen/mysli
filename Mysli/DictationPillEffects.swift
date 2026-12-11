import Cocoa

/// Rotating, voice-reactive Aurora gradient rim glow around the dictation pill,
/// plus a green confirmation glow for `.pasted`.
@MainActor
final class DictationAuroraRimView: NSView {
    enum Mode: Equatable {
        case hidden
        case aurora(level: Float, warning: Bool)
        case pasted
    }

    private enum Constants {
        static let rotationKey = "aurora.rotation"
        static let rotationDuration: CFTimeInterval = 4.0
        static let minLineWidth: CGFloat = 1.75
        static let maxLineWidth: CGFloat = 3.25
        static let minOpacity: Float = 0.45
        static let maxOpacity: Float = 0.98
        static let pastedLineWidth: CGFloat = 2.2
        static let pastedOpacity: Float = 0.88
    }

    private let haloLayer = CALayer()
    private let haloGradient = CAGradientLayer()
    private let haloMask = CAShapeLayer()
    private let rimContainer = CALayer()
    private let gradientLayer = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    private var lastReducedMotion = false

    private(set) var mode: Mode = .hidden
    private(set) var rimLineWidth: CGFloat = Constants.minLineWidth
    private(set) var rimOpacity: Float = 0

    var isRotating: Bool {
        gradientLayer.animation(forKey: Constants.rotationKey) != nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        configureConicGradient(gradientLayer)
        rimMask.fillColor = nil
        rimMask.strokeColor = NSColor.white.cgColor
        rimMask.lineWidth = Constants.minLineWidth
        rimContainer.mask = rimMask
        rimContainer.opacity = 0
        rimContainer.addSublayer(gradientLayer)

        configureConicGradient(haloGradient)
        haloMask.fillColor = nil
        haloMask.strokeColor = NSColor.white.cgColor
        haloMask.lineWidth = Constants.minLineWidth * 2.2
        haloLayer.mask = haloMask
        haloLayer.opacity = 0
        haloLayer.shadowOffset = .zero
        haloLayer.addSublayer(haloGradient)

        layer?.addSublayer(haloLayer)
        layer?.addSublayer(rimContainer)
        applyColors(warning: false, pasted: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        switch mode {
        case .aurora(_, let warning): applyColors(warning: warning, pasted: false)
        case .pasted: applyColors(warning: false, pasted: true)
        case .hidden: break
        }
    }

    func setMode(_ newMode: Mode, reducedMotion: Bool) {
        let previous = mode
        mode = newMode
        lastReducedMotion = reducedMotion

        switch newMode {
        case .hidden:
            rimOpacity = 0
            rimLineWidth = Constants.minLineWidth
            stopRotation()
            CATransaction.begin()
            CATransaction.setAnimationDuration(reducedMotion ? 0 : 0.14)
            rimContainer.opacity = 0
            haloLayer.opacity = 0
            CATransaction.commit()

        case .aurora(let rawLevel, let warning):
            let level = Self.clampedLevel(rawLevel)
            let metrics = Self.metrics(for: level)
            rimLineWidth = metrics.lineWidth
            rimOpacity = metrics.opacity

            let paletteChanged: Bool
            if case .aurora(_, let oldWarning) = previous {
                paletteChanged = oldWarning != warning
            } else {
                paletteChanged = true
            }
            if paletteChanged {
                applyColors(warning: warning, pasted: false)
            }

            CATransaction.begin()
            CATransaction.setAnimationDuration(reducedMotion ? 0 : 0.09)
            rimMask.lineWidth = metrics.lineWidth
            haloMask.lineWidth = metrics.lineWidth * 2.4
            rimContainer.opacity = metrics.opacity
            haloLayer.opacity = metrics.haloOpacity
            CATransaction.commit()
            updatePaths()

            if reducedMotion {
                stopRotation()
            } else {
                startRotationIfNeeded()
            }

        case .pasted:
            rimLineWidth = Constants.pastedLineWidth
            rimOpacity = Constants.pastedOpacity
            stopRotation()
            applyColors(warning: false, pasted: true)
            CATransaction.begin()
            CATransaction.setAnimationDuration(reducedMotion ? 0 : 0.16)
            rimMask.lineWidth = Constants.pastedLineWidth
            haloMask.lineWidth = Constants.pastedLineWidth * 2.4
            rimContainer.opacity = Constants.pastedOpacity
            haloLayer.opacity = 0.42
            CATransaction.commit()
            updatePaths()
        }
    }

    static func clampedLevel(_ level: Float) -> Float {
        min(max(level, 0), 1)
    }

    static func metrics(for level: Float) -> (lineWidth: CGFloat, opacity: Float, haloOpacity: Float) {
        let clamped = clampedLevel(level)
        let lineWidth = Constants.minLineWidth + (Constants.maxLineWidth - Constants.minLineWidth) * CGFloat(clamped)
        let opacity = Constants.minOpacity + (Constants.maxOpacity - Constants.minOpacity) * clamped
        let haloOpacity: Float = 0.16 + 0.34 * clamped
        return (lineWidth, opacity, haloOpacity)
    }

    private func configureConicGradient(_ gradient: CAGradientLayer) {
        gradient.type = .conic
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 0.5, y: 0)
    }

    private func applyColors(warning: Bool, pasted: Bool) {
        let colors: [CGColor]
        if pasted {
            colors = [
                NSColor(srgbRed: 0.20, green: 0.85, blue: 0.48, alpha: 1).cgColor,
                NSColor(srgbRed: 0.16, green: 0.78, blue: 0.62, alpha: 1).cgColor,
                NSColor(srgbRed: 0.28, green: 0.90, blue: 0.54, alpha: 1).cgColor,
                NSColor(srgbRed: 0.20, green: 0.85, blue: 0.48, alpha: 1).cgColor,
            ]
        } else if warning {
            colors = [
                NSColor(srgbRed: 0.98, green: 0.64, blue: 0.14, alpha: 1).cgColor,
                NSColor(srgbRed: 0.98, green: 0.42, blue: 0.38, alpha: 1).cgColor,
                NSColor(srgbRed: 0.99, green: 0.76, blue: 0.22, alpha: 1).cgColor,
                NSColor(srgbRed: 0.96, green: 0.48, blue: 0.18, alpha: 1).cgColor,
                NSColor(srgbRed: 0.98, green: 0.64, blue: 0.14, alpha: 1).cgColor,
            ]
        } else {
            colors = [
                NSColor(srgbRed: 0.16, green: 0.84, blue: 0.94, alpha: 1).cgColor,
                NSColor(srgbRed: 0.28, green: 0.54, blue: 0.98, alpha: 1).cgColor,
                NSColor(srgbRed: 0.60, green: 0.38, blue: 0.96, alpha: 1).cgColor,
                NSColor(srgbRed: 0.92, green: 0.36, blue: 0.68, alpha: 1).cgColor,
                NSColor(srgbRed: 0.22, green: 0.86, blue: 0.66, alpha: 1).cgColor,
                NSColor(srgbRed: 0.16, green: 0.84, blue: 0.94, alpha: 1).cgColor,
            ]
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.colors = colors
        haloGradient.colors = colors
        CATransaction.commit()
    }

    private func startRotationIfNeeded() {
        guard gradientLayer.animation(forKey: Constants.rotationKey) == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = CGFloat.pi * 2
        spin.duration = Constants.rotationDuration
        spin.repeatCount = .infinity
        spin.timingFunction = CAMediaTimingFunction(name: .linear)
        gradientLayer.add(spin, forKey: Constants.rotationKey)
        haloGradient.add(spin, forKey: Constants.rotationKey)
    }

    private func stopRotation() {
        gradientLayer.removeAnimation(forKey: Constants.rotationKey)
        haloGradient.removeAnimation(forKey: Constants.rotationKey)
    }

    private func updateGeometry() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rimContainer.frame = bounds
        haloLayer.frame = bounds
        // Square larger than the pill diagonal so rotating the conic gradient never clips corners.
        let side = hypot(bounds.width, bounds.height)
        let square = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        gradientLayer.bounds = CGRect(origin: .zero, size: square.size)
        gradientLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        haloGradient.bounds = CGRect(origin: .zero, size: square.size)
        haloGradient.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
        updatePaths()
    }

    private func updatePaths() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let rimInset = rimMask.lineWidth / 2
        let rimRect = bounds.insetBy(dx: rimInset, dy: rimInset)
        let rimRadius = max(0, min(MeetingControlsPanel.Layout.cornerRadius - rimInset, rimRect.height / 2))
        let haloInset = haloMask.lineWidth / 2
        let haloRect = bounds.insetBy(dx: haloInset, dy: haloInset)
        let haloRadius = max(0, min(MeetingControlsPanel.Layout.cornerRadius - haloInset, haloRect.height / 2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rimMask.path = CGPath(roundedRect: rimRect, cornerWidth: rimRadius, cornerHeight: rimRadius, transform: nil)
        haloMask.path = CGPath(roundedRect: haloRect, cornerWidth: haloRadius, cornerHeight: haloRadius, transform: nil)
        CATransaction.commit()
    }
}

/// Living, spring-interpolated vertical waveform bars that react to microphone input amplitude.
@MainActor
final class DictationWaveformView: NSView {
    static let barCount = 9
    static let minBarHeight: CGFloat = 3.5
    static let maxBarHeight: CGFloat = 17.0
    private static let barWidth: CGFloat = 3.0
    private static let springKey = "waveform.height"

    private var bars: [CALayer] = []
    private var phase: Double = 0
    private var warning = false
    private(set) var level: Float = 0
    private(set) var barHeights: [CGFloat] = Array(repeating: minBarHeight, count: barCount)
    private(set) var usesSpringAnimation = false

    var doubleValue: Double {
        get { Double(level) }
        set { setLevel(Float(newValue), warning: warning, reducedMotion: false) }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.maxBarHeight + 1)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel("Dictation microphone level")
        for _ in 0..<Self.barCount {
            let bar = CALayer()
            bar.cornerRadius = Self.barWidth / 2
            layer?.addSublayer(bar)
            bars.append(bar)
        }
        applyBarColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        positionBars(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBarColors()
    }

    func setLevel(_ rawLevel: Float, warning: Bool, reducedMotion: Bool) {
        let clamped = DictationAuroraRimView.clampedLevel(rawLevel)
        let warningChanged = self.warning != warning
        self.level = clamped
        self.warning = warning
        self.usesSpringAnimation = !reducedMotion
        if reducedMotion {
            phase = 0
        } else {
            phase += 0.65
        }
        if warningChanged { applyBarColors() }
        barHeights = Self.barHeights(for: clamped, phase: reducedMotion ? 0 : phase,
                                     barCount: Self.barCount,
                                     minHeight: Self.minBarHeight,
                                     maxHeight: Self.maxBarHeight)
        positionBars(animated: !reducedMotion)
    }

    /// Computes symmetric, organically varied bar heights for a normalized microphone level.
    static func barHeights(for rawLevel: Float, phase: Double, barCount: Int,
                           minHeight: CGFloat, maxHeight: CGFloat) -> [CGFloat] {
        guard barCount > 0 else { return [] }
        let clamped = CGFloat(DictationAuroraRimView.clampedLevel(rawLevel))
        let center = Double(barCount - 1) / 2.0
        return (0..<barCount).map { index in
            let distance = center > 0 ? abs(Double(index) - center) / center : 0
            // Center bars are taller; outer bars taper gently like a speech envelope.
            let envelope = 1.0 - 0.52 * distance * distance
            let ripple = phase == 0 ? 1.0 : (0.78 + 0.22 * sin(phase + Double(index) * 0.95))
            let idleLift = CGFloat(0.6 * envelope)
            let active = (maxHeight - minHeight) * clamped * CGFloat(envelope * ripple)
            return min(maxHeight, max(minHeight, minHeight + idleLift + active))
        }
    }

    private func positionBars(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let count = bars.count
        let totalBarWidth = CGFloat(count) * Self.barWidth
        let spacing = count > 1 ? max(2, (bounds.width - totalBarWidth) / CGFloat(count - 1)) : 0
        let usedWidth = totalBarWidth + spacing * CGFloat(max(0, count - 1))
        let startX = (bounds.width - usedWidth) / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            let oldHeight = bar.bounds.height > 0 ? bar.bounds.height : Self.minBarHeight
            let targetHeight = min(barHeights[index], bounds.height)
            let x = startX + CGFloat(index) * (Self.barWidth + spacing) + Self.barWidth / 2
            bar.position = CGPoint(x: x, y: bounds.midY)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: targetHeight)
            if animated, abs(targetHeight - oldHeight) > 0.2 {
                let spring = CASpringAnimation(keyPath: "bounds.size.height")
                spring.fromValue = oldHeight
                spring.toValue = targetHeight
                spring.mass = 0.55
                spring.stiffness = 300
                spring.damping = 18
                spring.duration = spring.settlingDuration
                bar.add(spring, forKey: Self.springKey)
            } else if !animated {
                bar.removeAnimation(forKey: Self.springKey)
            }
        }
        CATransaction.commit()
    }

    private func applyBarColors() {
        let palette: [NSColor] = warning
            ? [
                NSColor(srgbRed: 0.98, green: 0.64, blue: 0.16, alpha: 0.95),
                NSColor(srgbRed: 0.98, green: 0.48, blue: 0.24, alpha: 0.95),
            ]
            : [
                NSColor(srgbRed: 0.16, green: 0.78, blue: 0.92, alpha: 0.95),
                NSColor(srgbRed: 0.36, green: 0.56, blue: 0.98, alpha: 0.95),
                NSColor(srgbRed: 0.62, green: 0.42, blue: 0.96, alpha: 0.95),
            ]
        let maxIndex = max(1, bars.count - 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            let t = CGFloat(index) / CGFloat(maxIndex)
            let color: NSColor
            if palette.count == 2 {
                color = palette[0].blended(withFraction: t, of: palette[1]) ?? palette[0]
            } else if t < 0.5 {
                color = palette[0].blended(withFraction: t * 2, of: palette[1]) ?? palette[0]
            } else {
                color = palette[1].blended(withFraction: (t - 0.5) * 2, of: palette[2]) ?? palette[1]
            }
            bar.backgroundColor = color.cgColor
        }
        CATransaction.commit()
    }
}

/// Soft pearlescent shimmer sweep across the pill while dictation is polishing.
@MainActor
final class DictationShimmerView: NSView {
    private static let sweepKey = "polishing.shimmer"
    private let shimmerLayer = CAGradientLayer()
    private var active = false
    private var reducedMotion = false

    var isShimmering: Bool {
        shimmerLayer.animation(forKey: Self.sweepKey) != nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = MeetingControlsPanel.Layout.cornerRadius
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.2)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.8)
        shimmerLayer.locations = [0, 0.3, 0.5, 0.7, 1]
        shimmerLayer.opacity = 0
        layer?.addSublayer(shimmerLayer)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateGeometry()
        if active && !reducedMotion {
            restartSweep()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func setActive(_ isActive: Bool, reducedMotion: Bool) {
        self.active = isActive
        self.reducedMotion = reducedMotion
        if !isActive {
            shimmerLayer.removeAnimation(forKey: Self.sweepKey)
            CATransaction.begin()
            CATransaction.setAnimationDuration(reducedMotion ? 0 : 0.14)
            shimmerLayer.opacity = 0
            CATransaction.commit()
            return
        }
        updateGeometry()
        if reducedMotion {
            shimmerLayer.removeAnimation(forKey: Self.sweepKey)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shimmerLayer.opacity = 0
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.16)
            shimmerLayer.opacity = 1
            CATransaction.commit()
            restartSweep()
        }
    }

    private func updateGeometry() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let bandWidth = max(bounds.width * 0.9, 72)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.frame = CGRect(x: -bandWidth, y: 0, width: bandWidth, height: bounds.height)
        CATransaction.commit()
    }

    private func restartSweep() {
        guard bounds.width > 0 else { return }
        let bandWidth = max(bounds.width * 0.9, 72)
        let sweep = CABasicAnimation(keyPath: "transform.translation.x")
        sweep.fromValue = 0
        sweep.toValue = bounds.width + bandWidth * 2
        sweep.duration = 1.35
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        shimmerLayer.add(sweep, forKey: Self.sweepKey)
    }

    private func applyColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let edgeAlpha: CGFloat = isDark ? 0.14 : 0.22
        let coreAlpha: CGFloat = isDark ? 0.34 : 0.46
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.colors = [
            NSColor.clear.cgColor,
            NSColor(srgbRed: 0.72, green: 0.88, blue: 1.0, alpha: edgeAlpha).cgColor,
            NSColor(srgbRed: 0.96, green: 0.94, blue: 1.0, alpha: coreAlpha).cgColor,
            NSColor(srgbRed: 0.86, green: 0.76, blue: 1.0, alpha: edgeAlpha).cgColor,
            NSColor.clear.cgColor,
        ]
        CATransaction.commit()
    }
}

/// Animated checkmark draw-in with a subtle green glow for `.pasted`.
@MainActor
final class DictationCheckmarkView: NSView {
    private static let drawKey = "pasted.stroke"
    private static let popKey = "pasted.pop"
    private let shapeLayer = CAShapeLayer()

    var hasDrawAnimation: Bool {
        shapeLayer.animation(forKey: Self.drawKey) != nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        shapeLayer.isGeometryFlipped = true
        shapeLayer.fillColor = nil
        shapeLayer.lineWidth = 2.4
        shapeLayer.lineCap = .round
        shapeLayer.lineJoin = .round
        shapeLayer.strokeEnd = 1
        shapeLayer.shadowOffset = .zero
        shapeLayer.shadowRadius = 6
        shapeLayer.shadowOpacity = 0.55
        layer?.addSublayer(shapeLayer)
        applyColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updatePath()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    func animateIn(reducedMotion: Bool) {
        updatePath()
        shapeLayer.removeAnimation(forKey: Self.drawKey)
        shapeLayer.removeAnimation(forKey: Self.popKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeLayer.strokeEnd = 1
        CATransaction.commit()
        guard !reducedMotion else { return }

        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.duration = 0.26
        draw.timingFunction = Motion.easeOut
        shapeLayer.add(draw, forKey: Self.drawKey)

        let pop = CASpringAnimation(keyPath: "transform")
        pop.fromValue = shapeLayer.scaledAboutCenter(0.65, size: shapeLayer.bounds.size)
        pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        pop.mass = 0.65
        pop.stiffness = 380
        pop.damping = 17
        pop.duration = pop.settlingDuration
        shapeLayer.add(pop, forKey: Self.popKey)
    }

    private func updatePath() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let w = bounds.width
        let h = bounds.height
        let path = CGMutablePath()
        path.move(to: CGPoint(x: w * 0.16, y: h * 0.52))
        path.addLine(to: CGPoint(x: w * 0.40, y: h * 0.76))
        path.addLine(to: CGPoint(x: w * 0.84, y: h * 0.26))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeLayer.frame = bounds
        shapeLayer.path = path
        CATransaction.commit()
    }

    private func applyColor() {
        let color = NSColor.systemGreen.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeLayer.strokeColor = color
        shapeLayer.shadowColor = color
        CATransaction.commit()
    }
}
