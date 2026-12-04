import Foundation

/// What the first meeting and the first dictation would download. A meeting needs the models for
/// its language. Dictation always uses the en-US Whisper model.
struct SpeechModelNeeds: Equatable {
    var meetingLocale: Locale?
    var dictation: Bool
}

enum SpeechModelState: Equatable {
    case checking, missing, downloading, ready
    case failed(String)
    /// No meeting transcriber supports the meeting language, so there is nothing to download.
    case unsupported(String)
}

/// Only a click starts a download, and a download goes on after the view that started it closes.
@MainActor
protocol SpeechModelDownloading: AnyObject {
    var state: SpeechModelState { get }
    /// Runs after each change of `state`.
    var onChange: (() -> Void)? { get set }
    /// Looks again at what `needs` lacks. Downloads nothing, and changes nothing while a download runs.
    func check(_ needs: SpeechModelNeeds)
    func download(_ needs: SpeechModelNeeds)
}

/// Downloads through the transcribers and the room labeller that meeting processing and dictation
/// use, so that each model goes through their `ModelInstall` to the folder that the first use reads.
@MainActor
final class SpeechModels: SpeechModelDownloading {
    private static let dictationLocale = Locale(identifier: "en-US")

    private(set) var state = SpeechModelState.checking {
        didSet { if state != oldValue { onChange?() } }
    }
    var onChange: (() -> Void)?
    private let meetingTranscribers: [any Transcribing]
    private let dictationTranscriber: any Transcribing
    private let roomLabeller: any RoomLabelling
    private var task: Task<Void, Never>?
    private var isDownloading = false
    private var latestNeeds: SpeechModelNeeds?

    /// `meetingTranscribers` in the order that `MeetingProcessor` tries them.
    init(meetingTranscribers: [any Transcribing], dictationTranscriber: any Transcribing, roomLabeller: any RoomLabelling) {
        self.meetingTranscribers = meetingTranscribers
        self.dictationTranscriber = dictationTranscriber
        self.roomLabeller = roomLabeller
    }

    func check(_ needs: SpeechModelNeeds) {
        latestNeeds = needs
        guard !isDownloading else { return }
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            let found = await status(of: needs)
            guard !Task.isCancelled else { return }
            state = found
        }
    }

    func download(_ needs: SpeechModelNeeds) {
        guard !isDownloading else { return }
        latestNeeds = needs
        task?.cancel()
        isDownloading = true
        state = .downloading
        Log.meeting.notice("Speech model download started")
        task = Task { [weak self] in
            guard let self else { return }
            let result: SpeechModelState
            do {
                if try await downloadMissing(needs) {
                    Log.meeting.notice("Speech model download finished")
                    result = .ready
                } else {
                    Log.meeting.notice("Speech model download stopped: no transcriber supports the meeting language")
                    result = Self.unsupported(needs)
                }
            } catch {
                Log.meeting.error("Speech model download failed: \(error.localizedDescription)")
                result = .failed(error.localizedDescription)
            }
            isDownloading = false
            state = result
            if let latestNeeds, latestNeeds != needs { check(latestNeeds) }
        }
    }

    private static func unsupported(_ needs: SpeechModelNeeds) -> SpeechModelState {
        let tag = needs.meetingLocale?.identifier(.bcp47) ?? ""
        let language = Locale(identifier: "en").localizedString(forIdentifier: tag) ?? tag
        return .unsupported("Speech recognition does not support \(language) on this Mac.")
    }

    /// Downloads nothing. A meeting uses the first transcriber that supports its language.
    private func status(of needs: SpeechModelNeeds) async -> SpeechModelState {
        if let locale = needs.meetingLocale {
            var firstNeedsDownload: Bool?
            for transcriber in meetingTranscribers {
                firstNeedsDownload = try? await transcriber.needsDownload(for: locale)
                if firstNeedsDownload != nil { break }
            }
            guard let firstNeedsDownload else { return Self.unsupported(needs) }
            if firstNeedsDownload || roomLabeller.needsDownload { return .missing }
        }
        if needs.dictation, (try? await dictationTranscriber.needsDownload(for: Self.dictationLocale)) == true { return .missing }
        return .ready
    }

    /// False when no meeting transcriber supports the meeting language.
    private func downloadMissing(_ needs: SpeechModelNeeds) async throws -> Bool {
        if let locale = needs.meetingLocale {
            guard try await downloadMeetingTranscriber(for: locale) else { return false }
            if roomLabeller.needsDownload { try await roomLabeller.download(onStart: {}) }
        }
        if needs.dictation, (try? await dictationTranscriber.needsDownload(for: Self.dictationLocale)) == true {
            try await dictationTranscriber.download(for: Self.dictationLocale, onStart: {})
        }
        return true
    }

    /// Keep in step with `MeetingProcessor.startTranscriber`: a transcriber that does not support the
    /// language, or whose download fails, gives way to the next one. False when none supports the language.
    private func downloadMeetingTranscriber(for locale: Locale) async throws -> Bool {
        var failure: (any Error)?
        for transcriber in meetingTranscribers {
            guard let needsDownload = try? await transcriber.needsDownload(for: locale) else { continue }
            guard needsDownload else { return true }
            do {
                try await transcriber.download(for: locale, onStart: {})
                return true
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return false
    }
}

/// For previews, the isolated UI-test app, and tests. It never downloads anything.
@MainActor
final class FixedSpeechModels: SpeechModelDownloading {
    var state: SpeechModelState { didSet { onChange?() } }
    var onChange: (() -> Void)?

    init(state: SpeechModelState = .missing) { self.state = state }

    func check(_ needs: SpeechModelNeeds) {}
    func download(_ needs: SpeechModelNeeds) { state = .downloading }
}
