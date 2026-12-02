import Foundation

struct TeamsSpeakerName: Hashable, Sendable {
    let value: String
    init?(_ raw: String) {
        guard !raw.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }),
              !raw.unicodeScalars.contains(where: { "*[]\\`<>".unicodeScalars.contains($0) }) else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = value.lowercased()
        guard !value.isEmpty, value.count <= 80, value.utf8.count <= 256,
              folded != "me", folded != "them",
              folded.wholeMatch(of: #/room\s+[0-9]+/#) == nil else { return nil }
        self.value = value
    }
}

struct TeamsSpeakerObservation: Equatable, Sendable {
    let began: HostTime
    let ended: HostTime
    let sequence: Int
    let sourceID: String?
    let result: TeamsScanResult
    let nodes: Int

    var speaker: TeamsSpeakerName? { result.speaker }
    fileprivate var hasFiniteTimes: Bool { began.seconds.isFinite && ended.seconds.isFinite }
}

struct TeamsSpeakerHistory {
    private struct Entry {
        let sample: TeamsSpeakerObservation
        let runID: UUID
    }

    private var entries: [Entry] = []
    private var projectedClock: RecordingClock?
    private var projectedCount = 0
    private var liveProjection = Projection()
    let capacity: Int

    init(capacity: Int = 36_000) {
        self.capacity = capacity
    }

    mutating func append(_ sample: TeamsSpeakerObservation, runID: UUID) -> Bool {
        guard entries.count < capacity else { return false }
        entries.append(Entry(sample: sample, runID: runID))
        return entries.count < capacity
    }

    private var timedScans: [TeamsSpeakerObservation] { entries.map(\.sample).filter(\.hasFiniteTimes) }

    var scansSoFar: TeamsScanSummary { TeamsScanSummary(timedScans) }

    /// `changedFrom` is the file position from which the evidence differs from the last call's.
    /// Nil when nothing changed, minus infinity after a clock change.
    mutating func evidenceSoFar(clock: RecordingClock) -> (evidence: TeamsSpeakerEvidence, changedFrom: Double?) {
        // A pause or resume can change the mapping of a scan that straddles its boundary.
        let reset = projectedClock != clock
        if reset {
            projectedClock = clock
            projectedCount = 0
            liveProjection = Projection()
        }
        guard clock.origin.seconds.isFinite else { return (.empty, reset ? -Double.infinity : nil) }
        let known = liveProjection.claims.count
        for entry in entries.dropFirst(projectedCount) { liveProjection.add(entry, clock: clock) }
        projectedCount = entries.count
        // New scans only add claims after the old ones.
        let changedFrom = reset ? -Double.infinity : liveProjection.claims.dropFirst(known).first?.start
        return (liveProjection.evidence(scans: .empty), changedFrom)
    }

    func finish(clock: RecordingClock, endingAt stop: HostTime) -> TeamsSpeakerEvidence {
        guard stop.seconds.isFinite, clock.origin.seconds.isFinite else { return .empty }
        func beforeStop(_ sample: TeamsSpeakerObservation) -> Bool { sample.began <= stop && sample.ended <= stop }
        var projection = Projection()
        // A scan without finite times claims nothing, but it ends the run of continuous scans.
        for entry in entries where !entry.sample.hasFiniteTimes || beforeStop(entry.sample) {
            projection.add(entry, clock: clock)
        }
        return projection.evidence(scans: TeamsScanSummary(timedScans.filter(beforeStop)))
    }

    private struct Projection {
        /// What valid scans and the time between continuous scans claim. Ordered, without overlaps.
        /// Invalid scans and unknown results claim nothing.
        private(set) var claims: [SpeakerSpan] = []
        private var previous: Entry?
        private var latestEnd = -Double.infinity

        mutating func add(_ entry: Entry, clock: RecordingClock) {
            let sample = entry.sample
            guard sample.hasFiniteTimes else {
                previous = nil
                return
            }
            let ordered = sample.began.seconds >= latestEnd
            latestEnd = max(latestEnd, sample.began.seconds, sample.ended.seconds)
            guard ordered, sample.sequence >= 0, sample.sourceID?.isEmpty == false,
                  let scan = clock.fileIntervalInOneRun(from: sample.began, to: sample.ended) else {
                previous = nil
                return
            }
            let claim = Claim(sample.result)
            if let earlier = previous,
               earlier.runID == entry.runID,
               earlier.sample.sourceID == sample.sourceID,
               earlier.sample.sequence < Int.max,
               sample.sequence == earlier.sample.sequence + 1,
               sample.began <= earlier.sample.ended + TeamsNameRule.maxScanGap,
               let gap = clock.fileIntervalInOneRun(from: earlier.sample.ended, to: sample.began) {
                let earlierClaim = Claim(earlier.sample.result)
                if earlierClaim == claim {
                    append(gap.start, gap.end, claim)
                } else {
                    let middle = (gap.start + gap.end) / 2
                    append(gap.start, middle, earlierClaim)
                    append(middle, gap.end, claim)
                }
            }
            append(scan.start, scan.end, claim)
            previous = entry
        }

        func evidence(scans: TeamsScanSummary) -> TeamsSpeakerEvidence {
            TeamsSpeakerEvidence(claims: claims, scans: scans)
        }

        private mutating func append(_ start: Double, _ end: Double, _ claim: Claim?) {
            guard let claim, end > start else { return }
            claims.append(SpeakerSpan(start: start, end: end, claim: claim))
        }
    }
}

enum TeamsNameVerdict: Equatable, Sendable {
    case named(TeamsSpeakerName)
    case unnamed(TeamsUnnamedReason)

    var name: TeamsSpeakerName? {
        guard case .named(let name) = self else { return nil }
        return name
    }
}

/// Why a segment got no Teams name, in the order the rule checks. Never holds a name, so a log can show it.
enum TeamsUnnamedReason: String, CaseIterable, Sendable {
    /// Also a segment without valid times.
    case noNameTime
    case tie
    case belowWinningShare
    case secondName
    case belowMinimumShare
}

/// The limits that decide whether a transcript segment gets a Teams name. Time of a shared scan counts for each
/// name in it toward the winning share only, so it never gives a name alone and never counts as a second name.
private enum TeamsNameRule {
    /// Silence is not judged, so this share also caps unknown time at the rest of the judged time.
    /// No separate limit for unknown time is needed.
    static let winningShare = 0.70
    static let secondNameShare = 0.15
    /// Of the whole segment, so a segment of nearly all silence does not get a name from one short flash.
    static let minimumNamedShare = 0.25
    static let maxScanGap: TimeInterval = 0.750
}

struct TeamsSpeakerEvidence: Equatable, Sendable {
    static let empty = Self(claims: [], scans: .empty)
    fileprivate let claims: [SpeakerSpan]
    let scans: TeamsScanSummary

    func verdict(for segment: TranscriptSegment) -> TeamsNameVerdict {
        guard segment.start.isFinite, segment.end.isFinite, segment.start >= 0,
              segment.end > segment.start else { return .unnamed(.noNameTime) }
        var solo: [TeamsSpeakerName: Double] = [:]
        var shared: [TeamsSpeakerName: Double] = [:]
        var silence: Double = 0
        var index = firstEnding(atOrAfter: segment.start)
        while index < claims.count, claims[index].start < segment.end {
            let time = min(claims[index].end, segment.end) - max(claims[index].start, segment.start)
            switch claims[index].claim {
            case .name(let name): solo[name, default: 0] += time
            case .shared(let names): for name in names { shared[name, default: 0] += time }
            case .silence: silence += time
            }
            index += 1
        }
        let total = solo.merging(shared, uniquingKeysWith: +)
        guard let most = total.values.max(), most > 0 else { return .unnamed(.noNameTime) }
        let leaders = total.filter { $0.value == most }.keys
        guard leaders.count == 1, let winner = leaders.first else { return .unnamed(.tie) }

        let length = segment.end - segment.start
        // Time that no silence claims is judged: named, shared, and unknown time, also time that no scan claims.
        let judged = length - silence
        let secondSolo = solo.filter { $0.key != winner }.values.max() ?? 0
        guard most >= TeamsNameRule.winningShare * judged else { return .unnamed(.belowWinningShare) }
        guard secondSolo <= TeamsNameRule.secondNameShare * judged else { return .unnamed(.secondName) }
        guard solo[winner, default: 0] >= TeamsNameRule.minimumNamedShare * length else {
            return .unnamed(.belowMinimumShare)
        }
        return .named(winner)
    }

    private func firstEnding(atOrAfter time: Double) -> Int {
        var low = 0
        var high = claims.count
        while low < high {
            let middle = low + (high - low) / 2
            if claims[middle].end < time { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

fileprivate enum Claim: Equatable, Sendable {
    case name(TeamsSpeakerName)
    case shared(Set<TeamsSpeakerName>)
    case silence

    /// Nil for a result that leaves the speaker unknown.
    init?(_ result: TeamsScanResult) {
        switch result {
        case .named(let name): self = .name(name)
        case .shared(let names): self = .shared(names)
        // Each short stop between sentences gives silence, and a segment from the Mac audio track is remote speech,
        // so the user's own speaking border says nothing against a remote name.
        case .unnamed(let reason) where reason.isSilence: self = .silence
        case .unnamed: return nil
        }
    }
}

fileprivate struct SpeakerSpan: Equatable, Sendable {
    let start: Double
    let end: Double
    let claim: Claim
}
