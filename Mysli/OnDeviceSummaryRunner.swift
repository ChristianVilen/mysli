import Foundation

struct OnDeviceSummaryInput: Sendable {
    let transcript: String
    let knownWords: RelevantKnownWords
    let context: String?
    let knowledgeBaseContext: String?
    let typedNotes: String
    let style: SummaryStyle
    let summaryLanguage: SummaryLanguage
    let previousActionItems: [CarriedOverActionItem]
}

/// Summarizes a meeting with the on-device Apple Intelligence model.
///
/// Uses a single request when the complete input fits inside `model.contextSize`, and otherwise splits
/// the transcript on line boundaries, summarizes each part in a fresh session, recursively reduces part
/// notes when needed, and combines everything into `summary.md` in the requested style and language.
/// Never falls back to any other provider and honors task cancellation between every model call.
struct OnDeviceSummaryRunner: Sendable {
    enum Outcome: Equatable, Sendable {
        case written(String)
        case emptyOutput
        case failed(OnDeviceModelError)
        case cancelled
    }

    /// Measured on macOS 27.3 with `SystemLanguageModel.tokenCount(for:)`:
    /// - Session instructions + framing overhead is ~95 tokens; 160 leaves safe headroom.
    /// - Timestamped English transcripts average ~3.31 UTF-8 bytes/token; Finnish averages ~2.68 bytes/token.
    ///   Estimating at 2.5 UTF-8 bytes/token stays conservative across Latin and non-ASCII scripts,
    ///   and runtime `contextWindowExceeded` retries split further if the real tokenizer is denser.
    static let framingOverheadTokens = 160
    static let minimumContextSize = 1024
    static let minimumSplittableBytes = 256
    private static let maxSplitDepth = 6
    private static let maxReduceRounds = 4

    private let model: any OnDeviceLanguageModeling

    init(model: any OnDeviceLanguageModeling) {
        self.model = model
    }

    static func estimatedTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return (text.utf8.count * 2 + 4) / 5
    }

    static func mapOutputReserve(for contextSize: Int) -> Int {
        min(900, max(512, contextSize / 4))
    }

    static func finalOutputReserve(for contextSize: Int) -> Int {
        min(1600, max(768, contextSize * 3 / 10))
    }

    /// Splits `text` into non-empty chunks each estimated at or below `maxTokens`, preferring newline
    /// boundaries and falling back to whitespace / UTF-8 character boundaries for oversized lines.
    static func splitText(_ text: String, maxTokens: Int) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let limit = max(64, maxTokens)
        if estimatedTokens(for: trimmed) <= limit { return [trimmed] }

        let lines = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var chunks: [String] = []
        var current = ""

        func flushCurrent() {
            let clean = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { chunks.append(clean) }
            current = ""
        }

        for line in lines {
            if estimatedTokens(for: line) > limit {
                flushCurrent()
                chunks.append(contentsOf: splitOversizedLine(line, maxBytes: max(128, (limit * 5) / 2)))
                continue
            }
            let candidate = current.isEmpty ? line : current + "\n" + line
            if estimatedTokens(for: candidate) <= limit {
                current = candidate
            } else {
                flushCurrent()
                current = line
            }
        }
        flushCurrent()
        return chunks
    }

    private static func splitOversizedLine(_ line: String, maxBytes: Int) -> [String] {
        var parts: [String] = []
        var start = line.startIndex

        while start < line.endIndex {
            let cut = boundaryIndex(in: line, from: start, maxBytes: maxBytes)
            let piece = line[start..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { parts.append(piece) }
            start = cut
            while start < line.endIndex, line[start].isWhitespace {
                start = line.index(after: start)
            }
        }
        return parts
    }

    private static func boundaryIndex(in text: String, from start: String.Index, maxBytes: Int) -> String.Index {
        var end = start
        var lastWhitespace: String.Index?
        var byteCount = 0
        while end < text.endIndex {
            let next = text.index(after: end)
            let charBytes = text[end..<next].utf8.count
            if byteCount + charBytes > maxBytes, end > start { break }
            byteCount += charBytes
            if text[end].isWhitespace { lastWhitespace = end }
            end = next
        }
        if end < text.endIndex, let ws = lastWhitespace, ws > start { return ws }
        return end
    }

    static func splitInHalf(_ text: String) -> (String, String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count >= minimumSplittableBytes else { return nil }
        let halfBytes = trimmed.utf8.count / 2
        let lines = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        if lines.count >= 2 {
            var accumulated = 0
            var splitIndex = 1
            for index in 1..<lines.count {
                accumulated += lines[index - 1].utf8.count + 1
                if accumulated >= halfBytes {
                    splitIndex = index
                    break
                }
            }
            let left = lines[..<splitIndex].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let right = lines[splitIndex...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty, !right.isEmpty { return (left, right) }
        }
        let cut = boundaryIndex(in: trimmed, from: trimmed.startIndex, maxBytes: halfBytes)
        guard cut > trimmed.startIndex, cut < trimmed.endIndex else { return nil }
        let left = trimmed[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
        let right = trimmed[cut...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty, !right.isEmpty else { return nil }
        return (left, right)
    }

    @concurrent
    func summarize(_ input: OnDeviceSummaryInput) async -> Outcome {
        do {
            try Task.checkCancellation()
            guard model.isAvailable else { return .failed(.unavailable) }
            let contextSize = model.contextSize
            guard contextSize >= Self.minimumContextSize else { return .failed(.contextWindowExceeded) }

            let trimmedNotes = input.typedNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalInstructions = OnDeviceSummaryPrompt.finalInstructions(
                hasNotes: !trimmedNotes.isEmpty,
                style: input.style,
                summaryLanguage: input.summaryLanguage
            )
            let singlePrompt = OnDeviceSummaryPrompt.singlePassPrompt(input)
            let singleInputBudget = contextSize - Self.framingOverheadTokens - Self.finalOutputReserve(for: contextSize)
            var effectiveContext = contextSize

            if Self.estimatedTokens(for: finalInstructions) + Self.estimatedTokens(for: singlePrompt) <= singleInputBudget {
                do {
                    let reply = try await ask(instructions: finalInstructions, prompt: singlePrompt)
                    return cleanedFinalOutcome(reply)
                } catch OnDeviceModelError.contextWindowExceeded {
                    // Real tokenizer was denser than estimated; fall through to split-and-combine with tighter budget.
                    effectiveContext = max(Self.minimumContextSize, (contextSize * 3) / 4)
                }
            }

            let raw = try await summarizeSplit(input, trimmedNotes: trimmedNotes,
                                               finalInstructions: finalInstructions,
                                               effectiveContext: effectiveContext)
            return cleanedFinalOutcome(raw)
        } catch is CancellationError {
            return .cancelled
        } catch let error as OnDeviceModelError {
            return Task.isCancelled ? .cancelled : .failed(error)
        } catch {
            return Task.isCancelled ? .cancelled : .failed(.failed)
        }
    }

    private func summarizeSplit(_ input: OnDeviceSummaryInput,
                                trimmedNotes: String,
                                finalInstructions: String,
                                effectiveContext: Int) async throws -> String {
        try Task.checkCancellation()

        let finalInputBudget = effectiveContext
            - Self.framingOverheadTokens
            - Self.finalOutputReserve(for: effectiveContext)
            - Self.estimatedTokens(for: finalInstructions)
        guard finalInputBudget >= 256 else { throw OnDeviceModelError.contextWindowExceeded }

        let transcriptTrimmed = input.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        var partNotes: [String] = []
        if !transcriptTrimmed.isEmpty {
            partNotes = try await summarizeTranscriptParts(
                transcriptTrimmed,
                knownWords: input.knownWords,
                previousActionItems: input.previousActionItems,
                effectiveContext: effectiveContext
            )
        }

        let combineBaseOverhead = 140
        let fixedExtrasTokens = Self.estimatedTokens(for: OnDeviceSummaryPrompt.previousActionItemsBlock(input.previousActionItems) ?? "")
            + Self.estimatedTokens(for: OnDeviceSummaryPrompt.knownWordsBlock(input.knownWords) ?? "")
        let flexibleBudget = max(0, finalInputBudget - combineBaseOverhead - fixedExtrasTokens)

        var fittedNotes = trimmedNotes
        let notesCap = max(160, (flexibleBudget * 35) / 100)
        if !trimmedNotes.isEmpty, Self.estimatedTokens(for: trimmedNotes) > notesCap {
            fittedNotes = try await condenseText(trimmedNotes, kind: .typedNotes,
                                                 targetTokens: notesCap, effectiveContext: effectiveContext)
        }

        let notesTokens = Self.estimatedTokens(for: fittedNotes)
        let partNotesBudget = max(160, flexibleBudget - notesTokens)
        if !partNotes.isEmpty {
            partNotes = try await reducePartNotes(partNotes, targetTokens: partNotesBudget,
                                                  effectiveContext: effectiveContext)
        }

        let usedByPrimary = notesTokens + Self.estimatedTokens(for: OnDeviceSummaryPrompt.partNotesBlock(partNotes))
        var remainingForBackground = max(0, flexibleBudget - usedByPrimary)

        let rawContext = nonEmpty(input.context)
        let rawKB = nonEmpty(input.knowledgeBaseContext)
        var fittedContext: String?
        if let rawContext, remainingForBackground >= 100 {
            let share = rawKB != nil ? remainingForBackground / 2 : remainingForBackground
            fittedContext = try await fitBackground(rawContext, kind: .meetingBackground,
                                                    maxTokens: share, effectiveContext: effectiveContext)
            remainingForBackground = max(0, remainingForBackground - Self.estimatedTokens(for: fittedContext ?? ""))
        }
        var fittedKB: String?
        if let rawKB, remainingForBackground >= 100 {
            fittedKB = try await fitBackground(rawKB, kind: .knowledgeBase,
                                               maxTokens: remainingForBackground, effectiveContext: effectiveContext)
        }

        return try await combineWithRetry(
            partNotes: partNotes,
            knownWords: input.knownWords,
            context: fittedContext,
            knowledgeBaseContext: fittedKB,
            typedNotes: fittedNotes,
            previousActionItems: input.previousActionItems,
            finalInstructions: finalInstructions,
            partNotesBudget: partNotesBudget,
            effectiveContext: effectiveContext
        )
    }

    private func combineWithRetry(partNotes: [String],
                                  knownWords: RelevantKnownWords,
                                  context: String?,
                                  knowledgeBaseContext: String?,
                                  typedNotes: String,
                                  previousActionItems: [CarriedOverActionItem],
                                  finalInstructions: String,
                                  partNotesBudget: Int,
                                  effectiveContext: Int) async throws -> String {
        var currentParts = partNotes
        var currentContext = context
        var currentKB = knowledgeBaseContext
        var reducedOnOverflow = false

        while true {
            try Task.checkCancellation()
            let prompt = OnDeviceSummaryPrompt.combinePrompt(
                partNotes: currentParts,
                knownWords: knownWords,
                context: currentContext,
                knowledgeBaseContext: currentKB,
                typedNotes: typedNotes,
                previousActionItems: previousActionItems
            )
            do {
                return try await ask(instructions: finalInstructions, prompt: prompt)
            } catch OnDeviceModelError.contextWindowExceeded {
                if currentKB != nil {
                    currentKB = nil
                } else if currentContext != nil {
                    currentContext = nil
                } else if !reducedOnOverflow, !currentParts.isEmpty {
                    reducedOnOverflow = true
                    currentParts = try await reducePartNotes(
                        currentParts,
                        targetTokens: max(128, (partNotesBudget * 2) / 3),
                        effectiveContext: max(Self.minimumContextSize, (effectiveContext * 3) / 4),
                        forceSinglePass: true
                    )
                } else {
                    throw OnDeviceModelError.contextWindowExceeded
                }
            }
        }
    }

    private func summarizeTranscriptParts(_ transcript: String,
                                          knownWords: RelevantKnownWords,
                                          previousActionItems: [CarriedOverActionItem],
                                          effectiveContext: Int) async throws -> [String] {
        let mapInstructions = OnDeviceSummaryPrompt.mapInstructions
        let knownWordsText = OnDeviceSummaryPrompt.knownWordsBlock(knownWords) ?? ""
        let previousBlock = OnDeviceSummaryPrompt.mapPreviousActionItemsBlock(previousActionItems) ?? ""
        let baseBudget = effectiveContext
            - Self.framingOverheadTokens
            - Self.mapOutputReserve(for: effectiveContext)
            - Self.estimatedTokens(for: mapInstructions)
            - 40

        let includePrevious = !previousBlock.isEmpty && Self.estimatedTokens(for: previousBlock) <= baseBudget / 5
        let includeKnownWords = !knownWordsText.isEmpty && Self.estimatedTokens(for: knownWordsText) <= baseBudget / 5
        let chunkBudget = baseBudget
            - (includePrevious ? Self.estimatedTokens(for: previousBlock) : 0)
            - (includeKnownWords ? Self.estimatedTokens(for: knownWordsText) : 0)
        guard chunkBudget >= 128 else { throw OnDeviceModelError.contextWindowExceeded }

        let chunks = Self.splitText(transcript, maxTokens: chunkBudget)
        let extras = [
            includeKnownWords ? knownWordsText : nil,
            includePrevious ? previousBlock : nil,
        ].compactMap { $0 }.joined(separator: "\n\n")

        var results: [String] = []
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            results += try await summarizeChunk(chunk, partLabel: "Part \(index + 1) of \(chunks.count)",
                                                extras: extras, instructions: mapInstructions, depth: 0)
        }
        return results
    }

    private func summarizeChunk(_ chunk: String, partLabel: String, extras: String,
                                instructions: String, depth: Int) async throws -> [String] {
        try Task.checkCancellation()
        let prompt = OnDeviceSummaryPrompt.mapPrompt(partLabel: partLabel, extras: extras, transcriptPart: chunk)
        do {
            let trimmed = try await ask(instructions: instructions, prompt: prompt)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        } catch OnDeviceModelError.contextWindowExceeded {
            guard depth < Self.maxSplitDepth, let (left, right) = Self.splitInHalf(chunk) else {
                throw OnDeviceModelError.contextWindowExceeded
            }
            let leftNotes = try await summarizeChunk(left, partLabel: "\(partLabel)a",
                                                     extras: extras, instructions: instructions, depth: depth + 1)
            let rightNotes = try await summarizeChunk(right, partLabel: "\(partLabel)b",
                                                      extras: extras, instructions: instructions, depth: depth + 1)
            return leftNotes + rightNotes
        }
    }

    private func reducePartNotes(_ notes: [String], targetTokens: Int,
                                 effectiveContext: Int, forceSinglePass: Bool = false) async throws -> [String] {
        var current = notes
        let instructions = OnDeviceSummaryPrompt.reduceInstructions
        let batchBudget = effectiveContext
            - Self.framingOverheadTokens
            - Self.mapOutputReserve(for: effectiveContext)
            - Self.estimatedTokens(for: instructions)
            - 60
        guard batchBudget >= 160 else { throw OnDeviceModelError.contextWindowExceeded }

        for round in 0..<Self.maxReduceRounds {
            let joinedTokens = Self.estimatedTokens(for: OnDeviceSummaryPrompt.partNotesBlock(current))
            if (!forceSinglePass || round > 0), joinedTokens <= targetTokens { return current }
            try Task.checkCancellation()

            var next: [String] = []
            for batch in groupNotes(current, maxTokens: batchBudget) {
                try Task.checkCancellation()
                if batch.count == 1, Self.estimatedTokens(for: batch[0]) <= targetTokens, !forceSinglePass {
                    next.append(batch[0])
                    continue
                }
                next += try await reduceBatch(batch, instructions: instructions)
            }
            if next.isEmpty { return [] }
            let nextTokens = Self.estimatedTokens(for: OnDeviceSummaryPrompt.partNotesBlock(next))
            current = next
            if nextTokens <= targetTokens || nextTokens >= (joinedTokens * 9) / 10 { break }
        }
        return current
    }

    private func reduceBatch(_ batch: [String], instructions: String) async throws -> [String] {
        do {
            let trimmed = try await ask(instructions: instructions,
                                        prompt: OnDeviceSummaryPrompt.reducePrompt(partNotes: batch))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        } catch OnDeviceModelError.contextWindowExceeded where batch.count >= 2 {
            let mid = batch.count / 2
            var out: [String] = []
            for sub in [Array(batch[..<mid]), Array(batch[mid...])] {
                let trimmed = try await ask(instructions: instructions,
                                            prompt: OnDeviceSummaryPrompt.reducePrompt(partNotes: sub))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { out.append(trimmed) }
            }
            return out
        }
    }

    private func groupNotes(_ notes: [String], maxTokens: Int) -> [[String]] {
        var batches: [[String]] = []
        var current: [String] = []
        var currentTokens = 0
        for note in notes {
            let noteTokens = Self.estimatedTokens(for: note) + 12
            if !current.isEmpty, currentTokens + noteTokens > maxTokens {
                batches.append(current)
                current = [note]
                currentTokens = noteTokens
            } else {
                current.append(note)
                currentTokens += noteTokens
            }
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    private func fitBackground(_ text: String, kind: OnDeviceSummaryPrompt.CondenseKind,
                               maxTokens: Int, effectiveContext: Int) async throws -> String? {
        if Self.estimatedTokens(for: text) <= maxTokens { return text }
        let condensed = try await condenseText(text, kind: kind, targetTokens: maxTokens, effectiveContext: effectiveContext)
        let bounded = Self.truncateToTokenLimit(condensed, maxTokens: maxTokens)
        return bounded.isEmpty ? nil : bounded
    }

    private func condenseText(_ text: String, kind: OnDeviceSummaryPrompt.CondenseKind,
                              targetTokens: Int, effectiveContext: Int) async throws -> String {
        let instructions = OnDeviceSummaryPrompt.condenseInstructions(for: kind)
        let chunkBudget = effectiveContext
            - Self.framingOverheadTokens
            - Self.mapOutputReserve(for: effectiveContext)
            - Self.estimatedTokens(for: instructions)
            - 60
        guard chunkBudget >= 128 else { return Self.truncateToTokenLimit(text, maxTokens: targetTokens) }

        let chunks = Self.splitText(text, maxTokens: chunkBudget)
        var outputs: [String] = []
        for chunk in chunks {
            try Task.checkCancellation()
            let prompt = OnDeviceSummaryPrompt.condensePrompt(text: chunk, kind: kind)
            do {
                let trimmed = try await ask(instructions: instructions, prompt: prompt)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { outputs.append(trimmed) }
            } catch OnDeviceModelError.contextWindowExceeded {
                let fallback = Self.truncateToTokenLimit(chunk, maxTokens: max(64, targetTokens / max(1, chunks.count)))
                if !fallback.isEmpty { outputs.append(fallback) }
            }
        }
        return Self.truncateToTokenLimit(outputs.joined(separator: "\n\n"), maxTokens: targetTokens)
    }

    private func ask(instructions: String, prompt: String) async throws -> String {
        try Task.checkCancellation()
        let reply = try await model.respond(instructions: instructions, prompt: prompt)
        try Task.checkCancellation()
        return reply
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func truncateToTokenLimit(_ text: String, maxTokens: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard estimatedTokens(for: trimmed) > maxTokens else { return trimmed }
        return splitText(trimmed, maxTokens: maxTokens).first ?? ""
    }

    private func cleanedFinalOutcome(_ raw: String) -> Outcome {
        let cleaned = Self.cleanSummaryMarkdown(raw)
        return cleaned.isEmpty ? .emptyOutput : .written(cleaned)
    }

    /// Removes a generic leading `# Title` line (since `SummaryDocument.markdown` adds `# <Meeting Title>`)
    /// and strips any stray `(Teams)` suffix inside checklist action-item owners.
    static func cleanSummaryMarkdown(_ raw: String) -> String {
        var lines = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)
        if let first = lines.first?.trimmingCharacters(in: .whitespaces),
           first.hasPrefix("# "), !first.hasPrefix("##"),
           lines.dropFirst().contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            lines.removeFirst()
            while let next = lines.first, next.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeFirst()
            }
        }
        let cleaned = lines.map { line -> String in
            line.replacing(/^([ \t]*[-*+][ \t]+\[[ xX]\][ \t]+(?:\*\*)?[^:\n]+?)[ \t]+\(Teams\)((?:\*\*)?:[ \t]+)/) { match in
                "\(match.1)\(match.2)"
            }
        }.joined(separator: "\n")
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
