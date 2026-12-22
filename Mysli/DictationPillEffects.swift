import Cocoa
import CoreImage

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
        static let rotationDuration: CFTimeInterval = 3.8
        static let minLineWidth: CGFloat = 1.8
        static let maxLineWidth: CGFloat = 2.6
        static let minHaloStroke: CGFloat = 7.0
        static let maxHaloStroke: CGFloat = 13.0
        static let minOpacity: Float = 0.65
        static let maxOpacity: Float = 0.98
        static let pastedLineWidth: CGFloat = 2.2
        static let pastedHaloStroke: CGFloat = 10.0
        static let pastedOpacity: Float = 0.92
    }

    // Unmasked blur container so CIGaussianBlur feathers freely outward without being clipped by a mask.
    private let haloBlurContainer = CALayer()
    private let haloMaskedLayer = CALayer()
    private let haloGradientLayer = CAGradientLayer()
    private let haloMask = CAShapeLayer()

    private let rimContainer = CALayer()
    private let gradientLayer = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    private let pillInset: CGFloat
    private let cornerRadius: CGFloat
    private var currentHaloStroke: CGFloat = Constants.minHaloStroke

    private(set) var mode: Mode = .hidden
    private(set) var rimLineWidth: CGFloat = Constants.minLineWidth
    private(set) var rimOpacity: Float = 0

    var isRotating: Bool {
        gradientLayer.animation(forKey: Constants.rotationKey) != nil
    }

    init(pillInset: CGFloat = 0, cornerRadius: CGFloat = MeetingControlsPanel.Layout.cornerRadius) {
        self.pillInset = pillInset
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        layer?.masksToBounds = false

        // Option A: Crisp 2pt Aurora rim on the glass edge + soft outward Gaussian bloom from a hollow outer ring
        // (keeping the glass interior clean and untinted).
        for grad in [haloGradientLayer, gradientLayer] {
            grad.type = .conic
            grad.startPoint = CGPoint(x: 0.5, y: 0.5)
            grad.endPoint = CGPoint(x: 0.5, y: 0)
        }

        haloMask.fillColor = nil
        haloMask.strokeColor = NSColor.white.cgColor
        haloMask.lineWidth = Constants.minHaloStroke

        haloMaskedLayer.mask = haloMask
        haloMaskedLayer.masksToBounds = false
        haloMaskedLayer.addSublayer(haloGradientLayer)

        haloBlurContainer.opacity = 0
        haloBlurContainer.masksToBounds = false
        if let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 13.0]) {
            haloBlurContainer.filters = [blur]
        }
        haloBlurContainer.addSublayer(haloMaskedLayer)

        rimMask.fillColor = nil
        rimMask.strokeColor = NSColor.white.cgColor
        rimMask.lineWidth = Constants.minLineWidth
        rimContainer.mask = rimMask
        rimContainer.opacity = 0
        rimContainer.addSublayer(gradientLayer)

        layer?.addSublayer(haloBlurContainer)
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

        switch newMode {
        case .hidden:
            rimOpacity = 0
            rimLineWidth = Constants.minLineWidth
            stopRotation()
            Motion.animate(duration: reducedMotion ? 0 : 0.14) {
                rimContainer.opacity = 0
                haloBlurContainer.opacity = 0
            }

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

            currentHaloStroke = metrics.haloStroke
            Motion.animate(duration: reducedMotion ? 0 : 0.09) {
                rimMask.lineWidth = metrics.lineWidth
                haloMask.lineWidth = metrics.haloStroke
                rimContainer.opacity = metrics.opacity
                haloBlurContainer.opacity = metrics.haloOpacity
            }
            updatePaths()

            if reducedMotion {
                stopRotation()
            } else {
                startRotationIfNeeded()
            }

        case .pasted:
            rimLineWidth = Constants.pastedLineWidth
            rimOpacity = Constants.pastedOpacity
            currentHaloStroke = Constants.pastedHaloStroke
            stopRotation()
            applyColors(warning: false, pasted: true)
            Motion.animate(duration: reducedMotion ? 0 : 0.16) {
                rimMask.lineWidth = Constants.pastedLineWidth
                haloMask.lineWidth = Constants.pastedHaloStroke
                rimContainer.opacity = Constants.pastedOpacity
                haloBlurContainer.opacity = 0.85
            }
            updatePaths()
        }
    }

    static func clampedLevel(_ level: Float) -> Float {
        min(max(level, 0), 1)
    }

    static func perceptualLevel(_ level: Float) -> Float {
        let clamped = clampedLevel(level)
        return clamped > 0.005 ? pow(clamped, 0.45) : 0
    }

    static func metrics(for level: Float) -> (lineWidth: CGFloat, opacity: Float, haloOpacity: Float, haloStroke: CGFloat) {
        let boosted = perceptualLevel(level)
        let lineWidth = Constants.minLineWidth + (Constants.maxLineWidth - Constants.minLineWidth) * CGFloat(boosted)
        let opacity = Constants.minOpacity + (Constants.maxOpacity - Constants.minOpacity) * boosted
        let haloOpacity: Float = 0.45 + 0.55 * boosted
        let haloStroke = Constants.minHaloStroke + (Constants.maxHaloStroke - Constants.minHaloStroke) * CGFloat(boosted)
        return (lineWidth, opacity, haloOpacity, haloStroke)
    }

    private func applyColors(warning: Bool, pasted: Bool) {
        let colors: [CGColor]
        if pasted {
            let green = NSColor(srgbRed: 0.22, green: 0.90, blue: 0.61, alpha: 1).cgColor
            colors = [
                green,
                NSColor(srgbRed: 0.17, green: 0.78, blue: 0.66, alpha: 1).cgColor,
                NSColor(srgbRed: 0.30, green: 0.94, blue: 0.64, alpha: 1).cgColor,
                green,
            ]
        } else if warning {
            let amber = NSColor(srgbRed: 1.0, green: 0.64, blue: 0.20, alpha: 1).cgColor
            colors = [
                amber,
                NSColor(srgbRed: 1.0, green: 0.38, blue: 0.42, alpha: 1).cgColor,
                NSColor(srgbRed: 1.0, green: 0.78, blue: 0.26, alpha: 1).cgColor,
                NSColor(srgbRed: 0.98, green: 0.46, blue: 0.22, alpha: 1).cgColor,
                amber,
            ]
        } else {
            // Option A Aurora palette: #ff6b8b -> #ffa45b -> #7b8cff -> #5de4c7 -> #ff6b8b
            let pink = NSColor(srgbRed: 1.0, green: 0.42, blue: 0.55, alpha: 1).cgColor
            colors = [
                pink,
                NSColor(srgbRed: 1.0, green: 0.64, blue: 0.36, alpha: 1).cgColor,
                NSColor(srgbRed: 0.48, green: 0.55, blue: 1.0, alpha: 1).cgColor,
                NSColor(srgbRed: 0.36, green: 0.89, blue: 0.78, alpha: 1).cgColor,
                pink,
            ]
        }
        Motion.withoutAnimation {
            gradientLayer.colors = colors
            haloGradientLayer.colors = colors
        }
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
        haloGradientLayer.add(spin, forKey: Constants.rotationKey)
    }

    private func stopRotation() {
        gradientLayer.removeAnimation(forKey: Constants.rotationKey)
        haloGradientLayer.removeAnimation(forKey: Constants.rotationKey)
    }

    private func updateGeometry() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        Motion.withoutAnimation {
            rimContainer.frame = bounds
            haloBlurContainer.frame = bounds
            haloMaskedLayer.frame = bounds
            // Square larger than the pill diagonal so rotating the conic gradient never clips corners.
            let side = hypot(bounds.width, bounds.height)
            let gradientBounds = CGRect(x: 0, y: 0, width: side, height: side)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            for grad in [gradientLayer, haloGradientLayer] {
                grad.bounds = gradientBounds
                grad.position = center
            }
        }
        updatePaths()
    }

    private func updatePaths() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let pillRect = bounds.insetBy(dx: pillInset, dy: pillInset)
        guard pillRect.width > 0, pillRect.height > 0 else { return }
        let rimRect = pillRect.insetBy(dx: -0.5, dy: -0.5)
        let rimRadius = max(0, min(cornerRadius + 0.5, rimRect.height / 2))
        let rimPath = CGPath(roundedRect: rimRect, cornerWidth: rimRadius, cornerHeight: rimRadius, transform: nil)

        // Hollow ring centered just outside the pill edge so blur radiates outward without tinting the glass interior.
        let haloOutset = currentHaloStroke * 0.35
        let haloRect = pillRect.insetBy(dx: -haloOutset, dy: -haloOutset)
        let haloRadius = max(0, min(cornerRadius + haloOutset, haloRect.height / 2))
        let haloPath = CGPath(roundedRect: haloRect, cornerWidth: haloRadius, cornerHeight: haloRadius, transform: nil)
        Motion.withoutAnimation {
            rimMask.path = rimPath
            haloMask.path = haloPath
        }
    }
}

/// A view whose own sublayers move. It fades out itself, because a still picture of it would stop that movement.
@MainActor
class DictationFadingView: NSView {
    /// False from the start of the fade out, while `isHidden` changes only at its end.
    private(set) var isShown = true
    private var fadeGeneration: UInt64 = 0

    override func isAccessibilityElement() -> Bool { isShown && super.isAccessibilityElement() }

    func setShown(_ shown: Bool, fadeDuration: CFTimeInterval, timing: CAMediaTimingFunction = Motion.easeOut) {
        guard fadeDuration > 0, let layer else {
            fadeGeneration &+= 1
            isShown = shown
            layer?.removeMotion()
            alphaValue = shown ? 1 : 0
            isHidden = !shown
            return
        }
        guard shown != isShown else { return }
        fadeGeneration &+= 1
        let generation = fadeGeneration
        let onScreen = isHidden ? 0 : layer.presentation()?.opacity ?? layer.opacity
        isShown = shown
        isHidden = false
        Motion.withoutAnimation {
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.fadeGeneration == generation else { return }
                    self.isHidden = !shown
                }
            }
            alphaValue = shown ? 1 : 0
            layer.animate("opacity", from: onScreen, duration: fadeDuration, timing: timing)
        }
    }
}

/// Living, spring-interpolated vertical waveform bars that react to microphone input amplitude.
@MainActor
final class DictationWaveformView: DictationFadingView {
    static let barCount = 9
    static let minBarHeight: CGFloat = 4.0
    static let maxBarHeight: CGFloat = 24.0
    private static let barWidth: CGFloat = 3.5
    private static let barSpacing: CGFloat = 4.0
    static let clusterWidth: CGFloat = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barSpacing

    static let gatherDuration: CFTimeInterval = 0.16
    static let waveKey = "waveform.wave"

    enum Wave: Equatable {
        /// Goes from the left to the right.
        case transcribing
        /// Goes from the centre outwards.
        case polishing
    }

    enum Mode: Equatable {
        case level
        case wave(Wave)
        case still
        /// All bars are dots at `x`, which can be outside the view.
        case gathered(x: CGFloat)
    }

    var isWaving: Bool { bars.contains { $0.animation(forKey: Self.waveKey) != nil } }

    private(set) var mode = Mode.still
    private var bars: [CALayer] = []
    private var phase: Double = 0
    private var warning = false
    private(set) var level: Float = 0
    private(set) var barHeights: [CGFloat] = Array(repeating: minBarHeight, count: barCount)
    private(set) var usesSpringAnimation = false

    var doubleValue: Double { Double(level) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.clusterWidth, height: Self.maxBarHeight)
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

    override func isAccessibilityElement() -> Bool { mode == .level && super.isAccessibilityElement() }

    override func layout() {
        super.layout()
        positionBars(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBarColors()
    }

    /// Use `setLevel` for the level mode.
    func setMode(_ newMode: Mode, reducedMotion: Bool) {
        let modeChanged = mode != newMode
        if modeChanged { stopWave() }
        mode = newMode
        usesSpringAnimation = !reducedMotion
        if reducedMotion { bars.forEach { $0.removeAllAnimations() } }
        if modeChanged {
            if warning {
                warning = false
                applyBarColors(duration: reducedMotion ? 0 : Motion.quick)
            }
            barHeights = (0..<Self.barCount).map { index in
                switch newMode {
                case .level: barHeights[index]
                case .wave: Self.minBarHeight + 2
                case .still: Self.minBarHeight + 1 + 9 * Self.envelope(ofBar: index, falloff: 1)
                case .gathered: Self.barWidth
                }
            }
            positionBars(animated: !reducedMotion)
        }
        // The layers can lose the wave without a new mode, for example when the view moves to a new content view.
        if case .wave(let wave) = newMode, !reducedMotion, !isWaving { start(wave) }
    }

    private func start(_ wave: Wave) {
        let period: CFTimeInterval = wave == .transcribing ? 0.95 : 1.3
        for (index, bar) in bars.enumerated() {
            let delay = wave == .transcribing
                ? Double(index) * 0.08
                : abs(Double(index) - Double(Self.barCount - 1) / 2) * 0.12
            let swell = CABasicAnimation(keyPath: "bounds.size.height")
            swell.isAdditive = true
            swell.fromValue = 0
            swell.toValue = 13 * Self.envelope(ofBar: index, falloff: 0.45)
            swell.duration = period / 2
            swell.autoreverses = true
            swell.repeatCount = .infinity
            swell.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            swell.beginTime = bar.convertTime(CACurrentMediaTime(), from: nil) + delay
            bar.add(swell, forKey: Self.waveKey)
        }
    }

    /// Leaves each bar at its height on screen. Without this, the bar would drop to its model height when its wave goes.
    private func stopWave() {
        guard isWaving else { return }
        Motion.withoutAnimation {
            for bar in bars {
                let onScreen = bar.presentation() ?? bar
                let (height, x) = (onScreen.bounds.height, onScreen.position.x)
                bar.removeAllAnimations()
                bar.bounds.size.height = height
                bar.position.x = x
            }
        }
    }

    /// 1 at the centre bar, and `1 - falloff` at the outer bars.
    private static func envelope(ofBar index: Int, falloff: CGFloat) -> CGFloat {
        let center = CGFloat(barCount - 1) / 2
        let distance = abs(CGFloat(index) - center) / center
        return 1 - falloff * distance * distance
    }

    func setLevel(_ rawLevel: Float, warning: Bool, reducedMotion: Bool, advancePhase: Bool = true) {
        let clamped = DictationAuroraRimView.clampedLevel(rawLevel)
        let warningChanged = self.warning != warning
        stopWave()
        mode = .level
        self.level = clamped
        self.warning = warning
        self.usesSpringAnimation = !reducedMotion
        if reducedMotion {
            phase = 0
        } else if advancePhase {
            phase += 0.65
        }
        if warningChanged { applyBarColors() }
        barHeights = Self.barHeights(for: clamped, phase: reducedMotion ? 0 : phase,
                                     barCount: Self.barCount,
                                     minHeight: Self.minBarHeight,
                                     maxHeight: Self.maxBarHeight)
        if reducedMotion { bars.forEach { $0.removeAllAnimations() } }
        positionBars(animated: !reducedMotion)
    }

    /// Computes symmetric, organically varied bar heights for a normalized microphone level.
    static func barHeights(for rawLevel: Float, phase: Double, barCount: Int,
                           minHeight: CGFloat, maxHeight: CGFloat) -> [CGFloat] {
        guard barCount > 0 else { return [] }
        let boosted = CGFloat(DictationAuroraRimView.perceptualLevel(rawLevel))
        let center = Double(barCount - 1) / 2.0
        return (0..<barCount).map { index in
            let distance = center > 0 ? abs(Double(index) - center) / center : 0
            // Center bars are taller; outer bars taper gently like a speech envelope.
            let envelope = 1.0 - 0.45 * distance * distance
            let ripple = phase == 0 ? 1.0 : (0.72 + 0.28 * sin(phase + Double(index) * 0.95))
            let idleLift = CGFloat(0.6 * envelope)
            let active = (maxHeight - minHeight) * boosted * CGFloat(envelope * ripple)
            return min(maxHeight, max(minHeight, minHeight + idleLift + active))
        }
    }

    private func positionBars(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let count = bars.count
        let totalBarWidth = CGFloat(count) * Self.barWidth
        let maxFitSpacing = count > 1 ? max(2, (bounds.width - totalBarWidth) / CGFloat(count - 1)) : 0
        let spacing = min(Self.barSpacing, maxFitSpacing)
        let usedWidth = totalBarWidth + spacing * CGFloat(max(0, count - 1))
        let startX = (bounds.width - usedWidth) / 2

        // Bars that nobody sees go to their places at once.
        let moves = animated && !isHidden && window?.isVisible == true

        Motion.withoutAnimation {
            for (index, bar) in bars.enumerated() {
                let oldHeight = bar.bounds.height
                let oldX = bar.position.x
                let targetHeight = min(barHeights[index], bounds.height)
                var x = startX + CGFloat(index) * (Self.barWidth + spacing) + Self.barWidth / 2
                if case .gathered(let gatherX) = mode { x = gatherX }
                bar.position = CGPoint(x: x, y: bounds.midY)
                bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: targetHeight)
                guard moves, oldHeight > 0 else { continue }
                addMovement(to: bar, "bounds.size.height", offset: oldHeight - targetHeight)
                addMovement(to: bar, "position.x", offset: oldX - x)
            }
        }
    }

    /// Additive animations without a key add up, so a new target keeps the position and the speed that the bar has on
    /// screen.
    private func addMovement(to bar: CALayer, _ keyPath: String, offset: CGFloat) {
        guard abs(offset) > 0.2 else { return }
        let movement: CABasicAnimation
        if case .gathered = mode {
            movement = CABasicAnimation(keyPath: keyPath)
            movement.duration = Self.gatherDuration
            movement.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        } else {
            let spring = CASpringAnimation(keyPath: keyPath)
            spring.mass = 0.55
            spring.stiffness = 300
            spring.damping = 18
            spring.duration = spring.settlingDuration
            movement = spring
        }
        movement.isAdditive = true
        movement.fromValue = offset
        movement.toValue = 0
        // See `DictationPanel.playSpringPop` for why it has its own begin time.
        movement.beginTime = bar.convertTime(CACurrentMediaTime(), from: nil)
        movement.fillMode = .backwards
        bar.add(movement, forKey: nil)
    }

    private func applyBarColors(duration: CFTimeInterval = 0) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let palette: [NSColor] = warning
            ? [
                NSColor(srgbRed: 1.0, green: 0.72, blue: 0.24, alpha: 0.98),
                NSColor(srgbRed: 1.0, green: 0.48, blue: 0.26, alpha: 0.98),
            ]
            : (isDark
                ? [
                    NSColor(srgbRed: 0.75, green: 0.96, blue: 1.0, alpha: 0.98),
                    NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
                    NSColor(srgbRed: 0.80, green: 0.92, blue: 1.0, alpha: 0.98),
                ]
                : [
                    NSColor(srgbRed: 0.20, green: 0.48, blue: 0.96, alpha: 0.95),
                    NSColor(srgbRed: 0.45, green: 0.34, blue: 0.94, alpha: 0.95),
                    NSColor(srgbRed: 0.20, green: 0.48, blue: 0.96, alpha: 0.95),
                ])
        let maxIndex = max(1, bars.count - 1)
        Motion.animate(duration: duration) {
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
        }
    }
}

/// Soft pearlescent shimmer sweep across the pill while dictation is polishing.
@MainActor
final class DictationShimmerView: NSView {
    private static let sweepKey = "polishing.shimmer"
    private let shimmerLayer = CAGradientLayer()
    private var active = false
    private var reducedMotion = false
    private var lastSweepWidth: CGFloat = 0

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
        if active, !reducedMotion, !isShimmering || abs(bounds.width - lastSweepWidth) > 4 {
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
            lastSweepWidth = 0
            Motion.animate(duration: reducedMotion ? 0 : 0.14) { shimmerLayer.opacity = 0 }
            return
        }
        updateGeometry()
        if reducedMotion {
            shimmerLayer.removeAnimation(forKey: Self.sweepKey)
            lastSweepWidth = 0
            Motion.withoutAnimation { shimmerLayer.opacity = 0 }
        } else {
            Motion.animate(duration: 0.16) { shimmerLayer.opacity = 1 }
            if !isShimmering { restartSweep() }
        }
    }

    private func updateGeometry() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let bandWidth = max(bounds.width * 0.9, 72)
        Motion.withoutAnimation {
            shimmerLayer.frame = CGRect(x: -bandWidth, y: 0, width: bandWidth, height: bounds.height)
        }
    }

    private func restartSweep() {
        guard bounds.width > 0 else { return }
        lastSweepWidth = bounds.width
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
        Motion.withoutAnimation {
            shimmerLayer.colors = [
                NSColor.clear.cgColor,
                NSColor(srgbRed: 0.72, green: 0.88, blue: 1.0, alpha: edgeAlpha).cgColor,
                NSColor(srgbRed: 0.96, green: 0.94, blue: 1.0, alpha: coreAlpha).cgColor,
                NSColor(srgbRed: 0.86, green: 0.76, blue: 1.0, alpha: edgeAlpha).cgColor,
                NSColor.clear.cgColor,
            ]
        }
    }
}

/// Animated checkmark draw-in with a subtle green glow for `.pasted`.
@MainActor
final class DictationCheckmarkView: DictationFadingView {
    private static let drawKey = "pasted.stroke"
    private static let popKey = "pasted.pop"
    private let shapeLayer = CAShapeLayer()
    private var drawStart: CFTimeInterval = 0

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

    override func setShown(_ shown: Bool, fadeDuration: CFTimeInterval, timing: CAMediaTimingFunction = Motion.easeOut) {
        // A checkmark that still waits for its draw has nothing to fade out, and it would appear during the fade.
        let waits = !shown && CACurrentMediaTime() < drawStart
        super.setShown(shown, fadeDuration: waits ? 0 : fadeDuration, timing: timing)
    }

    func animateIn(reducedMotion: Bool, delay: CFTimeInterval = 0) {
        drawStart = reducedMotion ? 0 : CACurrentMediaTime() + delay
        updatePath()
        shapeLayer.removeAnimation(forKey: Self.drawKey)
        shapeLayer.removeAnimation(forKey: Self.popKey)
        shapeLayer.removeMotion()
        Motion.withoutAnimation { shapeLayer.strokeEnd = 1 }
        guard !reducedMotion else { return }
        let begin = shapeLayer.convertTime(CACurrentMediaTime(), from: nil) + delay
        // A round line cap can show a dot at stroke end 0, so the opacity hides the shape during the delay.
        if delay > 0 { shapeLayer.animate("opacity", from: 0, duration: 0.04, delay: delay) }

        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.duration = 0.26
        draw.timingFunction = Motion.easeOut
        draw.beginTime = begin
        draw.fillMode = .backwards
        shapeLayer.add(draw, forKey: Self.drawKey)

        let pop = CASpringAnimation(keyPath: "transform")
        pop.fromValue = shapeLayer.scaledAboutCenter(0.65, size: shapeLayer.bounds.size)
        pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        pop.mass = 0.65
        pop.stiffness = 380
        pop.damping = 17
        pop.duration = pop.settlingDuration
        pop.beginTime = begin
        pop.fillMode = .backwards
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
        Motion.withoutAnimation {
            shapeLayer.frame = bounds
            shapeLayer.path = path
        }
    }

    private func applyColor() {
        let color = NSColor.systemGreen.cgColor
        Motion.withoutAnimation {
            shapeLayer.strokeColor = color
            shapeLayer.shadowColor = color
        }
    }
}
