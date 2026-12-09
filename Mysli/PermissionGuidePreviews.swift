#if DEBUG
import AppKit
import SwiftUI

#Preview("Permission guide · Drag into list", traits: .fixedLayout(width: 440, height: 698)) {
    PermissionGuidePreviews.guide(selected: .accessibility, snapshot: PermissionGuidePreviews.oneAllowed)
}

#Preview("Permission guide · Switch on", traits: .fixedLayout(width: 440, height: 473)) {
    PermissionGuidePreviews.guide(selected: .microphone, tools: [.meetings], snapshot: PermissionGuidePreviews.microphoneRefused)
}

#Preview("Permission guide · All allowed", traits: .fixedLayout(width: 440, height: 698)) {
    PermissionGuidePreviews.guide(selected: .accessibility, snapshot: PermissionGuidePreviews.allAllowed)
}

@MainActor
enum PermissionGuidePreviews {
    private static let margin: CGFloat = 40
    /// Accessibility, Screen Recording, Microphone, and Input Monitoring.
    private static let dragTools: Set<MysliTool> = [.screenshots, .windows, .dictation]

    static let oneAllowed = PermissionSnapshot(accessibility: false, screenRecording: true, microphone: .notDetermined,
                                               calendar: .notDetermined, notifications: .notDetermined,
                                               inputMonitoring: false)
    static let microphoneRefused = PermissionSnapshot(accessibility: false, screenRecording: true, microphone: .denied,
                                                      calendar: .notDetermined, notifications: .notDetermined)
    static let allAllowed = PermissionSnapshot(accessibility: true, screenRecording: true, microphone: .granted,
                                               calendar: .notDetermined, notifications: .notDetermined,
                                               inputMonitoring: true)

    /// The guide at its real width, centred on a striped backdrop so that the glass shows.
    static func guide(selected: MysliPermission, tools: Set<MysliTool> = dragTools,
                      snapshot: PermissionSnapshot) -> NSViewController {
        var guide = PermissionGuide()
        guide.paneOpened(for: selected, required: RequiredPermissions(tools: tools, calendarReminders: false))
        let view = PermissionGuideView(actions: .inert, onClose: {})
        view.show(guide)
        view.render(snapshot)
        let backdrop = PermissionGuideBackdrop()
        view.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(view)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: backdrop.centerXAnchor),
            view.centerYAnchor.constraint(equalTo: backdrop.centerYAnchor)
        ])
        let size = view.measuredSize()
        return AppKitPreview.host(backdrop, size: NSSize(width: size.width + 2 * margin, height: size.height + 2 * margin))
    }
}

private final class PermissionGuideBackdrop: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSGradient(colors: [.systemTeal, .systemIndigo, .systemPink])?.draw(in: bounds, angle: -35)
        NSColor.white.withAlphaComponent(0.25).setFill()
        var x = bounds.minX - bounds.height
        while x < bounds.maxX {
            let stripe = NSBezierPath()
            stripe.move(to: NSPoint(x: x, y: bounds.minY))
            stripe.line(to: NSPoint(x: x + 14, y: bounds.minY))
            stripe.line(to: NSPoint(x: x + 14 + bounds.height, y: bounds.maxY))
            stripe.line(to: NSPoint(x: x + bounds.height, y: bounds.maxY))
            stripe.fill()
            x += 36
        }
    }
}
#endif
