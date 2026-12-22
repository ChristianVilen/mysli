import Cocoa

struct AppleMailDraft: Equatable, Sendable {
    let recipient: String
    let subject: String
    let body: String
    let attachmentFilename: String
    let attachmentText: String
}

enum ProblemReportEmailOutcome: Equatable, Sendable {
    case openedAppleMail
    case openedMailtoWithClipboard
    case copiedFallback(address: String)

    var logPath: String {
        switch self {
        case .openedAppleMail: "appleMail"
        case .openedMailtoWithClipboard: "mailto"
        case .copiedFallback: "fallbackCopy"
        }
    }
}

@MainActor
struct ProblemReportMailer {
    /// Returns false when Mail cannot take the draft. After a true result, the closure runs if Mail fails later.
    typealias AppleMailComposer = @MainActor (AppleMailDraft, _ onLateFailure: @escaping @MainActor () -> Void) -> Bool

    nonisolated static let appleMailBundleID = "com.apple.mail"
    nonisolated static let maxMailtoURLLength = 1_800
    nonisolated static let attachmentFilename = "mysli-problem-report.txt"
    private nonisolated static let pasteInstruction = "The full report (including logs) has been copied to your clipboard. Please paste it below."
    private nonisolated static let attachedNote = "The full report (including logs) is attached."
    // RFC 3986 unreserved characters only so +, &, ?, #, =, line breaks, and non-ASCII text
    // round-trip cleanly across native and webmail clients.
    private nonisolated static let queryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    let defaultMailAppBundleID: @MainActor () -> String?
    let composeAppleMail: AppleMailComposer
    let openURL: (URL) -> Bool
    let copyToClipboard: (String) -> Void

    init(defaultMailAppBundleID: @escaping @MainActor () -> String? = ProblemReportMailer.systemDefaultMailAppBundleID,
         composeAppleMail: @escaping AppleMailComposer = AppleMailShare.compose,
         openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         copyToClipboard: @escaping (String) -> Void = { LogWindowController.copyToPasteboard($0) }) {
        self.defaultMailAppBundleID = defaultMailAppBundleID
        self.composeAppleMail = composeAppleMail
        self.openURL = openURL
        self.copyToClipboard = copyToClipboard
    }

    /// `onLateFailure` runs when Apple Mail fails after this returned `.openedAppleMail`. The report is then
    /// on the clipboard.
    func email(_ report: ProblemReport,
               onLateFailure: @escaping @MainActor (ProblemReportEmailOutcome) -> Void) -> ProblemReportEmailOutcome {
        let recipient = ProblemReport.supportAddress
        guard let bundleID = defaultMailAppBundleID() else {
            copyToClipboard(report.fullText)
            return .copiedFallback(address: recipient)
        }
        if bundleID.caseInsensitiveCompare(Self.appleMailBundleID) == .orderedSame {
            let draft = AppleMailDraft(
                recipient: recipient,
                subject: report.subject,
                body: Self.appleMailBody(for: report),
                attachmentFilename: Self.attachmentFilename,
                attachmentText: report.fullText
            )
            let isComposing = composeAppleMail(draft) { [copyToClipboard] in
                copyToClipboard(report.fullText)
                onLateFailure(.copiedFallback(address: recipient))
            }
            if isComposing { return .openedAppleMail }
        }
        copyToClipboard(report.fullText)
        if let url = Self.mailtoURL(for: report), openURL(url) {
            return .openedMailtoWithClipboard
        }
        return .copiedFallback(address: recipient)
    }

    nonisolated static func appleMailBody(for report: ProblemReport) -> String {
        joined([report.trimmedAnswer, report.summaryText, attachedNote])
    }

    /// Shortens the end of the text to fit. The answer comes first, so the summary goes before the answer does.
    nonisolated static func mailtoURL(for report: ProblemReport) -> URL? {
        func url(_ text: String) -> URL? {
            let body = joined([text, pasteInstruction])
            return URL(string: "mailto:\(ProblemReport.supportAddress)?subject=\(encodeQueryValue(report.subject))&body=\(encodeQueryValue(body))")
        }
        func fits(_ url: URL?) -> Bool { url.map { $0.absoluteString.count <= maxMailtoURLLength } ?? false }

        let text = joined([report.trimmedAnswer, report.summaryText])
        let full = url(text)
        if fits(full) { return full }

        let characters = Array(text)
        func shortened(to count: Int) -> URL? { url(String(characters.prefix(count)) + "…") }
        var low = 0
        var high = characters.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(shortened(to: middle)) { low = middle } else { high = middle - 1 }
        }
        return shortened(to: low)
    }

    private nonisolated static func joined(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private nonisolated static func encodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? ""
    }

    static func systemDefaultMailAppBundleID() -> String? {
        guard let mailto = URL(string: "mailto:"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: mailto) else {
            return nil
        }
        return Bundle(url: appURL)?.bundleIdentifier
    }
}
