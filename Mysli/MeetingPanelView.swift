import Cocoa

/// Puts the pill at its edge of the window, and the body on the other side of it.
///
/// While the frame of the window animates, the body keeps the size that it has at the end, and the window only covers
/// or uncovers it. The drawer follows only from the size of the window, so a motion can turn around at any point. It is
/// one shape with the pill when the panel is solid. On glass it comes out of the pill like a drop, and a gap stays.
final class MeetingPanelView: NSView {
    /// The body as it was before a change, while it fades out.
    struct Picture {
        let layer: CALayer
        let arrangement: MeetingPanelBody.Arrangement
        /// From the right edge of the window and the inner edge of the pill.
        let origin: CGPoint
    }

    let body: MeetingPanelBody
    let auroraRim = MeetingAuroraRimView()
    private(set) var picture: Picture?
    /// The top of the pill on the screen during a motion that keeps it in place. Without it, a pill that also gets
    /// another height would jump, because only the bottom of the window moves then.
    var fixedPillTop: CGFloat? { didSet { needsLayout = true } }

    @MainActor
    private struct Glass {
        let container = NSGlassEffectContainerView()
        let drawer = makeGlass()
        let pill = makeGlass()

        init() {
            // In a real run on macOS 27.3, two pieces joined only while their gap was below half of the spacing. The
            // documentation does not say this. So the drawer is one piece with the pill at first, and lets go before
            // the gap has its full size.
            container.spacing = 14
            let holder = NSView()
            container.contentView = holder
            for glass in [drawer, pill] { holder.addSubview(glass) }
        }
    }

    /// On plain glass, text was hard to read over a busy desktop. This is not the tint of the glass, because AppKit
    /// joins only pieces that are similar.
    private static let fillOpacityOnGlass: CGFloat = 0.8

    private let pill: NSView
    private var pillBackground = NSView()
    /// Nil when the panel is one solid shape.
    private var glass: Glass?
    /// The drawer as it is on screen now. It clips the body and its picture.
    private let backdrop = NSView()
    private var drawerFrame = NSRect.zero
    private let fill = MeetingPanelFill(color: MeetingControlsPanel.Colors.drawer)
    private let pictureHolder = MeetingPanelPictureHolder()
    private let rimFade = CAGradientLayer()

    init(pill: NSView, body: MeetingPanelBody) {
        self.pill = pill
        self.body = body
        super.init(frame: body.place.frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        backdrop.wantsLayer = true
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true
        pictureHolder.wantsLayer = true
        for view in [fill, body, pictureHolder] { backdrop.addSubview(view) }
        addSubview(auroraRim)
        setReduceTransparency(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ content: MeetingPanelContent, at place: MeetingPanelPlace) {
        body.show(content, at: place)
        needsLayout = true
    }

    func setReduceTransparency(_ solid: Bool) {
        body.drawer.setReduceTransparency(solid)
        guard pill.superview == nil || solid != (glass == nil) else { return }
        // Notes that leave the window for a moment lose the keyboard.
        let focus = (window?.firstResponder as? NSView).flatMap { $0.isDescendant(of: backdrop) ? $0 : nil }
        // Always new glass: one that gets its content back fades it over the old one.
        glass?.drawer.contentView = nil
        glass?.pill.contentView = nil
        for view in [pill, backdrop, pillBackground, glass?.container] as [NSView?] { view?.removeFromSuperview() }
        let glass = solid ? nil : Glass()
        self.glass = glass
        let background = glass?.pill ?? Self.makeSolidPill()
        // The pill needs its room before the first layout.
        background.frame = NSRect(x: 0, y: 0, width: bounds.width, height: body.place.pillHeight)
        if let glass {
            glass.drawer.contentView = backdrop
            glass.pill.contentView = pill
            addSubview(glass.container, positioned: .below, relativeTo: auroraRim)
        } else {
            background.addSubview(pill)
            for view in [backdrop, background] { addSubview(view, positioned: .below, relativeTo: auroraRim) }
        }
        pillBackground = background
        layer?.cornerRadius = solid ? MeetingControlsPanel.Layout.cornerRadius : 0
        layer?.masksToBounds = solid
        shapePill()
        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            pill.topAnchor.constraint(equalTo: background.topAnchor),
            pill.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        if let focus { window?.makeFirstResponder(focus) }
        needsLayout = true
    }

    private static func makeSolidPill() -> NSView {
        MeetingPanelFill(color: MeetingControlsPanel.Colors.solid, radius: MeetingControlsPanel.Layout.cornerRadius)
    }

    private static func makeGlass() -> NSGlassEffectView {
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = MeetingControlsPanel.Layout.cornerRadius
        return glass
    }

    /// A new view that looks like the pill. It has its own glass, because a picture of glass is not see-through.
    func makePillCopy() -> NSView {
        let copy = NSView(frame: NSRect(origin: .zero, size: pillBackground.frame.size))
        copy.appearance = effectiveAppearance
        // As in this view, or the edge of the glass shows outside the rim.
        copy.wantsLayer = true
        copy.layer?.cornerRadius = MeetingControlsPanel.Layout.cornerRadius
        copy.layer?.cornerCurve = .continuous
        copy.clipsToBounds = true
        let picture = NSImageView()
        picture.image = pill.pictureNow().map { NSImage(cgImage: $0, size: pill.bounds.size) }
        let rim = MeetingAuroraRimView()
        rim.setMode(auroraRim.mode, reducedMotion: true)
        for view in [glass == nil ? Self.makeSolidPill() : Self.makeGlass(), picture, rim] {
            view.frame = copy.bounds
            copy.addSubview(view)
        }
        return copy
    }

    /// A solid pill with the body next to it has square corners. The mask of this view rounds the ones at the window's
    /// edge. A pill of glass never touches the body.
    var isPillJoined = false { didSet { shapePill() } }

    private func shapePill() {
        (pillBackground as? MeetingPanelFill)?.rounded = isPillJoined ? .none : .all
    }

    /// The top of the pill on the screen.
    var pillTop: CGFloat { (window?.frame.minY ?? 0) + pillBackground.frame.maxY }

    private var pillInnerEdge: CGFloat {
        body.place.drawerAbove ? pillBackground.frame.maxY : pillBackground.frame.minY
    }

    /// Puts a picture of the body over it. The body can then change at once.
    func takePicture() {
        removePicture()
        guard let layer = body.coveringPicture() else { return }
        pictureHolder.layer?.addSublayer(layer)
        picture = Picture(layer: layer, arrangement: body.arrangement,
                          origin: CGPoint(x: drawerFrame.minX + layer.frame.minX - bounds.width,
                                          y: drawerFrame.minY + layer.frame.minY - pillInnerEdge))
    }

    func removePicture() {
        picture?.layer.removeFromSuperlayer()
        picture = nil
    }

    override func layout() {
        let place = body.place
        let above = place.drawerAbove
        let size = place.frame.size
        var bottom = above ? 0 : bounds.height - place.pillHeight
        if let fixedPillTop, let window { bottom = fixedPillTop - window.frame.minY - place.pillHeight }
        glass?.container.frame = bounds
        glass?.container.contentView?.frame = bounds
        pillBackground.frame = NSRect(x: 0, y: bottom, width: bounds.width, height: place.pillHeight)

        let edge = pillInnerEdge
        let extent = above ? bounds.height - edge : edge
        let drop = MeetingPanelPlacement.drop(extent: extent, gap: place.gap)
        let height = max(0, extent - drop.start)
        drawerFrame = backingAlignedRect(NSRect(x: 0, y: above ? edge + drop.start : 0, width: bounds.width, height: height),
                                         options: .alignAllEdgesNearest)
        if let glass {
            glass.drawer.isHidden = body.content == .none && picture == nil && extent <= 0
            glass.drawer.frame = drawerFrame
            glass.drawer.cornerRadius = min(MeetingControlsPanel.Layout.cornerRadius, drawerFrame.height / 2)
        }
        backdrop.frame = glass?.drawer.bounds ?? drawerFrame
        backdrop.layer?.cornerRadius = glass?.drawer.cornerRadius ?? 0
        // Not in the part inside the pill, which would show through its glass.
        let fillHeight = min(drawerFrame.height, max(0, extent))
        fill.frame = NSRect(x: 0, y: above ? drawerFrame.height - fillHeight : 0, width: bounds.width, height: fillHeight)
        fill.alphaValue = glass == nil ? 1 : Self.fillOpacityOnGlass * drop.openness
        pictureHolder.frame = backdrop.bounds
        body.frame = NSRect(x: bounds.width - size.width - drawerFrame.minX,
                            y: (above ? bottom : bottom + place.pillHeight - size.height) - drawerFrame.minY,
                            width: size.width, height: size.height)
        if let picture {
            Motion.withoutAnimation {
                picture.layer.frame.origin = CGPoint(x: bounds.width + picture.origin.x - drawerFrame.minX,
                                                     y: edge + picture.origin.y - drawerFrame.minY)
            }
        }
        // The rim shows the status, and so does the pill.
        auroraRim.frame = glass == nil ? bounds : pillBackground.frame
        fadeRimLine(atTop: above, openness: drop.openness)
        super.layout()
    }

    /// While the drawer is joined with the pill on glass, the rim must not draw a line across the two.
    private func fadeRimLine(atTop: Bool, openness: CGFloat) {
        let opacity = max(0, 1 - 5 * openness, 5 * openness - 4)
        Motion.withoutAnimation {
            guard glass != nil, opacity < 1 else {
                auroraRim.layer?.mask = nil
                return
            }
            rimFade.frame = auroraRim.bounds
            rimFade.startPoint = CGPoint(x: 0.5, y: atTop ? 1 : 0)
            rimFade.endPoint = CGPoint(x: 0.5, y: atTop ? 0 : 1)
            rimFade.colors = [opacity, 1, 1].map { NSColor.white.withAlphaComponent($0).cgColor }
            let radius = MeetingControlsPanel.Layout.cornerRadius
            rimFade.locations = [0, NSNumber(value: Double(radius / auroraRim.bounds.height)), 1]
            auroraRim.layer?.mask = rimFade
        }
    }
}

/// Keeps the picture in front of the body. AppKit puts the layers of new subviews in front of layers without a view.
private final class MeetingPanelPictureHolder: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// What shows below the pill, or above it.
enum MeetingPanelContent: Equatable {
    case none, transcript, transcriptAndNotes, notesOnly

    var showsTranscript: Bool { self == .transcript || self == .transcriptAndNotes }
    var showsNotes: Bool { self == .transcriptAndNotes || self == .notesOnly }
}

/// The live transcript and the notes, with their grips. It also reaches behind the gap and the pill, where the panel
/// clips it. It draws no background, because the panel's fill lies behind the whole drawer.
final class MeetingPanelBody: NSView {
    /// Two bodies with the same arrangement show the same views in the same places.
    struct Arrangement: Equatable {
        let content: MeetingPanelContent
        let width: CGFloat
        /// Without the part behind the pill and the gap.
        let height: CGFloat

        init(_ content: MeetingPanelContent, _ place: MeetingPanelPlace) {
            self.content = content
            width = place.frame.width
            height = place.drawerHeight
        }
    }

    private static let gripHeight: CGFloat = 16
    private static let splitHeight: CGFloat = 10

    let drawer: MeetingTranscriptDrawer
    let notesGrip = MeetingDrawerGrip()
    let splitDivider = MeetingDrawerGrip()
    var notes: NSView? {
        didSet {
            guard notes !== oldValue else { return }
            oldValue?.removeFromSuperview()
            // Another window can take a view that leaves.
            oldValue?.isHidden = false
            showParts()
        }
    }
    var notesRatio: CGFloat = 0.5 { didSet { needsLayout = true } }
    private(set) var content = MeetingPanelContent.none
    private(set) var place = MeetingPanelPlace(
        frame: CGRect(x: 0, y: 0, width: MeetingControlsPanel.Layout.recordingWidth, height: MeetingControlsPanel.Layout.pillHeight),
        pillHeight: MeetingControlsPanel.Layout.pillHeight, gap: 0, pillTopRight: .zero, drawerAbove: false)

    var arrangement: Arrangement { Arrangement(content, place) }

    init(drawer: MeetingTranscriptDrawer) {
        self.drawer = drawer
        super.init(frame: place.frame)
        wantsLayer = true
        // A zero frame would break the constraints in it until it opens.
        drawer.frame = bounds
        for view in [drawer, notesGrip, splitDivider] { addSubview(view) }
        showParts()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ content: MeetingPanelContent, at place: MeetingPanelPlace) {
        let wasAbove = self.place.drawerAbove
        self.content = content
        self.place = place
        if content == .none {
            // The picture of a body that closes stays on its side of the pill.
            self.place.drawerAbove = wasAbove
        } else {
            drawer.setAbovePill(place.drawerAbove)
        }
        showParts()
    }

    private func showParts() {
        drawer.isHidden = !content.showsTranscript
        drawer.hidesGrip = content == .transcriptAndNotes
        // Notes join only when they show, so that nobody waits for a layout with another size.
        if let notes, notes.superview !== self, content.showsNotes { addSubview(notes, positioned: .below, relativeTo: notesGrip) }
        notes?.isHidden = !content.showsNotes
        notesGrip.isHidden = !content.showsNotes
        splitDivider.isHidden = content != .transcriptAndNotes
        needsLayout = true
    }

    /// From the pill outward: the transcript, the divider, the notes, and the grip.
    override func layout() {
        let height = max(0, bounds.height - place.pillHeight - place.gap)
        let notesHeight: CGFloat = switch content {
        case .notesOnly: height
        case .transcriptAndNotes: (height * notesRatio).rounded()
        case .none, .transcript: 0
        }
        let dividerHeight = content == .transcriptAndNotes ? Self.splitHeight : 0
        let gripHeight = min(Self.gripHeight, notesHeight)
        var offset = place.pillHeight + place.gap
        func put(_ view: NSView?, _ height: CGFloat) {
            view?.frame = NSRect(x: 0, y: place.drawerAbove ? offset : bounds.height - offset - height,
                                 width: bounds.width, height: height)
            offset += height
        }
        if content.showsTranscript { put(drawer, max(0, height - notesHeight - dividerHeight)) }
        if content == .transcriptAndNotes { put(splitDivider, dividerHeight) }
        if content.showsNotes {
            put(notes, notesHeight - gripHeight)
            put(notesGrip, gripHeight)
        }
        super.layout()
    }
}
