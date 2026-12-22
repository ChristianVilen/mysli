import Cocoa

/// One draft on its way to Apple Mail.
@MainActor
final class AppleMailShare: NSObject, NSSharingServiceDelegate {
    /// `NSSharingService` does not retain its delegate, so a share stays here until Mail reports its end.
    private static var active: Set<AppleMailShare> = []

    /// Holds the bundle identifier, so that Mysli and Mysli RC never delete the files of each other.
    private static let attachments = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(Bundle.main.bundleIdentifier ?? Bundle.main.appName).problem-reports", isDirectory: true)

    private let service: NSSharingService
    private let onLateFailure: @MainActor () -> Void
    private var hasReturned = false
    private var failedBeforeReturn = false

    private init(service: NSSharingService, onLateFailure: @escaping @MainActor () -> Void) {
        self.service = service
        self.onLateFailure = onLateFailure
    }

    static func compose(_ draft: AppleMailDraft, onLateFailure: @escaping @MainActor () -> Void) -> Bool {
        guard let service = NSSharingService(named: .composeEmail),
              let attachment = try? writeAttachment(of: draft) else { return false }
        service.recipients = [draft.recipient]
        service.subject = draft.subject
        let items: [Any] = [draft.body, attachment]
        guard service.canPerform(withItems: items) else {
            try? FileManager.default.removeItem(at: attachments)
            return false
        }
        return AppleMailShare(service: service, onLateFailure: onLateFailure).perform(with: items)
    }

    /// Mail can still read an attachment after the share ends, so each file stays until the next email.
    private static func writeAttachment(of draft: AppleMailDraft) throws -> URL {
        try? FileManager.default.removeItem(at: attachments)
        let folder = attachments.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(draft.attachmentFilename)
        try Data(draft.attachmentText.utf8).write(to: file, options: .atomic)
        return file
    }

    private func perform(with items: [Any]) -> Bool {
        Self.active.insert(self)
        service.delegate = self
        service.perform(withItems: items)
        hasReturned = true
        return !failedBeforeReturn
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        Self.active.remove(self)
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        Self.active.remove(self)
        if (error as? CocoaError)?.code == .userCancelled { return }
        if hasReturned {
            onLateFailure()
        } else {
            failedBeforeReturn = true
        }
    }
}
