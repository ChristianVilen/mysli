import XCTest
@testable import Mysli

final class TeamsScanDiagnosticsTests: XCTestCase {
    private let ada = TeamsSpeakerName("Ada")!

    private func scan(_ time: Double, _ result: TeamsScanResult, took duration: Double = 0.01,
                      nodes: Int = 5) -> TeamsSpeakerObservation {
        TeamsSpeakerObservation(began: HostTime(seconds: time), ended: HostTime(seconds: time + duration),
                                sequence: Int(time * 10), sourceID: "call", result: result, nodes: nodes)
    }

    private func summary(_ results: [TeamsScanResult]) -> TeamsScanSummary {
        TeamsScanSummary(results.enumerated().map { scan(Double($0.offset), $0.element) })
    }

    private func lines(remote: Int, named: Int = 0) -> [TranscriptLine] {
        (0..<remote).map { TranscriptLine(speaker: $0 < named ? .teams(ada) : .them, start: Double($0), text: "Hi") }
            + [TranscriptLine(speaker: .me, start: 99, text: "Hello")]
    }

    private func speech(_ start: Double, _ end: Double,
                        _ attribution: Transcript.ResolvedSpeech.Attribution) -> Transcript.ResolvedSpeech {
        Transcript.ResolvedSpeech(segment: TranscriptSegment(start: start, end: end, text: "Hi"), attribution: attribution)
    }

    func testSummaryCountsReasonsTimesAndNodes() {
        let summary = TeamsScanSummary([
            scan(0, .named(ada), took: 0.010, nodes: 40),
            scan(1, .unnamed(.deadline), took: 0.150, nodes: 498),
            scan(2, .unnamed(.noMeetingWindow), took: 0.020, nodes: 12),
            scan(3, .unnamed(.noMeetingWindow), took: 0.030, nodes: 12),
            scan(4, .shared([ada, TeamsSpeakerName("Grace")!]), took: 0.025, nodes: 60),
            scan(5, .unnamed(.deadline), took: 0.250, nodes: 301)
        ])
        XCTAssertEqual(summary.scans, 6)
        XCTAssertEqual(summary.named, 1)
        XCTAssertEqual(summary.shared, 1)
        XCTAssertEqual(summary.reasons, [.deadline: 2, .noMeetingWindow: 2])
        XCTAssertEqual(summary.medianScanTime, 0.0275, accuracy: 1e-9)
        XCTAssertEqual(summary.longestScanTime, 0.250, accuracy: 1e-9)
        XCTAssertEqual(summary.largestNodeCount, 498)
        XCTAssertEqual(summary.deadlineNodes, TeamsScanSummary.NodeCounts(median: 399, largest: 498))
        XCTAssertEqual(TeamsScanSummary([]), .empty)
        XCTAssertNil(TeamsScanSummary.empty.deadlineNodes)
    }

    func testHistoryCountsOnlyTheScansBeforeStop() {
        var history = TeamsSpeakerHistory()
        let run = UUID()
        for sample in [scan(100, .named(ada)), scan(100.3, .unnamed(.noTeamsApp)), scan(130, .named(ada))] {
            _ = history.append(sample, runID: run)
        }
        let evidence = history.finish(clock: RecordingClock(origin: HostTime(seconds: 100)),
                                      endingAt: HostTime(seconds: 120))
        XCTAssertEqual(evidence.scans.scans, 2)
        XCTAssertEqual(evidence.scans.reasons, [.noTeamsApp: 1])
        XCTAssertEqual(TeamsSpeakerEvidence.empty.scans, .empty)
    }

    func testStopLineHasCountsAndTimesButNoName() {
        let summary = TeamsScanSummary([
            scan(0, .named(ada), took: 0.010, nodes: 40),
            scan(1, .unnamed(.axError(-25204)), took: 0.150, nodes: 498),
            scan(2, .unnamed(.noMeetingWindow), took: 0.020, nodes: 12),
            scan(3, .unnamed(.noMeetingWindow), took: 0.030, nodes: 12),
            scan(4, .unnamed(.scanLimit(.nodes)), took: 0.040, nodes: 12)
        ])
        XCTAssertEqual(summary.stopLine.text,
                       "Teams speaker names at Stop. Scans: 5, named: 1, shared: 0. "
                       + "Reasons: noMeetingWindow 2, scanLimit(nodes) 1, axError(-25204) 1. "
                       + "Scan time: median 0.030 s, longest 0.150 s. Largest node count: 498.")
        XCTAssertEqual(summary.soFarLine.text,
                       "Teams speaker names so far. Scans: 5, named: 1, shared: 0. "
                       + "Reasons: noMeetingWindow 2, scanLimit(nodes) 1, axError(-25204) 1. "
                       + "Scan time: median 0.030 s, longest 0.150 s. Largest node count: 498.")
        XCTAssertEqual(TeamsScanSummary.empty.stopLine.text,
                       "Teams speaker names at Stop. Scans: 0, named: 0, shared: 0. Reasons: none. "
                       + "Scan time: median 0.000 s, longest 0.000 s. Largest node count: 0.")
    }

    func testMergeLineCountsRemoteLinesOnlyWhenTheFeatureScanned() {
        let unnamed = TeamsUnnamedSegments([speech(1, 2, .teams(.unnamed(.tie)))])
        XCTAssertEqual(summary([.named(ada)]).mergeLine(for: lines(remote: 3, named: 1), unnamed: unnamed)?.text,
                       "Teams speaker names: 1 of 3 remote lines named. Unnamed remote segments: 1 of 1 "
                       + "(noNameTime 0, tie 1, belowWinningShare 0, secondName 0, belowMinimumShare 0, overlapping 0). "
                       + "Shorter than 2 s: 1. Between two segments with the same name: 0.")
        XCTAssertNil(TeamsScanSummary.empty.mergeLine(for: lines(remote: 3), unnamed: unnamed))
    }

    func testUnnamedSegmentsCountReasonsShortSegmentsAndGapsInsideOneName() {
        let grace = TeamsSpeakerName("Grace")!
        let counts = TeamsUnnamedSegments([
            speech(0, 3, .teams(.named(ada))),
            speech(3, 4, .teams(.unnamed(.belowWinningShare))),
            speech(4, 7, .teams(.named(ada))),
            speech(7, 10, .teams(.unnamed(.secondName))),
            speech(10, 13, .teams(.named(grace))),
            speech(13, 14.5, .fixed(.them)),
            speech(14, 18, .fixed(.them))
        ])
        XCTAssertEqual(counts.all, 7)
        XCTAssertEqual(counts.unnamed, 4)
        XCTAssertEqual(counts.reasons, [.belowWinningShare: 1, .secondName: 1])
        XCTAssertEqual(counts.overlapping, 2)
        XCTAssertEqual(counts.short, 2)
        XCTAssertEqual(counts.betweenOneName, 1)
    }

    func testChangeLinesGoOutAtMostOnceEveryTwoSeconds() {
        var tally = TeamsScanTally()
        let steps: [(Double, TeamsScanResult, String?)] = [
            (0.0, .unnamed(.noMeetingWindow), "Teams scan result: noMeetingWindow (first scan)."),
            (0.3, .unnamed(.noMeetingWindow), nil),
            (2.5, .named(ada), "Teams scan result: noMeetingWindow → named."),
            (2.8, .unnamed(.noHighlightedTile), nil),
            (3.1, .named(ada), nil),
            (3.4, .unnamed(.noHighlightedTile), nil),
            (4.5, .unnamed(.noHighlightedTile), "Teams scan result: noHighlightedTile, after 3 changes since the last line."),
            (4.8, .unnamed(.noHighlightedTile), nil),
            (5.0, .named(ada), nil),
            (7.0, .named(ada), "Teams scan result: noHighlightedTile → named.")
        ]
        for (time, result, expected) in steps {
            XCTAssertEqual(tally.line(for: scan(time, result))?.text, expected, "at \(time) s")
        }
    }

    func testCountsAreDueAboutEveryFiveMinutesOfScans() {
        var tally = TeamsScanTally()
        let steps: [(Double, Bool)] = [(0, false), (299.9, false), (300, true), (300.4, false), (599.9, false),
                                       (600, true), (1500, true), (1799.9, false), (1800, true)]
        for (time, due) in steps {
            XCTAssertEqual(tally.countsDue(after: scan(time, .named(ada))), due, "at \(time) s")
        }
    }

    func testNoteIsWrittenOnlyWhenScansRanRemoteLinesExistAndUnderAQuarterIsNamed() {
        let scanned = summary([.unnamed(.noMeetingWindow)])
        XCTAssertNotNil(scanned.transcriptNote(for: lines(remote: 2)))
        XCTAssertNotNil(scanned.transcriptNote(for: lines(remote: 5, named: 1)))
        XCTAssertNil(TeamsScanSummary.empty.transcriptNote(for: lines(remote: 2)))
        XCTAssertNil(scanned.transcriptNote(for: lines(remote: 0)))
        XCTAssertNil(scanned.transcriptNote(for: lines(remote: 4, named: 1)))
    }

    func testNoteForFewNamedLinesGivesTheCountAndTheMainProblem() {
        let note = summary([.named(ada), .unnamed(.noHighlightedTile), .unnamed(.noHighlightedTile),
                            .unnamed(.noMeetingWindow)]).transcriptNote(for: lines(remote: 5, named: 1))
        XCTAssertEqual(note, "Teams speaker names were on, but only 1 of 5 remote lines got a name. "
                       + "In 1 of 4 scans, no Teams window showed meeting controls with Hang up or Leave.")
        XCTAssertEqual(summary([.named(ada)]).transcriptNote(for: lines(remote: 5, named: 1)),
                       "Teams speaker names were on, but only 1 of 5 remote lines got a name.")
    }

    func testNoteDoesNotBlameSharedScans() {
        let shared = TeamsScanResult.shared([ada, TeamsSpeakerName("Grace")!])
        let scans = summary(Array(repeating: shared, count: 8) + Array(repeating: .unnamed(.deadline), count: 2))
        XCTAssertEqual(scans.transcriptNote(for: lines(remote: 5, named: 1)),
                       "Teams speaker names were on, but only 1 of 5 remote lines got a name. "
                       + "In 2 of 10 scans, \(TeamsScanReason.deadline.clause).")
        XCTAssertEqual(scans.transcriptNote(for: lines(remote: 2)),
                       "Teams speaker names were on, but no remote line got a name. "
                       + "In 8 of 10 scans, Teams showed a name, but no remote line had enough matching evidence.")
    }

    func testNoteSaysHowOftenTeamsShowedANameWhenNoLineGotOne() {
        let note = summary([.named(ada), .unnamed(.noMeetingWindow), .unnamed(.noMeetingWindow), .unnamed(.deadline)])
            .transcriptNote(for: lines(remote: 2))
        XCTAssertEqual(note, "Teams speaker names were on, but no remote line got a name. "
                       + "In 1 of 4 scans, Teams showed a name, but no remote line had enough matching evidence.")
    }

    func testNoteNamesTheMostCommonReasonBeforeTheNormalSilentResults() {
        for silence in [TeamsScanReason.noHighlightedTile, .selfTile] {
            let note = summary([.unnamed(silence), .unnamed(silence), .unnamed(.noMeetingWindow)])
                .transcriptNote(for: lines(remote: 1))
            XCTAssertEqual(note, "Teams speaker names were on, but no remote line got a name. "
                           + "In 1 of 3 scans, no Teams window showed meeting controls with Hang up or Leave.", silence.code)
        }
        XCTAssertEqual(summary([.unnamed(.noHighlightedTile)]).transcriptNote(for: lines(remote: 1)),
                       "Teams speaker names were on, but no remote line got a name. "
                       + "In 1 of 1 scans, no video tile had a speaking border.")
    }

    func testEqualCountsGoToTheReasonThatComesFirstInTheTable() {
        let note = summary([.unnamed(.deadline), .unnamed(.scanLimit(.nodes)), .unnamed(.deadline),
                            .unnamed(.scanLimit(.nodes))])
            .transcriptNote(for: lines(remote: 1))
        XCTAssertEqual(note, "Teams speaker names were on, but no remote line got a name. "
                       + "In 2 of 4 scans, the Teams windows had more elements or text than one scan reads.")
    }

    func testNoteCountsAllKindsOfScanLimitAsOneProblem() {
        let note = summary(Array(repeating: .unnamed(.scanLimit(.nodes)), count: 3)
                           + Array(repeating: .unnamed(.scanLimit(.children)), count: 2)
                           + Array(repeating: .unnamed(.noMeetingWindow), count: 4))
            .transcriptNote(for: lines(remote: 1))
        XCTAssertEqual(note, "Teams speaker names were on, but no remote line got a name. "
                       + "In 5 of 9 scans, the Teams windows had more elements or text than one scan reads.")
    }

    /// A dictionary's hash seed comes from its storage address, so the summaries all stay alive
    /// to give each one its own iteration order.
    func testEqualCountsOfTwoAXErrorsGiveTheSameTextEveryTime() {
        let summaries = (0..<20).map { _ in summary([.unnamed(.axError(-25204)), .unnamed(.axError(-25200))]) }
        for summary in summaries {
            XCTAssertEqual(summary.stopLine.text,
                           "Teams speaker names at Stop. Scans: 2, named: 0, shared: 0. "
                           + "Reasons: axError(-25200) 1, axError(-25204) 1. "
                           + "Scan time: median 0.010 s, longest 0.010 s. Largest node count: 5.")
            XCTAssertEqual(summary.transcriptNote(for: lines(remote: 1)),
                           "Teams speaker names were on, but no remote line got a name. "
                           + "In 1 of 2 scans, an Accessibility call failed with error -25200.")
        }
    }
}
