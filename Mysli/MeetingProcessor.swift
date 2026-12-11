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
}

/// Update Notes never writes `error.md`: the meeting stays done, and its old `summary.md` stays
/// when every CLI fails.
enum NotesUpdateOutcome: Equatable {
    case updated(summary: URL)
    case summaryToolFailed(failures: [SummaryFailure])
    case failed(message: String)
    case cancelled
    /// Another recorder or processor holds the folder's lock.
    case busy
    /// The meeting is not done, or its folder is gone.
    case notReady
}

/// The transcript work of each step runs through `offMainActor`. Measured in Release for a 2-hour
/// meeting, each part takes 10 to 350 ms, which on the main actor would stop the menu and the notes editor.
@MainActor
struct MeetingProcessor {
    private let transcribers: [Transcribing]
    private let roomLabeller: RoomLabelling
    private let summarizer: Summarizer
    private let knownWords: () -> KnownWordsList
    private let isOrdinary: @MainActor (String) -> Bool?
    private let language: () -> MeetingLanguage
    private let trash: (URL) throws -> Void
    private let now: () -> Date

    /// Reads the known-words list once per summary; the list is never cached. `isOrdinary` is the
    /// ordinary-words check of `SoundAlikeWords`, nil for a word when this Mac cannot check it.
    init(transcribers: [Transcribing] = [WhisperKitTranscriber(), SpeechTranscriberAdapter()],
         roomLabeller: RoomLabelling,
         summarizer: Summarizer,
         knownWords: @escaping () -> KnownWordsList,
         isOrdinary: @escaping @MainActor (String) -> Bool?,
         language: @escaping () -> MeetingLanguage = { .default },
         trash: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
         now: @escaping () -> Date = { Date() }) {
        self.transcribers = transcribers
        self.roomLabeller = roomLabeller
        self.summarizer = summarizer
        self.knownWords = knownWords
        self.isOrdinary = isOrdinary
        self.language = language
        self.trash = trash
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
        let lock: FileLock
        do {
            lock = try meeting.lock()
        } catch MeetingLockError.held {
            return .busy
        } catch {
            return .notReady
        }
        defer { lock.release() }
        guard meeting.stage() == .done else { return .notReady }
        do {
            let typedNotes = try TypedNotes(in: meeting)
            let content: String
            let list: KnownWordsList
            switch source {
            case .correctedTranscript:
                (content, list) = try await correctedContent(in: meeting)
            case .savedTranscript:
                let saved = try meeting.read(.transcript)
                content = await offMainActor { Transcript.contentForSummary(Transcript.withoutCorrectionNote(saved)) }
                list = knownWords()
            }
            let result = try await summarizeContent(content, in: meeting, list: list, typedNotes: typedNotes,
                                                    engines: engines, style: style, summaryLanguage: summaryLanguage,
                                                    summaryInput: summaryInput)
            switch result {
            case .written(let notes, _, _, _):
                try meeting.write(SummaryDocument.markdown(title: meeting.title, body: notes), to: .summary)
            case .failed(let failures):
                if Task.isCancelled { return .cancelled }
                return .summaryToolFailed(failures: failures)
            }
        } catch {
            if Task.isCancelled { return .cancelled }
            return .failed(message: error.localizedDescription)
        }
        return .updated(summary: meeting.url(for: .summary))
    }

    func process(_ meeting: MeetingFolder, speakers: TeamsSpeakerEvidence = .empty, engines: [SummaryEngine],
                 style: SummaryStyle = .automatic,
                 summaryLanguage: SummaryLanguage = .matchTranscript,
                 summaryInput: (String) -> Void = { _ in },
                 progress: (MeetingProgress) -> Void) async -> MeetingOutcome {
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
                        case .failed(let failures):
                            if Task.isCancelled { return .cancelled }
                            _ = fail(meeting, at: step, message: failures.map(\.description).joined(separator: "\n"))
                            return .summaryToolFailed(failures: failures)
                        }
                    }
                } catch {
                    if Task.isCancelled { return .cancelled }
                    return fail(meeting, at: step, message: error.localizedDescription)
                }
                if meeting.stage() == stage {
                    return fail(meeting, at: step, message: "The step finished, but the meeting folder did not change.")
                }
            }
        }
    }

    private func fail(_ meeting: MeetingFolder, at step: MeetingStep, message: String) -> MeetingOutcome {
        try? meeting.write(Self.failureText(step: step, message: message, at: now()), to: .failure)
        return .failed(step, message: message)
    }

    private func transcribe(_ meeting: MeetingFolder, speakers: TeamsSpeakerEvidence,
                            progress: (MeetingProgress) -> Void) async throws {
        let (tracks, transcriber, failures) = try await transcribeTracks(meeting, progress: progress)
        let rooms = try await labelRooms(meeting, tracks: tracks, progress: progress)
        try Task.checkCancellation()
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
        let (session, transcriber, failures) = try await startTranscriber(progress: progress)
        Log.meeting.notice("Step time: transcriber ready after \(seconds(since: loadStart)) s")
        try Task.checkCancellation()
        var tracks: [MeetingTrack: TrackTranscript] = [:]
        for track in MeetingTrack.allCases where FileManager.default.fileExists(atPath: meeting.audioURL(track).path) {
            let trackStart = now()
            let transcript = try await session.transcribe(meeting.audioURL(track), after: meeting.earlyTranscript(track))
            tracks[track] = transcript
            Log.meeting.notice("Step time: \(String(describing: track), privacy: .public) track of \(Int(transcript.duration)) s transcribed in \(seconds(since: trackStart)) s")
            try Task.checkCancellation()
        }
        return (tracks, transcriber, failures)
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
                failures.append(TranscriberFailure(transcriber: transcriber.name, stage: stage,
                                                   message: error.localizedDescription))
            }
        }
        throw MeetingStepError(failures.map(\.description).joined(separator: "\n"))
    }

    private enum SummaryCompletion { case written, noSpeech, failed([SummaryFailure]) }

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
        let (content, list) = try await correctedContent(in: meeting)
        let isSilent = await offMainActor { Transcript.isSilent(content) }
        try Task.checkCancellation()
        if isSilent, typedNotes.forTool.isEmpty {
            try meeting.write(SummaryDocument.noSpeech(title: meeting.title), to: .summary)
            return .noSpeech
        }
        // Trash the audio here, not right after writing transcript.md: this
        // step runs only once transcript.md exists, so it also cleans up after
        // a crash between the two.
        do {
            try meeting.discardAudio(trash: trash)
        } catch {
            Log.meeting.error("Could not move meeting audio to the Trash (code \((error as NSError).code)): \(error.localizedDescription)")
        }
        let result = try await summarizeContent(content, in: meeting, list: list, typedNotes: typedNotes,
                                                engines: engines, style: style, summaryLanguage: summaryLanguage,
                                                summaryInput: summaryInput)
        switch result {
        case .written(let notes, let suspects, _, _):
            let candidates = await offMainActor { SoundAlikeWords.candidates(in: content, knownWords: list) }
            let soundAlikes = SoundAlikeWords.suspects(among: candidates, isOrdinary: isOrdinary)
            let questions = await offMainActor { WordQuestions.select(suspects + soundAlikes, in: content, knownWords: list) }
            try Task.checkCancellation()
            // The questions, or the removal of old ones, go before `summary.md`, which marks the meeting done.
            try meeting.saveQuestions(questions)
            try meeting.write(SummaryDocument.markdown(title: meeting.title, body: notes), to: .summary)
        case .failed(let failures):
            return .failed(failures)
        }
        return .written
    }

    /// Rebuilds `transcript.md` from the heard copy, so corrections never apply twice and a removed
    /// list line undoes its replacement. This also replaces hand edits to `transcript.md`.
    private func correctedContent(in meeting: MeetingFolder) async throws -> (content: String, list: KnownWordsList) {
        let heard = try meeting.heardTranscript()
        let list = knownWords()
        let (markdown, content) = await offMainActor {
            let corrected = Transcript.corrected(heard, by: list.corrector)
            return (corrected.markdown, Transcript.contentForSummary(corrected.body))
        }
        try Task.checkCancellation()
        try meeting.write(markdown, to: .transcript)
        return (content, list)
    }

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
        let relevant = await offMainActor { list.relevant(to: content) }
        let result = await summarizer.summarize(transcript: content, knownWords: relevant, engines: engines,
                                                typedNotes: typedNotes.forTool, style: style,
                                                summaryLanguage: summaryLanguage)
        Log.meeting.notice("Step time: summary tool answered after \(seconds(since: summaryStart)) s")
        try Task.checkCancellation()
        switch result {
        case .written(_, _, let engine, let earlier):
            for failure in earlier {
                Log.meeting.notice("\(engine.name, privacy: .public) wrote the notes of \(meeting.name). Earlier failure: \(failure.logMessage)")
            }
        case .failed(let failures):
            for failure in failures {
                Log.meeting.error("Could not summarize \(meeting.name): \(failure.logMessage)")
            }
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
