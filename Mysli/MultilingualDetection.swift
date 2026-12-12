import Foundation

/// Language detection result from Whisper for one audio chunk.
struct LanguageDetection: Equatable, Sendable {
    /// Top Whisper language code reported by the model (e.g. `"en"`, `"fi"`).
    let topLanguage: String
    /// Map of Whisper language code to log probability (`<= 0`).
    let logProbabilities: [String: Float]

    /// The probability of `topLanguage`, or nil when `logProbabilities` does not have it.
    var topProbability: Float? {
        logProbabilities[topLanguage].map { exp($0) }
    }
}

/// Decides when Whisper is sure enough that a slice of remote speech is not in the meeting language.
enum ForeignSpeechGate {
    /// `RealLanguageDetectionProbeTests` measures this limit on real recordings.
    static let minimumProbability: Float = 0.85

    /// The base code of the detected language when it is not the meeting language and its probability
    /// is at least `minimumProbability`, otherwise nil.
    static func foreignLanguage(in detection: LanguageDetection?, meetingLanguage: String) -> String? {
        guard let detection, let probability = detection.topProbability,
              probability >= minimumProbability else { return nil }
        let language = baseCode(detection.topLanguage)
        guard !language.isEmpty, language != baseCode(meetingLanguage) else { return nil }
        return language
    }

    private static func baseCode(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? trimmed
    }
}

/// Chooses the decoding language for an Automatic-mode chunk using the user's ordered
/// shortlist of preferred languages, while still allowing clearly spoken other languages.
enum LanguageShortlistSelector {
    /// Probability threshold an out-of-shortlist language must reach to override the shortlist.
    static let escapeConfidence: Float = 0.85
    /// Minimum probability lead over the best shortlisted language for an out-of-shortlist override.
    static let escapeMargin: Float = 0.20
    /// When two shortlisted languages are within this probability gap, prefer the earlier one in the shortlist.
    static let priorityTieMargin: Float = 0.08

    static func normalizedPreferred(_ codes: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in codes {
            let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !code.isEmpty, seen.insert(code).inserted else { continue }
            result.append(code)
        }
        return result
    }

    static func select(from detection: LanguageDetection, preferred: [String]) -> String {
        let shortlist = normalizedPreferred(preferred)
        guard !shortlist.isEmpty, !detection.logProbabilities.isEmpty else {
            return detection.topLanguage
        }
        let probs: [String: Float] = detection.logProbabilities.mapValues { logProb in
            logProb <= 0 ? exp(logProb) : min(1, logProb)
        }
        let shortlistCandidates: [(code: String, prob: Float)] = shortlist.compactMap { code in
            probs[code].map { (code, $0) }
        }
        guard let bestPreferred = shortlistCandidates.max(by: { $0.prob < $1.prob }) else {
            // WhisperKit's `detectLangauge` returns only the single winning token in `langProbs`.
            // When that winner is outside the shortlist, allow it only if it clears `escapeConfidence`;
            // otherwise fall back to the user's primary preferred language.
            let top = detection.topLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if shortlist.contains(top) { return top }
            if let topProb = probs[top], topProb >= escapeConfidence { return top }
            return shortlist[0]
        }
        let shortlistSet = Set(shortlist)
        if let bestOther = probs.filter({ !shortlistSet.contains($0.key) }).max(by: { $0.value < $1.value }),
           bestOther.value >= escapeConfidence,
           bestOther.value - bestPreferred.prob >= escapeMargin {
            return bestOther.key
        }
        // Apply priority order as a tie-breaker among shortlisted languages close to the top score.
        if let prioritized = shortlistCandidates.first(where: { bestPreferred.prob - $0.prob <= priorityTieMargin }) {
            return prioritized.code
        }
        return bestPreferred.code
    }
}

/// Splits 16 kHz mono PCM samples on speech pauses into utterance-sized chunks for Automatic
/// language detection, so language switches within a 30 s Whisper window get separate chunks.
enum UtteranceChunker {
    static let defaultSampleRate = 16_000
    /// 100 ms energy analysis frames.
    static let frameDuration: TimeInterval = 0.1
    static let defaultSilenceRMSThreshold: Float = 0.003
    /// A pause of at least 0.6 s ends the current utterance once it has enough speech.
    static let defaultPauseDuration: TimeInterval = 0.6
    /// Shorter pauses (0.3 s) can split once an utterance is already long.
    static let softSplitPauseDuration: TimeInterval = 0.3
    /// Utterances shorter than this are merged with an adjacent chunk when they still fit `maxSamples`.
    static let defaultMinChunkDuration: TimeInterval = 2.0
    /// Once a chunk reaches this duration, look for a shorter pause to split cleanly.
    static let defaultSoftMaxDuration: TimeInterval = 12.0

    /// Returns contiguous, non-overlapping ranges covering `0..<samples.count`, each at most `maxSamples`.
    static func chunk(
        _ samples: [Float],
        maxSamples: Int,
        sampleRate: Int = defaultSampleRate,
        silenceRMSThreshold: Float = defaultSilenceRMSThreshold,
        pauseDuration: TimeInterval = defaultPauseDuration,
        minChunkDuration: TimeInterval = defaultMinChunkDuration,
        softMaxDuration: TimeInterval = defaultSoftMaxDuration
    ) -> [Range<Int>] {
        guard !samples.isEmpty, maxSamples > 0 else { return [] }
        let frameSize = max(1, Int((Double(sampleRate) * frameDuration).rounded()))
        let pauseFrames = max(1, Int((pauseDuration / frameDuration).rounded()))
        let softPauseFrames = max(1, Int((softSplitPauseDuration / frameDuration).rounded()))
        let minSamples = Int((Double(sampleRate) * minChunkDuration).rounded())
        let softMaxSamples = min(maxSamples, Int((Double(sampleRate) * softMaxDuration).rounded()))

        let frameCount = (samples.count + frameSize - 1) / frameSize
        var rms = [Float](repeating: 0, count: frameCount)
        for frame in 0..<frameCount {
            let start = frame * frameSize
            let end = min(start + frameSize, samples.count)
            var sum: Float = 0
            for i in start..<end {
                let s = samples[i]
                sum += s * s
            }
            rms[frame] = sqrt(sum / Float(end - start))
        }

        var raw: [Range<Int>] = []
        var chunkStart = 0
        var hasSpeech = false
        var silentRunStart: Int?
        var silentRunFrames = 0

        for frame in 0..<frameCount {
            let frameEnd = min((frame + 1) * frameSize, samples.count)
            let isSilent = rms[frame] < silenceRMSThreshold

            if isSilent {
                if silentRunStart == nil { silentRunStart = frame }
                silentRunFrames += 1
            } else {
                hasSpeech = true
                silentRunStart = nil
                silentRunFrames = 0
            }

            let currentLength = frameEnd - chunkStart
            let neededPause = currentLength >= softMaxSamples ? softPauseFrames : pauseFrames

            if hasSpeech, silentRunFrames >= neededPause, let runStart = silentRunStart {
                // Split in the middle of the silence pause so neither utterance is clipped.
                let splitFrame = runStart + silentRunFrames / 2
                let splitSample = min(splitFrame * frameSize, samples.count)
                if splitSample > chunkStart {
                    raw.append(chunkStart..<splitSample)
                    chunkStart = splitSample
                    hasSpeech = false
                    silentRunStart = nil
                    silentRunFrames = 0
                    continue
                }
            }

            if currentLength >= maxSamples {
                // Hard cap: split at the quietest frame in the second half of this chunk.
                let limitEnd = min(chunkStart + maxSamples, samples.count)
                let searchStartFrame = min(frame, (chunkStart + (limitEnd - chunkStart) / 2) / frameSize)
                let searchEndFrame = min(frameCount - 1, max(searchStartFrame, (limitEnd - 1) / frameSize))
                var quietestFrame = searchEndFrame
                var quietestRMS = Float.infinity
                for candidate in searchStartFrame...searchEndFrame {
                    if rms[candidate] < quietestRMS {
                        quietestRMS = rms[candidate]
                        quietestFrame = candidate
                    }
                }
                let splitSample = min(max(chunkStart + frameSize, (quietestFrame + 1) * frameSize), limitEnd)
                raw.append(chunkStart..<splitSample)
                chunkStart = splitSample
                hasSpeech = false
                silentRunStart = nil
                silentRunFrames = 0
            }
        }

        if chunkStart < samples.count {
            raw.append(chunkStart..<samples.count)
        }

        // Merge tiny chunks (< minSamples) with their neighbor when the combined length fits maxSamples,
        // unless both neighbors are already comfortably sized and merging would cross softMaxSamples.
        var merged: [Range<Int>] = []
        for range in raw {
            if let last = merged.last,
               (range.count < minSamples || last.count < minSamples),
               last.count + range.count <= maxSamples {
                merged[merged.count - 1] = last.lowerBound..<range.upperBound
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
