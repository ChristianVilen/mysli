import AppKit

/// What the meeting viewer and Ask tab can do, as closures, so they hold no recorder, job queue,
/// or word review, and a preview or test can pass inert ones.
@MainActor
struct MeetingViewerServices {
    /// The current meetings folder from Settings, read at each list.
    var meetingsFolder: () -> URL
    var recordingMeeting: () -> MeetingFolder?
    /// A job for the meeting waits in the queue or runs.
    var hasJob: (MeetingFolder) -> Bool
    /// What the last job of the meeting does, or why it failed.
    var jobStatus: (MeetingFolder) -> MeetingJobStatus?
    /// False while Meetings is turned off in Settings.
    var canRecord: () -> Bool
    var startRecording: () -> Void
    var showMeetingControls: () -> Void
    var wordsToCheck: (MeetingFolder) -> Int
    /// Read at each read of a meeting, never kept.
    var knownWords: () -> KnownWordsList
    var checkWords: (MeetingFolder) -> Void
    var canUpdateSummary: (MeetingFolder) -> Bool
    /// Nil style uses the current default style from Settings.
    var updateSummary: (MeetingFolder, SummaryStyle?) -> Void
    var updateNotes: (MeetingFolder) -> Void
    var canRetry: (MeetingFolder) -> Bool
    var retry: (MeetingFolder) -> Void
    var canMoveToTrash: (MeetingFolder) -> Bool
    /// Checks the meeting again, because it can change while the user answers the question.
    var moveToTrash: (MeetingFolder) throws(MeetingTrashError) -> Void
    /// Nil while the notes of the meeting are in the floating panel.
    var notesView: (MeetingFolder) throws -> MeetingTypedNotesView?
    /// The viewer no longer shows the meeting, so its notes can be released.
    var leftNotes: (MeetingFolder) -> Void
    var openURL: (URL) -> Void
    var showInFinder: (URL) -> Void
    var copy: (String) -> Void
    var actionItemsEnabled: () -> Bool
    /// Resolves the summary engines in effect for Ask and Knowledge Base filing.
    var summaryEngines: @MainActor () async -> [SummaryEngine]
    var summaryTool: () -> SummaryTool
    /// Enabled knowledge bases opted into Ask.
    var askKnowledgeBases: () -> [KnowledgeBaseProfile]
    var enabledKnowledgeBases: () -> [KnowledgeBaseProfile]
    var defaultKnowledgeBase: () -> KnowledgeBaseProfile?
    var addKnownWord: (KnownWordAddition) throws -> Void
    var asker: any MeetingAsking
    var knowledgeBaseFiler: any KnowledgeBaseFiling
    var knowledgeBaseStore: @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore

    init(meetingsFolder: @escaping () -> URL,
         recordingMeeting: @escaping () -> MeetingFolder?,
         hasJob: @escaping (MeetingFolder) -> Bool,
         wordsToCheck: @escaping (MeetingFolder) -> Int,
         knownWords: @escaping () -> KnownWordsList,
         checkWords: @escaping (MeetingFolder) -> Void,
         canUpdateSummary: @escaping (MeetingFolder) -> Bool,
         updateSummary: @escaping (MeetingFolder, SummaryStyle?) -> Void,
         updateNotes: @escaping (MeetingFolder) -> Void,
         canRetry: @escaping (MeetingFolder) -> Bool,
         retry: @escaping (MeetingFolder) -> Void,
         notesView: @escaping (MeetingFolder) throws -> MeetingTypedNotesView?,
         leftNotes: @escaping (MeetingFolder) -> Void,
         canMoveToTrash: @escaping (MeetingFolder) -> Bool = { _ in false },
         moveToTrash: @escaping (MeetingFolder) throws(MeetingTrashError) -> Void = { _ in },
         jobStatus: @escaping (MeetingFolder) -> MeetingJobStatus? = { _ in nil },
         canRecord: @escaping () -> Bool = { true },
         startRecording: @escaping () -> Void = {},
         showMeetingControls: @escaping () -> Void = {},
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
         showInFinder: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
         copy: @escaping (String) -> Void = {
             NSPasteboard.general.clearContents()
             NSPasteboard.general.setString($0, forType: .string)
         },
         actionItemsEnabled: @escaping () -> Bool = { false },
         summaryEngines: @escaping @MainActor () async -> [SummaryEngine] = { [] },
         summaryTool: @escaping () -> SummaryTool = { .automatic },
         askKnowledgeBases: @escaping () -> [KnowledgeBaseProfile] = { [] },
         enabledKnowledgeBases: @escaping () -> [KnowledgeBaseProfile] = { [] },
         defaultKnowledgeBase: @escaping () -> KnowledgeBaseProfile? = { nil },
         addKnownWord: @escaping (KnownWordAddition) throws -> Void = { _ in },
         asker: any MeetingAsking = InertMeetingAsker(),
         knowledgeBaseFiler: any KnowledgeBaseFiling = InertKnowledgeBaseFiler(),
         knowledgeBaseStore: @escaping @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore = { KnowledgeBaseStoreFactory.makeStore(for: $0) }) {
        self.meetingsFolder = meetingsFolder
        self.recordingMeeting = recordingMeeting
        self.hasJob = hasJob
        self.wordsToCheck = wordsToCheck
        self.knownWords = knownWords
        self.checkWords = checkWords
        self.canUpdateSummary = canUpdateSummary
        self.updateSummary = updateSummary
        self.updateNotes = updateNotes
        self.canRetry = canRetry
        self.retry = retry
        self.canMoveToTrash = canMoveToTrash
        self.moveToTrash = moveToTrash
        self.notesView = notesView
        self.leftNotes = leftNotes
        self.jobStatus = jobStatus
        self.canRecord = canRecord
        self.startRecording = startRecording
        self.showMeetingControls = showMeetingControls
        self.openURL = openURL
        self.showInFinder = showInFinder
        self.copy = copy
        self.actionItemsEnabled = actionItemsEnabled
        self.summaryEngines = summaryEngines
        self.summaryTool = summaryTool
        self.askKnowledgeBases = askKnowledgeBases
        self.enabledKnowledgeBases = enabledKnowledgeBases
        self.defaultKnowledgeBase = defaultKnowledgeBase
        self.addKnownWord = addKnownWord
        self.asker = asker
        self.knowledgeBaseFiler = knowledgeBaseFiler
        self.knowledgeBaseStore = knowledgeBaseStore
    }
}
