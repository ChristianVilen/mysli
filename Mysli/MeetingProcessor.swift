import Foundation

enum MeetingOutcome: Equatable {
    case done(summary: URL)
    case noSpeech
    case failed(MeetingStep, message: String)
    /// Every summary tool failed. `error.md` lists each failure, as for `.failed(.summarize, _)`.
    case summaryToolFailed(failures: [SummaryFailure])
    case cancelled
    /// Another recorder or processor holds the folder's lock.
    case busy
    /// The folder was moved or deleted.
    case gone

    var logName: String {
        switch self {
        case .done: "done"
        case .noSpeech: "no speech"
        case .failed(.transcribe, _): "transcription failed"
        case .failed(.summarize, _): "summary failed"
        case .summaryToolFailed: "every summary tool failed"
        case .cancelled: "cancelled"
        case .busy: "folder in use"
        case .gone: "folder gone"
        }
    }
}

/// Update Notes never writes `error.md`: the meeting stays done, and its old `summary.md` stays
/// when every CLI fails.
enum NotesUpdateOutcome: Equatable {
    case updated(summary: URL)
    case summaryToolFailed(failures: [SummaryFailure])
    case failed(message: String)
    /// The known-words list exists but cannot be read. Update Notes changed nothing, because the
    /// transcript would lose its corrections.
    case knownWordsUnreadable
    case cancelled
    /// Another recorder or processor holds the folder's lock.
    case busy
    /// The meeting is not done, or its folder is gone.
    case notReady

    var logName: String {
        switch self {
        case .updated: "updated"
        case .summaryToolFailed: "every summary tool failed"
        case .failed: "failed"
        case .knownWordsUnreadable: "known-words list not readable"
        case .cancelled: "cancelled"
        case .busy: "folder in use"
        case .notReady: "meeting not ready"
        }
    }
}

/// The transcript work of each step runs through `offMainActor`. Measured in Release for a 2-hour
/// meeting, each part takes 10 to 350 ms, which on the main actor would stop the menu and the notes editor.
@MainActor
struct MeetingProcessor {
    private let transcribers: [Transcribing]
    private let roomLabeller: RoomLabelling
    private let summarizer: Summarizer
    private let knownWords: () throws -> KnownWordsList
    private let knowledgeBases: @MainActor () -> [KnowledgeBaseProfile]
    private let knowledgeBaseContextProvider: KnowledgeBaseContextProvider
    private let isOrdinary: @MainActor (String) -> Bool?
    private let language: () -> MeetingLanguage
    private let now: () -> Date

    /// Reads the known-words list once per summary; the list is never cached. `knownWords` throws when
    /// the list exists but cannot be read: only Update Notes stops then. `isOrdinary` is the
    /// ordinary-words check of `SoundAlikeWords`, nil for a word when this Mac cannot check it.
    init(transcribers: [Transcribing] = [WhisperKitTranscriber(), SpeechTranscriberAdapter()],
         roomLabeller: RoomLabelling,
         summarizer: Summarizer,
         knownWords: @escaping () throws -> KnownWordsList,
         knowledgeBases: @escaping @MainActor () -> [KnowledgeBaseProfile],
         knowledgeBaseContextProvider: KnowledgeBaseContextProvider = KnowledgeBaseContextProvider(),
         isOrdinary: @escaping @MainActor (String) -> Bool?,
         language: @escaping () -> MeetingLanguage = { .default },
         now: @escaping () -> Date = { Date() }) {
        self.transcribers = transcribers
        self.roomLabeller = roomLabeller
        self.summarizer = summarizer
        self.knownWords = knownWords
        self.knowledgeBases = knowledgeBases
        self.knowledgeBaseContextProvider = knowledgeBaseContextProvider
        self.isOrdinary = isOrdinary
        self.language = language
        self.now = now
    }

    /// Asks no new questions and leaves both review files alone.
    func updateNotes(_ meeting: MeetingFolder, engines: [SummaryEngine], style: SummaryStyle = .automatic,
                     summaryLanguage: SummaryLanguage = .matchTranscript,
                     summaryInput: (String) -> Void = { _ in }) async -> NotesUpdateOutcome {
        await update(meeting, source: .correctedTranscript, engines: engines, style: style,
                     summaryLanguage: summaryLanguage, summaryInput: summaryInput)
    }

    func updateSummary(_ meeting: MeetingFolder, engines: [SummaryEngine], style: SummaryStyle = .automatic,
                       summaryLanguage: SummaryLanguage = .matchTranscript,
                       summaryInput: (String) -> Void = { _ in }) async -> NotesUpdateOutcome {
        await update(meeting, source: .savedTranscript, engines: engines, style: style,
                     summaryLanguage: summaryLanguage, summaryInput: summaryInput)
    }

    private enum SummarySource { case correctedTranscript, savedTranscript }

    private func update(_ meeting: MeetingFolder, source: SummarySource, engines: [SummaryEngine], style: SummaryStyle,
                        summaryLanguage: SummaryLanguage,
                        summaryInput: (String) -> Void) async -> NotesUpdateOutcome {
        if Task.isCancelled { return .cancelled }
        let lock: FileLock
        do {
            lock = try meeting.lock()
        } catch MeetingLockError.held {
            return .busy
        } catch {
            return .notReady
        }
        defer { lock.release() }
        if Task.isCancelled { return .cancelled }
        guard meeting.stage() == .done else { return .notReady }
        do {
            let typedNotes = try TypedNotes(in: meeting)
            let prepared: CorrectedContent?
            let content: String
            let list: KnownWordsList
            switch source {
            case .correctedTranscript:
                let known: KnownWordsList
                do { known = try knownWords() } catch { return .knownWordsUnreadable }
                let corrected = try await prepareCorrectedContent(in: meeting, list: known)
                prepared = corrected
                content = corrected.summaryContent
                list = corrected.list
            case .savedTranscript:
                prepared = nil
                let saved = try meeting.read(.transcript)
                content = await offMainActor { Transcript.contentForSummary(Transcript.withoutCorrectionNote(saved)) }
                list = readableKnownWords()
            }
            let result = try await summarizeContent(content, in: meeting, list: list, typedNotes: typedNotes,
                                                    engines: engines, style: style, summaryLanguage: summaryLanguage,
                                                    summaryInput: summaryInput)
            if Task.isCancelled { return .cancelled }
            switch result {
            case .written(let notes, _, _, _):
                try prepared?.writeTranscript(to: meeting)
                try meeting.replaceSummary(with: SummaryDocument.markdown(title: meeting.title, body: notes))
            case .failed(let failures):
                try prepared?.writeTranscript(to: meeting)
                return .summaryToolFailed(failures: failures)
            case .cancelled:
                return .cancelled
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            Log.meeting.error("Could not update the notes or the summary of \(meeting.name): \(ErrorTag(error))")
            return .failed(message: error.localizedDescription)
        }
        return .updated(summary: meeting.url(for: .summary))
    }

    func process(_ meeting: MeetingFolder, speakers: TeamsSpeakerEvidence = .empty, engines: [SummaryEngine],
                 style: SummaryStyle = .automatic,
                 summaryLanguage: SummaryLanguage = .matchTranscript,
                 summaryInput: (String) -> Void = { _ in },
                 progress: (MeetingProgress) -> Void) async -> MeetingOutcome {
        if Task.isCancelled { return .cancelled }
        let lock: FileLock
        do {
            lock = try meeting.lock()
        } catch MeetingLockError.held {
            return .busy
        } catch {
            switch meeting.stage() {
            case nil: return .gone
            case .done?: return .done(summary: meeting.url(for: .summary))
            case .pending(let step)?, .failed(let step)?: return fail(meeting, at: step, message: error.localizedDescription)
            }
        }
        defer { lock.release() }
        while true {
            if Task.isCancelled { return .cancelled }
            let stage = meeting.stage()
            switch stage {
            case nil:
                return .gone
            case .done?:
                return .done(summary: meeting.url(for: .summary))
            case .failed(let step)?:
                return .failed(step, message: "An earlier attempt failed. See error.md in the meeting folder.")
            case .pending(let step)?:
                progress(.step(step))
                do {
                    switch step {
                    case .transcribe:
                        try await transcribe(meeting, speakers: speakers, progress: progress)
                    case .summarize:
                        switch try await summarize(meeting, engines: engines, style: style,
                                                   summaryLanguage: summaryLanguage, summaryInput: summaryInput) {
                        case .written: break
                        case .noSpeech: return .noSpeech
                        case .cancelled: return .cancelled
                        case .failed(let failures):
                            if Task.isCancelled { return .cancelled }
                            _ = fail(meeting, at: step, message: failures.map(\.description).joined(separator: "\n"))
                            return .summaryToolFailed(failures: failures)
                        }
                    }
                } catch is CancellationError {
                    return .cancelled
                } catch {
                    if Task.isCancelled { return .cancelled }
                    Log.meeting.error("Could not \(step == .transcribe ? "transcribe" : "summarize", privacy: .public) \(meeting.name): \(ErrorTag(error))")
                    return fail(meeting, at: step, message: error.localizedDescription)
                }
                if meeting.stage() == stage {
                    return fail(meeting, at: step, message: "The step finished, but the meeting folder did not change.")
                }
            }
        }
    }

    /// Without `error.md` the stage stays pending, so `MeetingNotesController` keeps that failure itself.
    private func fail(_ meeting: MeetingFolder, at step: MeetingStep, message: String) -> MeetingOutcome {
        do {
            try meeting.write(Self.failureText(step: step, message: message, at: now()), to: .failure)
        } catch {
            Log.meeting.error("Could not write error.md of \(meeting.name): \(ErrorTag(error))")
        }
        return .failed(step, message: message)
    }

    private func transcribe(_ meeting: MeetingFolder, speakers: TeamsSpeakerEvidence,
                            progress: (MeetingProgress) -> Void) async throws {
        let (tracks, transcriber, failures) = try await transcribeTracks(meeting, progress: progress)
        let rooms = try await labelRooms(meeting, tracks: tracks, progress: progress)
        try Task.checkCancellation()
        if case .failed(let failure) = rooms {
            Log.meeting.error("No room labels: \(failure.logName, privacy: .public)")
        }
        let title = meeting.title
        let heard = await offMainActor {
            let speech = Transcript.resolvedSpeech(tracks.mapValues(\.segments), rooms: rooms, speakers: speakers)
            let lines = Transcript.merge(speech)
            let unnamed = TeamsUnnamedSegments(speech)
            if let line = speakers.scans.mergeLine(for: lines, unnamed: unnamed) { Log.teams.notice(line) }
            let duration = tracks.values.map(\.duration).max() ?? 0
            return Transcript.markdown(lines, title: title, duration: duration,
                                       by: transcriber, after: failures, rooms: rooms, teams: speakers.scans)
        }
        try Task.checkCancellation()
        try meeting.write(heard, to: .heardTranscript)
        try meeting.write(heard, to: .transcript)
    }

    /// This session ends before room labelling. Dictation can retain the shared
    /// Whisper model independently. A transcription error
    /// fails the step with no fallback, so both tracks come from one transcriber.
    private func transcribeTracks(_ meeting: MeetingFolder, progress: (MeetingProgress) -> Void)
        async throws -> (tracks: [MeetingTrack: TrackTranscript], transcriber: String, failures: [TranscriberFailure]) {
        let loadStart = now()
        let (loaded, transcriber, failures) = try await startTranscriber(progress: progress)
        Log.meeting.notice("Step time: transcriber ready after \(seconds(since: loadStart)) s")
        try Task.checkCancellation()
        let recorded = MeetingTrack.allCases.filter { FileManager.default.fileExists(atPath: meeting.audioURL($0).path) }
        let choiceStart = now()
        let (session, automatic) = try await loaded.fixingLanguage(from: recorded.map { meeting.audioURL($0) })
        if automatic != nil { Log.meeting.notice("Step time: Automatic chose the language in \(seconds(since: choiceStart)) s") }
        try Task.checkCancellation()
        var tracks: [MeetingTrack: TrackTranscript] = [:]
        for track in recorded {
            let trackStart = now()
            let transcript = try await session.transcribe(meeting.audioURL(track), after: meeting.earlyTranscript(track))
            tracks[track] = transcript
            Log.meeting.notice("Step time: \(String(describing: track), privacy: .public) track of \(Int(transcript.duration)) s transcribed in \(seconds(since: trackStart)) s")
            try Task.checkCancellation()
        }
        let byline = automatic.map { "\(transcriber) in \(WhisperLanguages.displayName(for: $0)), chosen by Automatic" }
        return (tracks, byline ?? transcriber, failures)
    }

    /// Skips downloading and diarization when no microphone segment passes the text and segment-echo filters.
    /// Throws only when the meeting folder cannot be written, or on a cancellation.
    private func labelRooms(_ meeting: MeetingFolder, tracks: [MeetingTrack: TrackTranscript],
                            progress: (MeetingProgress) -> Void) async throws -> RoomLabels {
        let hasMicrophoneSpeech = await offMainActor { !Transcript.microphoneSpeech(tracks.mapValues(\.segments)).isEmpty }
        try Task.checkCancellation()
        guard hasMicrophoneSpeech else { return .notDiarized }
        guard !meeting.roomLabelsStarted else { return .failed(.earlierAttemptStopped) }
        guard (tracks[.microphone]?.duration ?? 0) <= RoomLabelFailure.longestTrack else { return .failed(.tooLong) }
        if roomLabeller.needsDownload {
            do {
                try await downloading(.speaker, progress: progress) { try await roomLabeller.download(onStart: $0) }
            } catch {
                Log.meeting.error("Speaker model download failed: \(ErrorTag(error))")
                return .failed(.download(error.localizedDescription))
            }
        }
        try meeting.markRoomLabelsStarted()
        let labelStart = now()
        defer { Log.meeting.notice("Step time: room labelling took \(seconds(since: labelStart)) s") }
        let rooms = await withTaskCancellationHandler {
            await roomLabeller.label(meeting.audioURL(.microphone))
        } onCancel: {
            // A quit ends the process before `label` returns. `onCancel` runs inside `cancel()`,
            // so the marker is gone before `MeetingNotesController.shutDown()` returns.
            try? meeting.clearRoomLabelsStarted()
        }
        try meeting.clearRoomLabelsStarted()
        return rooms
    }

    /// Reports downloading only after `onStart`, then restores Transcribing even on failure.
    /// `download` does not escape, but Swift requires `@escaping` to pass it a closure that captures `progress`.
    private func downloading(_ model: MeetingModel, progress: (MeetingProgress) -> Void,
                             _ download: @escaping (_ onStart: @MainActor () -> Void) async throws -> Void) async throws {
        var started = false
        defer { if started { progress(.step(.transcribe)) } }
        try await download {
            started = true
            progress(.downloading(model))
        }
    }

    /// Keep in step with `SpeechModels.downloadMeetingTranscriber(for:)`, which downloads ahead from onboarding
    /// with the same order and the same fall-through to the next transcriber.
    private func startTranscriber(progress: (MeetingProgress) -> Void) async throws
        -> (session: any TranscriptionSession, transcriber: String, failures: [TranscriberFailure]) {
        let language = self.language()
        var failures: [TranscriberFailure] = []
        for transcriber in transcribers {
            try Task.checkCancellation()
            var stage = TranscriberFailure.Stage.unavailable
            do {
                let needsDownload = try await transcriber.needsDownload(for: language)
                try Task.checkCancellation()
                if needsDownload {
                    stage = .download
                    try await downloading(.speech, progress: progress) {
                        try await transcriber.download(for: language, onStart: $0)
                    }
                }
                try Task.checkCancellation()
                stage = .load
                let session = try await transcriber.load(for: language)
                try Task.checkCancellation()
                return (session, transcriber.name, failures)
            } catch {
                // URLSession reports a cancelled download as URLError(.cancelled),
                // not CancellationError, so the task is asked instead.
                if Task.isCancelled { throw error }
                Log.meeting.error("\(transcriber.name, privacy: .public) is not used (\(String(describing: stage), privacy: .public)): \(ErrorTag(error))")
                failures.append(TranscriberFailure(transcriber: transcriber.name, stage: stage,
                                                   message: error.localizedDescription))
            }
        }
        throw MeetingStepError(failures.map(\.description).joined(separator: "\n"))
    }

    private enum SummaryCompletion { case written, noSpeech, failed([SummaryFailure]), cancelled }

    private func summarize(_ meeting: MeetingFolder, engines: [SummaryEngine], style: SummaryStyle,
                           summaryLanguage: SummaryLanguage,
                           summaryInput: (String) -> Void) async throws -> SummaryCompletion {
        // Here, not right after writing transcript.md: this step runs only once transcript.md exists,
        // so it also cleans up after a crash between the two writes.
        do {
            try meeting.removeEarlyTranscripts()
        } catch {
            Log.meeting.error("Could not delete the early text of \(meeting.name) (code \((error as NSError).code)): \(error.localizedDescription)")
        }
        let typedNotes = try TypedNotes(in: meeting)
        let prepared = try await prepareCorrectedContent(in: meeting, list: readableKnownWords())
        try prepared.writeTranscript(to: meeting)
        let content = prepared.summaryContent
        let list = prepared.list
        let isSilent = await offMainActor { Transcript.isSilent(content) }
        try Task.checkCancellation()
        if isSilent, typedNotes.forTool.isEmpty {
            try meeting.write(SummaryDocument.noSpeech(title: meeting.title), to: .summary)
            return .noSpeech
        }
        let result = try await summarizeContent(content, in: meeting, list: list, typedNotes: typedNotes,
                                                engines: engines, style: style, summaryLanguage: summaryLanguage,
                                                summaryInput: summaryInput)
        switch result {
        case .written(let notes, let suspects, _, _):
            let candidates = await offMainActor { SoundAlikeWords.candidates(in: content, knownWords: list) }
            let soundAlikes = OrdinaryWords.withTranscript(prepared.heard) {
                SoundAlikeWords.suspects(among: candidates, isOrdinary: isOrdinary)
            }
            let questions = await offMainActor { WordQuestions.select(suspects + soundAlikes, in: content, knownWords: list) }
            try Task.checkCancellation()
            // The questions, or the removal of old ones, go before `summary.md`, which marks the meeting done.
            try meeting.saveQuestions(questions)
            try meeting.write(SummaryDocument.markdown(title: meeting.title, body: notes), to: .summary)
        case .failed(let failures):
            return .failed(failures)
        case .cancelled:
            return .cancelled
        }
        return .written
    }

    private struct CorrectedContent {
        let heard: String
        let writeHeardCopy: Bool
        let markdown: String
        let summaryContent: String
        let list: KnownWordsList

        func writeTranscript(to meeting: MeetingFolder) throws {
            if writeHeardCopy {
                try meeting.write(heard, to: .heardTranscript)
            }
            try meeting.write(markdown, to: .transcript)
        }
    }

    /// Rebuilds `transcript.md` from the heard copy without writing to disk until the caller commits,
    /// so corrections never apply twice, a removed list line undoes its replacement, and a cancelled
    /// Update Notes job leaves `transcript.md` untouched.
    private func prepareCorrectedContent(in meeting: MeetingFolder, list: KnownWordsList) async throws -> CorrectedContent {
        let heard: String
        let writeHeardCopy: Bool
        do {
            heard = try meeting.read(.heardTranscript)
            writeHeardCopy = false
        } catch CocoaError.fileReadNoSuchFile {
            heard = Transcript.withoutCorrectionNote(try meeting.read(.transcript))
            writeHeardCopy = true
        }
        let (markdown, summaryContent) = await offMainActor {
            let corrected = Transcript.corrected(heard, by: list.corrector)
            return (corrected.markdown, Transcript.contentForSummary(corrected.body))
        }
        try Task.checkCancellation()
        return CorrectedContent(heard: heard, writeHeardCopy: writeHeardCopy,
                                markdown: markdown, summaryContent: summaryContent, list: list)
    }

    /// Empty for a list that cannot be read, so that a problem with the list never stops a summary.
    private func readableKnownWords() -> KnownWordsList { (try? knownWords()) ?? .empty }

    /// A blank row stays in the saved file but never reaches the tool, so only `forTool` tells
    /// whether a meeting has notes.
    private struct TypedNotes {
        let saved: String
        let forTool: String

        init(in meeting: MeetingFolder) throws {
            saved = try MeetingTypedNotesFile.read(in: meeting)
            forTool = MeetingNoteDocument.summaryText(MeetingNoteDocument.parse(saved))
        }
    }

    private func summarizeContent(_ content: String, in meeting: MeetingFolder, list: KnownWordsList,
                                  typedNotes: TypedNotes, engines: [SummaryEngine], style: SummaryStyle,
                                  summaryLanguage: SummaryLanguage,
                                  summaryInput: (String) -> Void) async throws -> SummaryResult {
        // The saved text, not `forTool`: the notes editor compares this snapshot with its own text.
        summaryInput(typedNotes.saved)
        let summaryStart = now()
        let activeKnowledgeBases = knowledgeBases()
        let kbProvider = knowledgeBaseContextProvider
        let meetingTitle = meeting.title
        let (relevant, previousActionItems) = await offMainActor {
            let relevant = list.relevant(to: content)
            let previousItems = meeting.previousInSeries().map { MeetingActionItems.openItems(in: $0) } ?? []
            return (relevant, previousItems)
        }
        try Task.checkCancellation()
        let kbContext = await kbProvider.collectContext(profiles: activeKnowledgeBases,
                                                        title: meetingTitle,
                                                        transcript: content,
                                                        typedNotes: typedNotes.forTool)
        try Task.checkCancellation()
        let result = await summarizer.summarize(transcript: content, knownWords: relevant, engines: engines,
                                                typedNotes: typedNotes.forTool, style: style,
                                                summaryLanguage: summaryLanguage,
                                                previousActionItems: previousActionItems,
                                                knowledgeBaseContext: kbContext)
        Log.meeting.notice("Step time: summary tool answered after \(seconds(since: summaryStart)) s")
        if Task.isCancelled { return .cancelled }
        switch result {
        case .written(_, _, let engine, let earlier):
            Log.meeting.notice("\(engine.logLabel, privacy: .public) wrote the summary of \(meeting.name)")
            for failure in earlier {
                Log.meeting.notice("Earlier failure: \(failure.logMessage)")
            }
        case .failed(let failures):
            for failure in failures {
                Log.meeting.error("Could not summarize \(meeting.name): \(failure.logMessage)")
            }
        case .cancelled:
            return .cancelled
        }
        return result
    }

    private func seconds(since start: Date) -> Int { Int(now().timeIntervalSince(start).rounded()) }

    /// The last line of `error.md`. The viewer removes it, because it has a Retry button.
    nonisolated static let retryHint = "Choose Retry Failed Meeting in the Mysli menu to try again."

    static func failureText(step: MeetingStep, message: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return """
        # \(step.failureHeading)

        \(formatter.string(from: date))

        \(message)

        \(Self.retryHint)

        """
    }
}

struct MeetingStepError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
