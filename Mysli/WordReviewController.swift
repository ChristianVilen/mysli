import AppKit

struct WordReviewScreen: Equatable {
    enum Page: Equatable {
        case question(QuestionPage)
        case finished(FinishedPage)
    }

    struct QuestionPage: Equatable {
        let meetingTitle: String
        /// 1-based among all questions of the meeting, so it counts the answered ones too.
        let number: Int
        let count: Int
        /// The quote's matched spelling, for the ordinary-words note and the field's VoiceOver label.
        let heard: String
        let place: String?
        let quote: HighlightedQuote
        let reason: String?
        /// The field's first text: the CLI's suggestion, or empty.
        let suggestion: String
        /// The heard form is ordinary words, so a right word is saved without ✓. The page says so.
        let isOrdinary: Bool

        /// The `WordQuestion.key` of the question. An answer carries it back, so that it answers this question.
        var key: String { WordQuestion.key(of: heard) }
    }

    /// The quote split around the first whole-token match of the heard form, so the view can set
    /// the middle part in bold. `match` is empty when there is no match.
    struct HighlightedQuote: Equatable {
        let before: String
        let match: String
        let after: String
    }

    struct FinishedPage: Equatable {
        let meetingTitle: String
        /// `MeetingFolder.needsUpdateNotes` of this meeting, as in the meeting viewer, and Update Notes
        /// was not asked yet in this window.
        let canUpdateNotes: Bool
        /// Update Notes was asked in this window. The page says that a notification follows.
        let isUpdating: Bool
        /// Meetings with open questions. Next Meeting shows when this is more than 0.
        let otherMeetings: Int
        /// The titles of the other meetings with a word that an answer in this window replaced, oldest
        /// first, without the meetings that this window asked Update Notes for. The page offers
        /// Update Notes for them.
        let changedMeetings: [String]
    }

    let page: Page
    /// The last write's error, until the next action.
    let error: String?
}

extension WordReviewScreen.HighlightedQuote {
    init(_ quote: String, around heard: String) {
        guard let phrase = Phrase(heard), let range = PhraseMatcher([phrase]).matches(in: quote).first?.range else {
            self.init(before: quote, match: "", after: "")
            return
        }
        self.init(before: String(quote[..<range.lowerBound]), match: String(quote[range]),
                  after: String(quote[range.upperBound...]))
    }
}

/// Reads questions, skips, and the list from disk for each action and screen.
/// Answers write only the list; skips write only the meeting. A failed write keeps the question open.
/// A step that needs the reviews of every meeting waits for a scan off the main actor.
@MainActor
final class WordReviewController {
    /// Nil while the window is closed.
    private(set) var screen: WordReviewScreen? {
        didSet { if screen != oldValue { onChange?() } }
    }
    var onChange: (@MainActor () -> Void)?

    private let root: () -> URL
    private let knownWords: KnownWordsFile
    private let scanReviews: WordReviewScanRunner
    private let isOrdinary: @MainActor (String) -> Bool?
    private let requestUpdate: @MainActor (MeetingFolder) -> Void
    private let viewMeeting: @MainActor (MeetingFolder) -> Void

    /// The steps that wait for a scan, by the number of their scan. A step runs only after every
    /// earlier step, so the window takes its steps in the order of the actions, whatever order the
    /// scans end in. A close drops the steps that still wait.
    private var scansAsked = 0
    private var stepsTaken = 0
    private var waitingSteps: [Int: @MainActor () -> Void] = [:]

    private var meeting: MeetingFolder?
    /// Update Notes was asked from the page on screen.
    private var isUpdating = false
    private var error: String?
    /// Until the window closes: the keys of the answers in this window that replace text, a right word
    /// that the list holds with ✓. The same line replaces the word in every meeting.
    private var answeredKeys: Set<String> = []
    /// Until the window closes: the meetings that this window asked Update Notes for.
    private var updatedMeetings: Set<MeetingFolder> = []

    /// `viewMeeting` shows a meeting in the meeting viewer.
    init(root: @escaping () -> URL,
         knownWords: KnownWordsFile,
         scanReviews: @escaping WordReviewScanRunner,
         isOrdinary: @escaping @MainActor (String) -> Bool?,
         requestUpdate: @escaping @MainActor (MeetingFolder) -> Void,
         viewMeeting: @escaping @MainActor (MeetingFolder) -> Void) {
        self.root = root
        self.knownWords = knownWords
        self.scanReviews = scanReviews
        self.isOrdinary = isOrdinary
        self.requestUpdate = requestUpdate
        self.viewMeeting = viewMeeting
    }

    /// Nil: the oldest meeting with open questions, or closes when there is none. A meeting: its
    /// first open question, or its finished page when no question is open.
    func show(_ meeting: MeetingFolder?) {
        let list = knownWords.read()
        guard meeting == nil else {
            open(meeting, list, scan: nil)
            return
        }
        afterScan(list) { [weak self] list, scan in
            self?.open(scan.reviews.unfinished.first?.meeting, list, scan: scan)
        }
    }

    private func open(_ meeting: MeetingFolder?, _ list: KnownWordsList, scan: WordReviewScan?) {
        self.meeting = meeting
        isUpdating = false
        error = nil
        render(list, scan: scan)
    }

    /// Text equal to the heard form counts as correct as heard. Other text is saved with ✓, or
    /// without it when the question is not a name and its heard form is ordinary words.
    func save(rightWord text: String, forQuestion key: String) {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        answer(key) { _, question in
            if word == question.heard {
                try knownWords.add(.correctAsHeard(question.heard))
            } else {
                try knownWords.add(.replacement(heard: question.heard, right: word, confirmed: !isOrdinaryWords(question)))
            }
        }
    }

    func keepAsHeard(question key: String) {
        answer(key) { _, question in try knownWords.add(.correctAsHeard(question.heard)) }
    }

    func skip(question key: String) {
        answer(key) { meeting, question in try meeting.saveSkip(question) }
    }

    /// Asks for Update Notes once, on the finished page of a meeting whose words the list replaces.
    /// The last answer in the window asks by itself, so this page serves a meeting opened later.
    func updateNotes() {
        error = nil
        let list = knownWords.read()
        if let meeting, !updatedMeetings.contains(meeting), let review = meeting.wordReview(knownWords: list),
           review.isFinished, review.hasReplacedWords {
            isUpdating = true
            update(meeting)
        }
        render(list)
    }

    /// Asks for Update Notes once for each meeting that the finished page lists as changed. These
    /// meetings never update by themselves, because only the meeting in the window does.
    func updateChangedMeetings() {
        error = nil
        afterScan(knownWords.read()) { [weak self] list, scan in
            guard let self else { return }
            let changed = changedMeetings(among: scan.reviews)
            if !changed.isEmpty {
                isUpdating = true
                for meeting in changed { update(meeting) }
            }
            render(list, scan: scan)
        }
    }

    private func update(_ meeting: MeetingFolder) {
        updatedMeetings.insert(meeting)
        requestUpdate(meeting)
    }

    /// The other meetings with a word that an answer in this window replaced, without the meetings
    /// that this window asked Update Notes for. Not `needsUpdateNotes`, which is too slow for every meeting.
    private func changedMeetings(among reviews: [WordReview]) -> [MeetingFolder] {
        guard !answeredKeys.isEmpty else { return [] }
        return reviews
            .filter { $0.meeting != meeting && !updatedMeetings.contains($0.meeting) && !$0.replaced.isDisjoint(with: answeredKeys) }
            .map(\.meeting)
    }

    func openSummary() {
        error = nil
        if let meeting { viewMeeting(meeting) }
        render(knownWords.read())
    }

    func showNextMeeting() {
        afterScan(knownWords.read()) { [weak self] list, scan in
            guard let self else { return }
            guard let next = scan.reviews.unfinished.first?.meeting else {
                error = nil
                render(list, scan: scan)
                return
            }
            open(next, list, scan: scan)
        }
    }

    /// Runs `step` with the reviews of every done meeting, read with `list`, after the steps of the
    /// earlier actions. The scan checks the meeting on screen when its finished page can still
    /// offer Update Notes.
    private func afterScan(_ list: KnownWordsList,
                           _ step: @escaping @MainActor (KnownWordsList, WordReviewScan) -> Void) {
        scansAsked += 1
        let number = scansAsked
        scanReviews(root(), list, meetingToCheck) { [weak self] scan in
            guard let self, number > stepsTaken else { return }
            waitingSteps[number] = { step(list, scan) }
            while let next = waitingSteps.removeValue(forKey: stepsTaken + 1) {
                stepsTaken += 1
                next()
            }
        }
    }

    func close() {
        stepsTaken = scansAsked
        waitingSteps = [:]
        meeting = nil
        isUpdating = false
        error = nil
        answeredKeys = []
        updatedMeetings = []
        screen = nil
    }

    /// Answers the question with `key` only while it is open. An editor or a second Mysli can close it
    /// after the window showed it; then nothing is written and the window shows the current state.
    /// An answer that leaves no open question asks for Update Notes when the list learned a word of
    /// this meeting, also without ✓, because the summary gets the list. Then it shows the next
    /// meeting with open questions. After the last meeting, the finished page stays when it lists
    /// other meetings that the answers changed; else the window closes.
    private func answer(_ key: String, _ write: (MeetingFolder, WordQuestion) throws -> Void) {
        error = nil
        guard let meeting,
              let question = meeting.wordReview(knownWords: knownWords.read())?.openQuestions.first(where: { $0.key == key })
        else {
            render(knownWords.read())
            return
        }
        do {
            try write(meeting, question)
        } catch {
            self.error = error.localizedDescription
            render(knownWords.read())
            return
        }
        // Read again: the answer can close questions of other meetings too.
        let list = knownWords.read()
        if list.replaces(question.heard) { answeredKeys.insert(question.key) }
        guard let review = meeting.wordReview(knownWords: list), review.isFinished else {
            render(list)
            return
        }
        if review.hasLearnedWords { update(meeting) }
        afterScan(list) { [weak self] list, scan in
            guard let self else { return }
            if let next = scan.reviews.unfinished.first?.meeting {
                open(next, list, scan: scan)
            } else if !changedMeetings(among: scan.reviews).isEmpty {
                isUpdating = review.hasLearnedWords
                render(list, scan: scan)
            } else {
                close()
            }
        }
    }

    /// Update Notes asked in this window ends the offer on the finished page, so the slow check is
    /// left out then.
    private var meetingToCheck: MeetingFolder? {
        meeting.flatMap { updatedMeetings.contains($0) ? nil : $0 }
    }

    /// The finished page counts the other meetings and offers Update Notes only when the meeting
    /// needs it, so without a scan that checked this meeting it waits for one.
    private func render(_ list: KnownWordsList, scan: WordReviewScan? = nil) {
        guard let meeting, let review = meeting.wordReview(knownWords: list) else {
            screen = nil
            return
        }
        guard let question = review.openQuestions.first else {
            guard let scan, scan.meeting == meetingToCheck else {
                afterScan(list) { [weak self] list, scan in self?.render(list, scan: scan) }
                return
            }
            screen = WordReviewScreen(
                page: .finished(.init(meetingTitle: meeting.title,
                                      canUpdateNotes: scan.meeting == meeting && scan.needsUpdateNotes,
                                      isUpdating: isUpdating,
                                      otherMeetings: scan.reviews.unfinished.count,
                                      changedMeetings: changedMeetings(among: scan.reviews).map(\.title))),
                error: error)
            return
        }
        screen = WordReviewScreen(
            page: .question(.init(meetingTitle: meeting.title,
                                  number: (review.questions.firstIndex { $0.key == question.key } ?? 0) + 1,
                                  count: review.questions.count,
                                  heard: question.heard,
                                  place: question.place,
                                  quote: .init(question.quote, around: question.heard),
                                  reason: question.reason,
                                  suggestion: question.suggestion ?? "",
                                  isOrdinary: isOrdinaryWords(question))),
            error: error)
    }

    private func isOrdinaryWords(_ question: WordQuestion) -> Bool {
        OrdinaryWords.areOrdinary(question.heard, kind: question.kind, in: meeting, check: isOrdinary)
    }
}

enum OrdinaryWords {
    /// True when a right word for `heard` is saved without ✓. A name skips the dictionary check,
    /// because a lower-cased short name can be a dictionary word.
    @MainActor
    static func areOrdinary(_ heard: String, kind: WordKind, in meeting: MeetingFolder?,
                            check: @MainActor (String) -> Bool?) -> Bool {
        switch kind {
        case .person, .company, .product: return false
        // Without a dictionary for the language, nothing is ordinary, so the answer keeps its ✓.
        case .term, .other: return withMeeting(meeting) { check(heard) ?? false }
        }
    }

    @MainActor
    private static var activeTranscript: (() -> String?)?

    private static let localesByAutomaticName: [String: Locale] = {
        var map: [String: Locale] = [:]
        for code in WhisperKitTranscriber.supportedLanguageCodes {
            let name = WhisperLanguages.displayName(for: code).lowercased()
            let localeID = code == "jw" ? "jv" : code
            let locale = code == "en" ? MeetingLanguage.defaultLocale : Locale(identifier: localeID)
            map[name] = locale
        }
        return map
    }()

    @MainActor
    static func withTranscript<Result>(_ transcript: @autoclosure @escaping () -> String?,
                                       _ work: () -> Result) -> Result {
        let previous = activeTranscript
        var cached: String??
        activeTranscript = {
            if let cached { return cached }
            let loaded = transcript()
            cached = loaded
            return loaded
        }
        defer { activeTranscript = previous }
        return work()
    }

    @MainActor
    static func withMeeting<Result>(_ meeting: MeetingFolder?, _ work: () -> Result) -> Result {
        withTranscript(meeting.flatMap { (try? $0.read(.transcript)) ?? (try? $0.read(.heardTranscript)) }, work)
    }

    /// Resolves the dictionary locale for `language`, parsing `"Transcript by <Transcriber> in <Language>, chosen by Automatic."`
    /// from `transcript` when `language == .automatic` (falling back to `en-US` when English was chosen).
    static func resolvedLocale(for language: MeetingLanguage, transcript: String? = nil) -> Locale? {
        switch language {
        case .locale(let locale):
            return locale
        case .automatic:
            guard let transcript, let name = automaticLanguageName(in: transcript) else { return nil }
            return localesByAutomaticName[name.lowercased()]
        }
    }

    /// True when every word of the lower-cased phrase is spelled right in the language of the meeting.
    /// Nil when the meeting language is unknown or this Mac has no spelling dictionary for it.
    static func dictionaryCheck(language: @escaping () -> MeetingLanguage,
                                transcript: (@MainActor () -> String?)? = nil) -> @MainActor (String) -> Bool? {
        { phrase in
            let sourceTranscript = transcript?() ?? activeTranscript?()
            guard let locale = resolvedLocale(for: language(), transcript: sourceTranscript) else { return nil }
            let checker = NSSpellChecker.shared
            guard let dictionary = dictionary(for: locale, among: checker.availableLanguages) else { return nil }
            let misspelled = checker.checkSpelling(of: phrase.lowercased(), startingAt: 0, language: dictionary, wrap: false,
                                                   inSpellDocumentWithTag: 0, wordCount: nil)
            return misspelled.location == NSNotFound
        }
    }

    private static func automaticLanguageName(in transcript: String) -> String? {
        let normalized = transcript.replacingOccurrences(of: "\r\n", with: "\n")
        let headerSection: Substring
        if let legend = Transcript.speakerLegend(in: normalized) {
            headerSection = normalized[..<legend.legend.startIndex]
        } else {
            headerSection = normalized[...]
        }
        for line in headerSection.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let match = trimmed.wholeMatch(of: /Transcript by .+ in ([^,\n]+), chosen by Automatic\.(?: Tried first:)?/) {
                return String(match.1).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// "en_US" for en-US when this Mac has it, else "en", else a regional dictionary matching a bare language code.
    private static func dictionary(for locale: Locale, among available: [String]) -> String? {
        guard let language = locale.language.languageCode?.identifier else { return nil }
        let regional = locale.region.map { "\(language)_\($0.identifier)" }
        if let exact = [regional, language].compactMap({ $0 }).first(where: { available.contains($0) }) {
            return exact
        }
        return available.first { $0.hasPrefix("\(language)_") || $0.hasPrefix("\(language)-") }
    }
}
