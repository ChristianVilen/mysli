import Cocoa

/// Puts the pill at its edge of the window, and the body on the other side of it.
///
/// While the frame of the window animates, the body keeps the size that it has at the end, and the window only covers
/// or uncovers it. The background always fills the part of the window outside the pill, so no frame of a motion is empty.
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

    private let pill: NSView
    private var pillBackground = NSView()
    /// Holds the body and its picture, so that both stay behind the pill.
    private let backdrop = NSView()
    private let pictureHolder = MeetingPanelPictureHolder()
    private let frostedBackground = NSVisualEffectView()
    private let solidBackground = MeetingPanelFill(color: MeetingControlsPanel.Colors.drawer)

    init(pill: NSView, body: MeetingPanelBody) {
        self.pill = pill
        self.body = body
        super.init(frame: body.place.frame)
        wantsLayer = true
        layer?.cornerRadius = MeetingControlsPanel.Layout.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        frostedBackground.material = .hudWindow
        frostedBackground.blendingMode = .behindWindow
        frostedBackground.state = .active
        backdrop.wantsLayer = true
        pictureHolder.wantsLayer = true
        for view in [frostedBackground, solidBackground, body, pictureHolder] { backdrop.addSubview(view) }
        for view in [backdrop, auroraRim] { addSubview(view) }
        setReduceTransparency(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ content: MeetingPanelContent, at place: MeetingPanelPlace) {
        body.show(content, at: place)
        needsLayout = true
    }

    func setReduceTransparency(_ solid: Bool) {
        frostedBackground.isHidden = solid
        solidBackground.isHidden = !solid
        body.drawer.setReduceTransparency(solid)
        guard pill.superview == nil || solid != (pillBackground is MeetingPanelFill) else { return }
        // Always a new glass: one that gets its content back fades it over the old one.
        (pillBackground as? NSGlassEffectView)?.contentView = nil
        pill.removeFromSuperview()
        pillBackground.removeFromSuperview()
        let background = Self.makePillBackground(solid: solid)
        // The pill needs its room before the first layout.
        background.frame = NSRect(x: 0, y: 0, width: bounds.width, height: body.place.pillHeight)
        if let glass = background as? NSGlassEffectView { glass.contentView = pill } else { background.addSubview(pill) }
        addSubview(background, positioned: .below, relativeTo: auroraRim)
        pillBackground = background
        shapePill()
        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            pill.topAnchor.constraint(equalTo: background.topAnchor),
            pill.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        needsLayout = true
    }

    private static func makePillBackground(solid: Bool) -> NSView {
        let radius = MeetingControlsPanel.Layout.cornerRadius
        if solid { return MeetingPanelFill(color: MeetingControlsPanel.Colors.solid, radius: radius) }
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = radius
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
        for view in [Self.makePillBackground(solid: pillBackground is MeetingPanelFill), picture, rim] {
            view.frame = copy.bounds
            copy.addSubview(view)
        }
        return copy
    }

    /// A pill with the body next to it has square corners. The mask of this view rounds the ones at the window's edge.
    var isPillJoined = false { didSet { shapePill() } }

    private func shapePill() {
        (pillBackground as? NSGlassEffectView)?.cornerRadius = isPillJoined ? 0 : MeetingControlsPanel.Layout.cornerRadius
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
                          origin: CGPoint(x: layer.frame.minX - bounds.width, y: layer.frame.minY - pillInnerEdge))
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
        pillBackground.frame = NSRect(x: 0, y: bottom, width: bounds.width, height: place.pillHeight)
        backdrop.frame = bounds
        pictureHolder.frame = bounds
        body.frame = NSRect(x: bounds.width - size.width, y: above ? bottom : bottom + place.pillHeight - size.height,
                            width: size.width, height: size.height)
        let edge = pillInnerEdge
        for view in [frostedBackground, solidBackground] {
            view.frame = NSRect(x: 0, y: above ? edge : 0, width: bounds.width, height: max(0, above ? bounds.height - edge : edge))
        }
        if let picture {
            Motion.withoutAnimation {
                picture.layer.frame.origin = CGPoint(x: bounds.width + picture.origin.x, y: edge + picture.origin.y)
            }
        }
        auroraRim.frame = bounds
        super.layout()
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

/// The live transcript and the notes, with their grips. It also reaches behind the pill, as the solid background of the
/// notes does, and it is transparent where the transcript is.
final class MeetingPanelBody: NSView {
    /// Two bodies with the same arrangement show the same views in the same places.
    struct Arrangement: Equatable {
        let content: MeetingPanelContent
        let width: CGFloat
        /// Without the part behind the pill.
        let height: CGFloat

        init(_ content: MeetingPanelContent, _ place: MeetingPanelPlace) {
            self.content = content
            width = place.frame.width
            height = place.frame.height - place.pillHeight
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
        pillHeight: MeetingControlsPanel.Layout.pillHeight, pillTopRight: .zero, drawerAbove: false)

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

    override func draw(_ dirtyRect: NSRect) {
        guard content.showsNotes else { return }
        let area = NSBezierPath(rect: bounds)
        if content.showsTranscript { area.appendRect(drawer.frame) }
        area.windingRule = .evenOdd
        MeetingControlsPanel.Colors.drawer.setFill()
        area.fill()
    }

    /// From the pill outward: the transcript, the divider, the notes, and the grip.
    override func layout() {
        let height = max(0, bounds.height - place.pillHeight)
        let notesHeight: CGFloat = switch content {
        case .notesOnly: height
        case .transcriptAndNotes: (height * notesRatio).rounded()
        case .none, .transcript: 0
        }
        let dividerHeight = content == .transcriptAndNotes ? Self.splitHeight : 0
        let gripHeight = min(Self.gripHeight, notesHeight)
        var offset = place.pillHeight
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
        // The background depends on the content and on the place of the drawer.
        needsDisplay = true
    }
}
