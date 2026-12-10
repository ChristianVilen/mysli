import XCTest
@testable import Mysli

final class MeetingListingTests: XCTestCase {
    func testOnePassGivesTheNewestMeetingsTheFailedOnesAndTheOpenQuestionsOfTheDoneOnes() throws {
        let root = try makeTemporaryDirectory()
        func meeting(on day: Int, _ documents: [MeetingDocument: String]) throws {
            let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 10, day, 9, 0))
            for (document, text) in documents { try meeting.write(text, to: document) }
        }
        let questions = ["Konvya", "Qworks", "Brightlane"].map { #"{"heard": "\#($0)", "kind": "company", "quote": "Ask \#($0)"}"# }
        let review = #"{"questions": [\#(questions.joined(separator: ", "))]}"#
        try meeting(on: 20, [.transcript: "x", .summary: "x", .questions: review, .skipped: #"{"skipped": ["Brightlane"]}"#])
        try meeting(on: 21, [.transcript: "x", .failure: "x", .questions: review])
        try meeting(on: 22, [.transcript: "x", .summary: "x", .questions: review])
        try meeting(on: 23, [.transcript: "x", .failure: "x"])
        try meeting(on: 24, [.transcript: "x"])
        try meeting(on: 25, [.transcript: "x", .summary: "x"])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Not a meeting"), withIntermediateDirectories: false)
        let list = KnownWordsList(markdown: "- Konvya → **Konvio** ✓\n")

        let listing = MeetingListing(in: root, knownWords: list)

        let all = MeetingFolder.all(in: root)
        XCTAssertEqual(listing.newest, all.suffix(5).reversed().map(\.0))
        XCTAssertEqual(listing.failedCount, all.filter { if case .failed = $0.1 { true } else { false } }.count)
        XCTAssertEqual(listing.openQuestionCount,
                       WordReview.all(in: root, knownWords: list).unfinished.reduce(0) { $0 + $1.openQuestions.count })
        XCTAssertEqual([listing.newest.count, listing.failedCount, listing.openQuestionCount], [5, 2, 3])
    }
}
