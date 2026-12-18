import Foundation

/// What the tools that are on use. A meeting needs the models for its language. Dictation uses the
/// multilingual Whisper model (probed with `MeetingLanguage.default`).
struct SpeechModelNeeds: Equatable {
    var meetingLanguage: MeetingLanguage?
    var dictation: Bool

    var isEmpty: Bool { meetingLanguage == nil && !dictation }
}

enum SpeechModelState: Equatable {
    case checking
    /// No tool that is on uses a speech model.
    case notNeeded
    /// A model that a tool needs is missing, and Mysli may not download it yet.
    case missing
    /// About how many bytes the download gets, or 0 when only macOS knows.
    case downloading(bytes: Int64)
    case ready
    case failed(String)
    /// No meeting transcriber supports the meeting language, so there is nothing to download for it.
    case unsupported(String)
}

/// The speech models of the tools that are on, as the setup window and Settings show them.
@MainActor
protocol SpeechModelDownloading: AnyObject {
    var state: SpeechModelState { get }
    /// What the models that Mysli downloads take on disk. Nil until measured.
    var sizeOnDisk: Int64? { get }
    /// True while a model that no tool that is on needs is on disk and nothing may still use it.
    var canRemove: Bool { get }
    var removeFailure: String? { get }
    /// Runs after each change of what this shows.
    func addObserver(_ observer: @escaping () -> Void)
    /// Looks again. Does not try a failed download again.
    func check()
    func retry()
    func remove()
}

/// Owns the download rule: while Meetings or Dictation is on and a model that it needs is missing,
/// download it, except in a first-run setup before the tools are chosen. Also removes, on a click, the
/// models that no tool that is on needs. Downloads go through the transcribers and the room labeller
/// that meeting processing and dictation use, so each model goes through their `ModelInstall`, which
/// lets a second request wait for the download that runs.
@MainActor
final class SpeechModels: SpeechModelDownloading {
    private static let dictationLanguage = MeetingLanguage.default

    private(set) var state = SpeechModelState.checking {
        didSet { if state != oldValue { notify() } }
    }
    private(set) var sizeOnDisk: Int64? {
        didSet { if sizeOnDisk != oldValue { notify() } }
    }
    private(set) var removeFailure: String?
    /// The look, download, or removal that runs.
    private(set) var work: Task<Void, Never>?
    private var workID = UUID()
    private var observers: [() -> Void] = []
    private var shownCanRemove = false
    private let meetingTranscribers: [any Transcribing]
    private let dictationTranscriber: any Transcribing
    private let roomLabeller: any RoomLabelling
    private let needs: () -> SpeechModelNeeds
    private let mayDownload: () -> Bool
    private let isBusy: () -> Bool
    /// The needs of the look or download that `work` does. Nil for a removal.
    private var runningNeeds: SpeechModelNeeds?
    /// The needs of the download that runs.
    private var downloadNeeds: SpeechModelNeeds?
    private var removing = false
    /// What the last look found. Remove reads it.
    private var inventory: Inventory?

    /// `meetingTranscribers` in the order that `MeetingProcessor` tries them. `isBusy` is true while a
    /// recording, a meeting job, or dictation can use a model.
    init(meetingTranscribers: [any Transcribing], dictationTranscriber: any Transcribing, roomLabeller: any RoomLabelling,
         needs: @escaping () -> SpeechModelNeeds, mayDownload: @escaping () -> Bool, isBusy: @escaping () -> Bool) {
        self.meetingTranscribers = meetingTranscribers
        self.dictationTranscriber = dictationTranscriber
        self.roomLabeller = roomLabeller
        self.needs = needs
        self.mayDownload = mayDownload
        self.isBusy = isBusy
    }

    func addObserver(_ observer: @escaping () -> Void) { observers.append(observer) }

    /// Applies the download rule to the needs of now. A download for needs that changed stops, and the
    /// download for the new needs continues in its partial folder.
    func update() {
        guard !removing else { return }
        let needs = needs()
        if work != nil, runningNeeds == needs { return }
        run { [weak self] in await self?.refresh(needs) }
        runningNeeds = needs
    }

    func check() {
        guard downloadNeeds == nil else { return }
        if case .failed = state { return }
        update()
    }

    func retry() {
        guard case .failed = state else { return }
        update()
    }

    var canRemove: Bool {
        guard !removing, downloadNeeds == nil, !isBusy(), let inventory, inventory.needs == needs() else { return false }
        return unneeded(by: inventory).contains { $0.hasFiles }
    }

    /// Deletes the models that no tool that is on needs, for good.
    func remove() {
        guard canRemove, let inventory else { return notify() }
        let models = unneeded(by: inventory).filter { $0.hasFiles }
        removing = true
        removeFailure = nil
        notify()
        run { [weak self] in
            var failure: String?
            for model in models {
                do {
                    try await model.remove()
                    Log.meeting.notice("Removed the \(model.label, privacy: .public) model")
                } catch {
                    Log.meeting.error("Could not remove the \(model.label, privacy: .public) model: \(error.localizedDescription)")
                    failure = error.localizedDescription
                }
            }
            guard let self else { return }
            removing = false
            removeFailure = failure
            let currentNeeds = needs()
            runningNeeds = currentNeeds
            await refresh(currentNeeds)
            notify()
        }
    }

    private func run(_ operation: @escaping @MainActor () async -> Void) {
        work?.cancel()
        downloadNeeds = nil
        runningNeeds = nil
        let id = UUID()
        workID = id
        work = Task { [weak self] in
            await operation()
            guard let self, workID == id else { return }
            work = nil
        }
    }

    /// Call after a recording or dictation started or ended, so that Remove shows whether it can run.
    /// The end of a meeting job sends no signal, so `remove()` asks again.
    func activityChanged() {
        if canRemove != shownCanRemove { notify() }
    }

    private func notify() {
        shownCanRemove = canRemove
        for observer in observers { observer() }
    }

    private func refresh(_ needs: SpeechModelNeeds) async {
        let found = await inventory(of: needs)
        guard !Task.isCancelled else { return }
        inventory = found
        if !canRemove, removeFailure != nil {
            removeFailure = nil
            notify()
        }
        if found.missing.isEmpty || !mayDownload() {
            state = found.state
        } else {
            downloadNeeds = needs
            state = .downloading(bytes: found.missingBytes)
            Log.meeting.notice("Speech model download started")
            do {
                try await download(found.missing)
                let after = await inventory(of: needs)
                guard !Task.isCancelled else { return }
                downloadNeeds = nil
                inventory = after
                if after.missing.isEmpty {
                    Log.meeting.notice("Speech model download finished")
                    state = after.state
                } else {
                    Log.meeting.error("Speech model download ended without the model")
                    state = .failed("The download ended, but the model is still missing.")
                }
            } catch {
                guard !Task.isCancelled else { return }
                downloadNeeds = nil
                Log.meeting.error("Speech model download failed: \(error.localizedDescription)")
                state = .failed(error.localizedDescription)
            }
        }
        let size = await diskSize(of: allModelFiles)
        guard !Task.isCancelled else { return }
        sizeOnDisk = size
    }

    /// Downloads nothing. A meeting uses the first transcriber that supports its language.
    private func inventory(of needs: SpeechModelNeeds) async -> Inventory {
        var found = Inventory(needs: needs)
        var missingBytes: [String: Int64] = [:]
        func need(_ files: ModelInstall?, missing: Bool) {
            guard let files else { return }
            found.needed.insert(files.folder.path)
            if missing { missingBytes[files.folder.path] = files.downloadBytes }
        }
        if let language = needs.meetingLanguage {
            var chosen: (transcriber: any Transcribing, needsDownload: Bool)?
            for transcriber in meetingTranscribers {
                if let needsDownload = try? await transcriber.needsDownload(for: language) {
                    chosen = (transcriber, needsDownload)
                    break
                }
            }
            if let chosen {
                need(chosen.transcriber.modelFiles, missing: chosen.needsDownload)
                if chosen.needsDownload { found.missing.append(.meeting(language)) }
                let labellerMissing = roomLabeller.needsDownload
                need(roomLabeller.modelFiles, missing: labellerMissing)
                if labellerMissing { found.missing.append(.roomLabeller) }
            } else {
                found.unsupported = Self.unsupported(language)
                need(roomLabeller.modelFiles, missing: false)
            }
        }
        if needs.dictation {
            let missing = (try? await dictationTranscriber.needsDownload(for: Self.dictationLanguage)) == true
            need(dictationTranscriber.modelFiles, missing: missing)
            if missing { found.missing.append(.dictation) }
        }
        found.missingBytes = missingBytes.values.reduce(0, +)
        return found
    }

    /// Tries every missing model, and throws the first failure after that.
    private func download(_ missing: [MissingModel]) async throws {
        var failure: (any Error)?
        for model in missing {
            do {
                switch model {
                case .meeting(let language):
                    try await downloadMeetingTranscriber(for: language)
                case .roomLabeller:
                    if roomLabeller.needsDownload { try await roomLabeller.download(onStart: {}) }
                case .dictation:
                    if (try? await dictationTranscriber.needsDownload(for: Self.dictationLanguage)) == true {
                        try await dictationTranscriber.download(for: Self.dictationLanguage, onStart: {})
                    }
                }
            } catch {
                if Task.isCancelled { throw error }
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
    }

    /// Keep in step with `MeetingProcessor.startTranscriber`: a transcriber that does not support the
    /// language, or whose download fails, gives way to the next one. A failure of the first choice still
    /// counts, because processing tries that one first.
    private func downloadMeetingTranscriber(for language: MeetingLanguage) async throws {
        var failure: (any Error)?
        for transcriber in meetingTranscribers {
            guard let needsDownload = try? await transcriber.needsDownload(for: language) else { continue }
            guard needsDownload else { break }
            do {
                try await transcriber.download(for: language, onStart: {})
                break
            } catch {
                if Task.isCancelled { throw error }
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
    }

    /// Each model that Mysli downloads, once. The Apple speech model is not one: macOS owns it.
    private var allModelFiles: [ModelInstall] {
        var seen = Set<String>()
        let files = (meetingTranscribers + [dictationTranscriber]).map { $0.modelFiles } + [roomLabeller.modelFiles]
        return files.compactMap { $0 }.filter { seen.insert($0.folder.path).inserted }
    }

    private func unneeded(by inventory: Inventory) -> [ModelInstall] {
        allModelFiles.filter { !inventory.needed.contains($0.folder.path) }
    }

    private static func unsupported(_ language: MeetingLanguage) -> String {
        return "Speech recognition does not support \(language.displayName) on this Mac."
    }

    private enum MissingModel { case meeting(MeetingLanguage), roomLabeller, dictation }

    private struct Inventory {
        let needs: SpeechModelNeeds
        /// Why no meeting transcriber can be used, when none supports the meeting language.
        var unsupported: String?
        var missing: [MissingModel] = []
        /// The folders of the models that a tool that is on needs.
        var needed: Set<String> = []
        var missingBytes: Int64 = 0

        /// Without a download.
        var state: SpeechModelState {
            if needs.isEmpty { return .notNeeded }
            if !missing.isEmpty { return .missing }
            if let unsupported { return .unsupported(unsupported) }
            return .ready
        }
    }
}

@concurrent
private func diskSize(of models: [ModelInstall]) async -> Int64 {
    models.reduce(0) { $0 + $1.sizeOnDisk() }
}

/// For previews, the isolated UI-test app, and tests. It never downloads or removes anything.
@MainActor
final class FixedSpeechModels: SpeechModelDownloading {
    var state: SpeechModelState { didSet { observers.forEach { $0() } } }
    var sizeOnDisk: Int64?
    var canRemove = false
    var removeFailure: String?
    private var observers: [() -> Void] = []

    init(state: SpeechModelState = .ready, sizeOnDisk: Int64? = nil) {
        self.state = state
        self.sizeOnDisk = sizeOnDisk
    }

    func addObserver(_ observer: @escaping () -> Void) { observers.append(observer) }
    func check() {}
    func retry() {}
    func remove() {}
}
