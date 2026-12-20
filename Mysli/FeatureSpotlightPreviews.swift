#if DEBUG
import AppKit
import SwiftUI

#Preview("Spotlight · Teams Speaker Names", traits: .fixedLayout(width: 960, height: 660)) {
    FeatureSpotlightPreviews.overHome(.teamsSpeakerNames)
}

#Preview("Spotlight · Knowledge Bases", traits: .fixedLayout(width: 960, height: 660)) {
    FeatureSpotlightPreviews.overHome(.knowledgeBases)
}

#Preview("Spotlight · Apple On-Device", traits: .fixedLayout(width: 960, height: 660)) {
    FeatureSpotlightPreviews.overHome(.appleOnDeviceSummaries)
}

#Preview("Spotlight · Ask Across Meetings", traits: .fixedLayout(width: 960, height: 660)) {
    FeatureSpotlightPreviews.overHome(.askAcrossMeetings)
}

#Preview("Spotlight · Final Reminder (Dismiss)", traits: .fixedLayout(width: 960, height: 660)) {
    FeatureSpotlightPreviews.overHome(.teamsSpeakerNames, canRemindLater: false)
}

#Preview("Spotlight · Settings Minimum Size (640×420)", traits: .fixedLayout(width: 640, height: 420)) {
    FeatureSpotlightPreviews.overSettings(.teamsSpeakerNames, size: NSSize(width: 640, height: 420))
}

@MainActor
enum FeatureSpotlightPreviews {
    static func overHome(_ id: FeatureSpotlightID,
                         canRemindLater: Bool = true,
                         size: NSSize = NSSize(width: 960, height: 660)) -> NSViewController {
        let fixture = PreviewHomeFixture.make()
        let services = MeetingViewerServices(
            meetingsFolder: { URL(fileURLWithPath: "/tmp/mysli-preview-meetings", isDirectory: true) },
            recordingMeeting: { nil },
            hasJob: { _ in false },
            wordsToCheck: { _ in 0 },
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in false },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: { _ in false },
            retry: { _ in },
            notesView: { _ in nil },
            leftNotes: { _ in },
            openURL: { _ in },
            showInFinder: { _ in },
            copy: { _ in }
        )
        let controller = WorkspaceWindowController(
            services: services,
            now: { fixture.now },
            activation: OrdinaryWindowActivation(setPolicy: { _ in }, activateApp: {}, nextTurn: { $0() }),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        controller.window?.setContentSize(size)
        let host = controller.makePreview(tab: .home)
        controller.renderHome(HomeSnapshot(
            now: fixture.now,
            calendar: fixture.calendar,
            meetingsEnabled: true,
            liveRecording: nil,
            calendarAccess: .full,
            upcomingMeetings: [
                HomeUpcomingMeeting(occurrence: fixture.occurrences[0], isAutoRecordEnabled: false, hasPrepNotes: true),
                HomeUpcomingMeeting(occurrence: fixture.occurrences[1], isAutoRecordEnabled: true, hasPrepNotes: false)
            ],
            recentMeetings: Array(fixture.recentMeetings.prefix(2)),
            attentionItems: [],
            lastDictationText: nil
        ))

        if let spotlight = FeatureSpotlight.spotlight(for: id) {
            controller.presentSpotlight(
                spotlight,
                canRemindLater: canRemindLater,
                onPrimaryAction: {},
                onRemindOrDismiss: {},
                onDismissPermanently: {}
            )
        }
        return host
    }

    static func overSettings(_ id: FeatureSpotlightID,
                             canRemindLater: Bool = true,
                             size: NSSize = NSSize(width: 640, height: 420)) -> NSViewController {
        let defaults = PreviewDefaults()
        let settings = Settings(defaults: defaults.values, loginItem: PreviewLoginItem())
        let controller = SettingsPreviews.controller(settings: settings, tools: SettingsPreviews.tools(for: settings))
        controller.window?.setContentSize(size)
        let host = controller.makePreview(retaining: defaults, page: .general)
        if let spotlight = FeatureSpotlight.spotlight(for: id) {
            controller.presentSpotlight(
                spotlight,
                canRemindLater: canRemindLater,
                onPrimaryAction: {},
                onRemindOrDismiss: {},
                onDismissPermanently: {}
            )
        }
        return host
    }
}
#endif
