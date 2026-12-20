import Foundation

enum MeetingViewerPane: Equatable {
    case transcript
    case notes
}

/// What the viewer reads from a meeting folder. The stage comes from the files at each read.
struct MeetingViewerFiles: Equatable {
    enum Document<Page: Equatable>: Equatable {
        case page(Page, markdown: String)
        case missing
        case unreadable(String)

        var markdown: String? {
            guard case .page(_, let markdown) = self else { return nil }
            return markdown
        }
    }

    var folderExists: Bool
    var stage: MeetingStage?
    var title: String
    var summary: Document<SummaryPage>
    var transcript: Document<TranscriptPage>
    /// `error.md`, read only while the stage is failed. Missing at any other stage.
    var failure: Document<FailureReason>
    var needsUpdateNotes: Bool
    var actionItemOverrides: [String: Bool] = [:]

    @concurrent
    static func read(_ meeting: MeetingFolder, knownWords: KnownWordsList) async -> MeetingViewerFiles {
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: meeting.url.path, isDirectory: &isFolder) && isFolder.boolValue
        let stage = meeting.stage()
        var failure = Document<FailureReason>.missing
        if case .failed = stage { failure = document(.failure, of: meeting, parse: FailureReason.init(markdown:)) }
        return MeetingViewerFiles(folderExists: exists, stage: stage, title: meeting.title,
                                  summary: document(.summary, of: meeting, parse: SummaryPage.init(markdown:)),
                                  transcript: document(.transcript, of: meeting, parse: TranscriptPage.init(markdown:)),
                                  failure: failure,
                                  needsUpdateNotes: meeting.needsUpdateNotes(knownWords: knownWords),
                                  actionItemOverrides: MeetingActionItemStateStore.readOverrides(for: meeting))
    }

    private static func document<Page>(_ document: MeetingDocument, of meeting: MeetingFolder,
                                       parse: (String) -> Page) -> Document<Page> {
        do {
            let markdown = try meeting.read(document)
            return .page(parse(markdown), markdown: markdown)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }
}
