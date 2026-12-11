import Cocoa
import Observation
import QuartzCore
import SwiftUI

extension MysliTool {
    /// Restrained per-tool accent tint used on selected onboarding Liquid Glass cards and checkmarks.
    var onboardingTint: NSColor {
        switch self {
        case .screenshots: Self.srgb(0x0EA5E9) // sky
        case .clipboard: Self.srgb(0xD97706)   // amber
        case .windows: Self.srgb(0x6366F1)     // indigo
        case .keepAwake: Self.srgb(0x10B981)   // emerald
        case .meetings: Self.srgb(0xE11D48)    // rose
        case .dictation: Self.srgb(0x8B5CF6)   // violet
        }
    }

    private static func srgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
                green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1)
    }
}

/// Computes the 3×3 control points of the onboarding `MeshGradient` backdrop.
/// Corners stay pinned so the gradient never leaves gaps; interior and edge midpoints drift gently.
enum OnboardingMeshPoints {
    static let resting: [SIMD2<Float>] = [
        [0.0, 0.0], [0.5, 0.0], [1.0, 0.0],
        [0.0, 0.5], [0.5, 0.5], [1.0, 0.5],
        [0.0, 1.0], [0.5, 1.0], [1.0, 1.0]
    ]

    static func points(at time: TimeInterval, reducedMotion: Bool) -> [SIMD2<Float>] {
        guard !reducedMotion else { return resting }
        let t = Float(time)
        let topMidX = 0.5 + 0.14 * sin(t * 0.28)
        let leftMidY = 0.5 + 0.12 * cos(t * 0.24 + 0.6)
        let centerX = 0.5 + 0.16 * cos(t * 0.31 + 1.1)
        let centerY = 0.5 + 0.14 * sin(t * 0.27 + 0.4)
        let rightMidY = 0.5 + 0.12 * sin(t * 0.22 + 2.1)
        let bottomMidX = 0.5 + 0.14 * cos(t * 0.26 + 1.7)
        return [
            [0.0, 0.0], [topMidX, 0.0], [1.0, 0.0],
            [0.0, leftMidY], [centerX, centerY], [1.0, rightMidY],
            [0.0, 1.0], [bottomMidX, 1.0], [1.0, 1.0]
        ]
    }
}

@MainActor
@Observable
private final class OnboardingMeshState {
    var reduceMotion: Bool
    var isVisible: Bool

    var shouldAnimate: Bool { isVisible && !reduceMotion }

    init(reduceMotion: Bool, isVisible: Bool) {
        self.reduceMotion = reduceMotion
        self.isVisible = isVisible
    }
}

private struct OnboardingMeshSwiftUIView: View {
    let state: OnboardingMeshState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !state.shouldAnimate)) { context in
            let elapsed = state.reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            MeshGradient(
                width: 3,
                height: 3,
                points: OnboardingMeshPoints.points(at: elapsed, reducedMotion: state.reduceMotion),
                colors: palette,
                smoothsColors: true
            )
            .opacity(colorScheme == .dark ? 0.24 : 0.20)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .white, location: 0.0),
                        .init(color: .white.opacity(0.65), location: 0.55),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .ignoresSafeArea()
    }

    private var palette: [Color] {
        if colorScheme == .dark {
            return [
                Color(red: 0.24, green: 0.46, blue: 0.72), // soft sky
                Color(red: 0.48, green: 0.34, blue: 0.70), // soft violet
                Color(red: 0.68, green: 0.28, blue: 0.42), // soft rose
                Color(red: 0.22, green: 0.52, blue: 0.44), // soft emerald
                Color(red: 0.58, green: 0.42, blue: 0.28), // warm roast/amber
                Color(red: 0.34, green: 0.36, blue: 0.68), // soft indigo
                Color(red: 0.20, green: 0.24, blue: 0.32),
                Color(red: 0.26, green: 0.22, blue: 0.28),
                Color(red: 0.22, green: 0.24, blue: 0.30)
            ]
        } else {
            return [
                Color(red: 0.55, green: 0.80, blue: 0.98), // soft sky
                Color(red: 0.76, green: 0.68, blue: 0.98), // soft violet
                Color(red: 0.96, green: 0.68, blue: 0.76), // soft rose
                Color(red: 0.62, green: 0.88, blue: 0.78), // soft emerald
                Color(red: 0.96, green: 0.84, blue: 0.64), // warm cream/amber
                Color(red: 0.72, green: 0.76, blue: 0.98), // soft indigo
                Color(red: 0.92, green: 0.94, blue: 0.98),
                Color(red: 0.95, green: 0.92, blue: 0.94),
                Color(red: 0.92, green: 0.94, blue: 0.96)
            ]
        }
    }
}

/// Hosts the low-contrast `MeshGradient` behind onboarding without intercepting mouse events.
/// The SwiftUI hosting view mounts lazily once visible so off-screen construction stays instant.
@MainActor
final class OnboardingMeshBackdropView: NSView {
    private let state: OnboardingMeshState
    private var hosting: NSHostingView<OnboardingMeshSwiftUIView>?

    var isAnimating: Bool { state.shouldAnimate }

    init(reduceMotion: Bool = Motion.isReduced, isVisible: Bool = false) {
        self.state = OnboardingMeshState(reduceMotion: reduceMotion, isVisible: isVisible)
        super.init(frame: .zero)
        if isVisible { mountHostingIfNeeded() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(reduceMotion: Bool, isVisible: Bool) {
        state.reduceMotion = reduceMotion
        state.isVisible = isVisible
        if window?.isVisible == true { mountHostingIfNeeded() }
    }

    override func layout() {
        super.layout()
        if window?.isVisible == true { mountHostingIfNeeded() }
    }

    private func mountHostingIfNeeded() {
        guard hosting == nil else { return }
        let view = NSHostingView(rootView: OnboardingMeshSwiftUIView(state: state))
        view.sizingOptions = []
        SettingsLayout.fill(view, in: self)
        hosting = view
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Circular checkmark toggle with checkbox accessibility semantics and a spring pop on selection.
@MainActor
final class OnboardingCheckmarkButton: NSButton {
    private static let badgeSize: CGFloat = 22
    private let accent: NSColor
    private let circleLayer = CALayer()
    private let checkView = NSImageView()
    private var lastState: NSControl.StateValue = .off

    init(title: String, accent: NSColor, target: AnyObject?, action: Selector?) {
        self.accent = accent
        super.init(frame: NSRect(x: 0, y: 0, width: Self.badgeSize, height: Self.badgeSize))
        setButtonType(.switch)
        self.title = ""
        isBordered = false
        self.target = target
        self.action = action
        setAccessibilityLabel(title)
        wantsLayer = true
        circleLayer.cornerRadius = Self.badgeSize / 2
        circleLayer.frame = NSRect(x: 0, y: 0, width: Self.badgeSize, height: Self.badgeSize)
        layer?.addSublayer(circleLayer)

        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        checkView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?.withSymbolConfiguration(config)
        checkView.contentTintColor = .white
        checkView.wantsLayer = true
        checkView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(checkView)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.badgeSize),
            heightAnchor.constraint(equalToConstant: Self.badgeSize),
            checkView.centerXAnchor.constraint(equalTo: centerXAnchor),
            checkView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        renderBadge(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.badgeSize, height: Self.badgeSize) }

    /// Prevent the default checkbox bezel/glyph from drawing underneath the custom circular badge.
    override func draw(_ dirtyRect: NSRect) {}

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        circleLayer.frame = bounds
        circleLayer.cornerRadius = min(bounds.width, bounds.height) / 2
        CATransaction.commit()
    }

    func setChecked(_ checked: Bool, animated: Bool) {
        let next: NSControl.StateValue = checked ? .on : .off
        let changed = next != lastState
        state = next
        guard changed else { return }
        lastState = next
        renderBadge(animated: animated)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderBadge(animated: false)
    }

    private func renderBadge(animated: Bool) {
        let checked = state == .on
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if checked {
                circleLayer.backgroundColor = accent.cgColor
                circleLayer.borderWidth = 0
                circleLayer.borderColor = nil
            } else {
                circleLayer.backgroundColor = NSColor.clear.cgColor
                circleLayer.borderWidth = 1.5
                circleLayer.borderColor = NSColor.tertiaryLabelColor.cgColor
            }
            CATransaction.commit()
        }
        checkView.isHidden = !checked
        guard animated, !Motion.isReduced else {
            circleLayer.removeAnimation(forKey: "checkSpring")
            checkView.layer?.removeAnimation(forKey: "checkSpring")
            return
        }
        if checked {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = circleLayer.scaledAboutCenter(0.72, size: circleLayer.bounds.size)
            spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            spring.mass = 1.0
            spring.stiffness = 420
            spring.damping = 22
            spring.duration = spring.settlingDuration
            circleLayer.add(spring, forKey: "checkSpring")

            if let checkLayer = checkView.layer {
                let glyphSpring = CASpringAnimation(keyPath: "transform")
                glyphSpring.fromValue = checkLayer.scaledAboutCenter(0.45, size: checkView.fittingSize)
                glyphSpring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                glyphSpring.mass = 1.0
                glyphSpring.stiffness = 440
                glyphSpring.damping = 20
                glyphSpring.duration = glyphSpring.settlingDuration
                checkLayer.add(glyphSpring, forKey: "checkSpring")
                checkLayer.animate("opacity", from: 0, duration: Motion.quick)
            }
        }
    }
}

/// Liquid Glass card for a single onboarding tool with a restrained per-tool accent tint when selected.
@MainActor
final class OnboardingToolCard: NSView {
    let content = NSView()
    private let glass = NSGlassEffectView()
    private let accent: NSColor
    private var options = SettingsDisplayOptions.current
    private(set) var isSelected = false

    var glassTintColor: NSColor? { glass.tintColor }

    init(accent: NSColor, radius: CGFloat = 12) {
        self.accent = accent
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        glass.style = .regular
        glass.cornerRadius = radius
        SettingsLayout.fill(glass, in: self)
        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setSelected(_ selected: Bool) {
        guard selected != isSelected else { return }
        isSelected = selected
        applyAppearance()
    }

    func apply(_ options: SettingsDisplayOptions) {
        self.options = options
        applyAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        glass.isHidden = options.reduceTransparency
        let parent: NSView = options.reduceTransparency ? self : glass
        let inPlace = options.reduceTransparency ? content.superview === self : glass.contentView === content
        if !inPlace {
            glass.contentView = nil
            content.removeFromSuperview()
            if options.reduceTransparency { addSubview(content) } else { glass.contentView = content }
            content.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
                content.topAnchor.constraint(equalTo: parent.topAnchor),
                content.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
            ])
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            glass.tintColor = isSelected ? accent.withAlphaComponent(0.16) : nil
            if options.reduceTransparency {
                let base = NSColor.controlBackgroundColor
                layer?.backgroundColor = (isSelected ? base.blended(withFraction: 0.14, of: accent) ?? base : base).cgColor
            } else {
                layer?.backgroundColor = nil
            }
            if isSelected {
                layer?.borderWidth = options.increaseContrast ? 1.5 : 1.0
                layer?.borderColor = accent.withAlphaComponent(options.increaseContrast ? 0.85 : 0.42).cgColor
            } else {
                layer?.borderWidth = options.increaseContrast ? 1.5 : 0.5
                layer?.borderColor = (options.increaseContrast ? NSColor.labelColor : NSColor.labelColor.withAlphaComponent(0.12)).cgColor
            }
        }
    }
}

/// Compact green completion ring with a subtle stroke-draw and single-pass shimmer when all required permissions are granted.
@MainActor
final class OnboardingCompletionRing: NSView {
    private static let size: CGFloat = 22
    private let ringLayer = CAShapeLayer()
    private let fillLayer = CALayer()
    private let shimmerMask = CAShapeLayer()
    private let checkView = NSImageView()
    private var shimmerLayer: CAGradientLayer?
    private(set) var isComplete = false

    override init(frame: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("All required permissions allowed")

        let circleRect = NSRect(x: 1.5, y: 1.5, width: Self.size - 3, height: Self.size - 3)
        let circlePath = CGPath(ellipseIn: circleRect, transform: nil)

        fillLayer.frame = NSRect(x: 0, y: 0, width: Self.size, height: Self.size)
        fillLayer.cornerRadius = Self.size / 2
        layer?.addSublayer(fillLayer)

        ringLayer.path = circlePath
        ringLayer.fillColor = nil
        ringLayer.lineWidth = 1.75
        ringLayer.lineCap = .round
        ringLayer.strokeEnd = 1
        layer?.addSublayer(ringLayer)

        shimmerMask.path = CGPath(ellipseIn: NSRect(x: 0, y: 0, width: Self.size, height: Self.size), transform: nil)

        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
        checkView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?.withSymbolConfiguration(config)
        checkView.contentTintColor = .systemGreen
        checkView.wantsLayer = true
        checkView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(checkView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.size),
            heightAnchor.constraint(equalToConstant: Self.size),
            checkView.centerXAnchor.constraint(equalTo: centerXAnchor),
            checkView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.size, height: Self.size) }

    func setComplete(_ complete: Bool, animated: Bool) {
        guard complete != isComplete else { return }
        let becameComplete = complete && !isComplete
        isComplete = complete
        isHidden = !complete
        applyColors()
        guard complete else {
            clearAnimations()
            return
        }
        guard becameComplete, animated, !Motion.isReduced else {
            ringLayer.strokeEnd = 1
            clearAnimations()
            return
        }
        playCompletionAnimation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ringLayer.strokeColor = NSColor.systemGreen.cgColor
            fillLayer.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.14).cgColor
            CATransaction.commit()
        }
    }

    private func clearAnimations() {
        ringLayer.removeAllAnimations()
        checkView.layer?.removeAllAnimations()
        shimmerLayer?.removeFromSuperlayer()
        shimmerLayer = nil
    }

    private func playCompletionAnimation() {
        clearAnimations()
        ringLayer.strokeEnd = 1
        ringLayer.animate("strokeEnd", from: 0, duration: 0.36, timing: Motion.easeOut)

        if let checkLayer = checkView.layer {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = checkLayer.scaledAboutCenter(0.4, size: checkView.fittingSize)
            spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            spring.mass = 1.0
            spring.stiffness = 380
            spring.damping = 22
            spring.duration = spring.settlingDuration
            checkLayer.add(spring, forKey: "completionCheckSpring")
            checkLayer.animate("opacity", from: 0, duration: Motion.quick, delay: 0.08)
        }

        let shimmer = CAGradientLayer()
        shimmer.frame = NSRect(x: 0, y: 0, width: Self.size, height: Self.size)
        shimmer.colors = [
            NSColor.clear.cgColor,
            NSColor.white.withAlphaComponent(0.55).cgColor,
            NSColor.clear.cgColor
        ]
        shimmer.locations = [0, 0.5, 1]
        shimmer.startPoint = CGPoint(x: -0.6, y: 0.2)
        shimmer.endPoint = CGPoint(x: 0.2, y: 0.8)
        shimmer.mask = shimmerMask
        layer?.addSublayer(shimmer)
        shimmerLayer = shimmer

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak shimmer] in
            shimmer?.removeFromSuperlayer()
            if self?.shimmerLayer === shimmer { self?.shimmerLayer = nil }
        }
        let startAnim = CABasicAnimation(keyPath: "startPoint")
        startAnim.fromValue = CGPoint(x: -0.8, y: 0.2)
        startAnim.toValue = CGPoint(x: 1.0, y: 0.2)
        let endAnim = CABasicAnimation(keyPath: "endPoint")
        endAnim.fromValue = CGPoint(x: 0.0, y: 0.8)
        endAnim.toValue = CGPoint(x: 1.8, y: 0.8)
        let group = CAAnimationGroup()
        group.animations = [startAnim, endAnim]
        group.duration = 0.55
        group.beginTime = shimmer.convertTime(CACurrentMediaTime(), from: nil) + 0.14
        group.timingFunction = Motion.easeInOut
        group.isRemovedOnCompletion = false
        group.fillMode = .both
        shimmer.add(group, forKey: "completionShimmer")
        CATransaction.commit()
    }
}
