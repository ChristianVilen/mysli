import Foundation
import XCTest
@testable import Mysli

final class LauncherFileQueryParserTests: XCTestCase {
    private static let utc = TimeZone(secondsFromGMT: 0)!

    private static func makeCalendar(firstWeekday: Int = 2) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        cal.firstWeekday = firstWeekday
        return cal
    }

    private static func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 0,
        _ minute: Int = 0,
        _ second: Int = 0
    ) -> Date {
        let cal = makeCalendar()
        var comps = DateComponents()
        comps.calendar = cal
        comps.timeZone = utc
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return cal.date(from: comps)!
    }

    // Wednesday, 2026-12-16 14:30:00 UTC
    private static let fixedNow = date(2026, 12, 16, 14, 30, 0)

    private func makeParser(
        now: Date = LauncherFileQueryParserTests.fixedNow,
        firstWeekday: Int = 2
    ) -> LauncherFileQueryParser {
        LauncherFileQueryParser(
            now: { now },
            calendar: Self.makeCalendar(firstWeekday: firstWeekday)
        )
    }

    func testPlainQueriesAndPathQueriesReturnNil() {
        let parser = makeParser()
        XCTAssertNil(parser.parse(""))
        XCTAssertNil(parser.parse("   "))
        XCTAssertNil(parser.parse("invoice"))
        XCTAssertNil(parser.parse("invoice from acme"))
        XCTAssertNil(parser.parse("from the about in"))
        XCTAssertNil(parser.parse("docs"))
        XCTAssertNil(parser.parse("last report"))
        XCTAssertNil(parser.parse("this invoice"))
        XCTAssertNil(parser.parse("~/Documents/report.pdf"))
        XCTAssertNil(parser.parse("archive/other.txt"))
        XCTAssertNil(parser.parse(".pdf"))
    }

    func testKindWordsMapToExtensionsAndFolders() throws {
        let parser = makeParser()

        let pdf = try XCTUnwrap(parser.parse("pdf invoice"))
        XCTAssertEqual(pdf.kind, LauncherFileKindFilter(extensions: ["pdf"]))
        XCTAssertNil(pdf.modifiedRange)
        XCTAssertEqual(pdf.keywords, ["invoice"])

        let pdfs = try XCTUnwrap(parser.parse("PDFs"))
        XCTAssertEqual(pdfs.kind, LauncherFileKindFilter(extensions: ["pdf"]))
        XCTAssertEqual(pdfs.keywords, [])

        for word in ["image", "images", "photo", "photos", "picture", "pictures", "screenshot", "screenshots"] {
            let parsed = try XCTUnwrap(parser.parse("\(word) sunset"), "Expected kind for \(word)")
            XCTAssertTrue(parsed.kind?.extensions.contains("png") == true, "Missing png for \(word)")
            XCTAssertTrue(parsed.kind?.extensions.contains("jpg") == true, "Missing jpg for \(word)")
            XCTAssertTrue(parsed.kind?.extensions.contains("heic") == true, "Missing heic for \(word)")
            XCTAssertFalse(parsed.kind?.matchFolders == true)
            XCTAssertEqual(parsed.keywords, ["sunset"])
        }

        let doc = try XCTUnwrap(parser.parse("document contract"))
        XCTAssertTrue(doc.kind?.extensions.contains("docx") == true)
        XCTAssertTrue(doc.kind?.extensions.contains("pages") == true)
        XCTAssertTrue(doc.kind?.extensions.contains("pdf") == true)
        XCTAssertTrue(doc.kind?.extensions.contains("md") == true)
        XCTAssertEqual(doc.keywords, ["contract"])

        let sheet = try XCTUnwrap(parser.parse("spreadsheets budget"))
        XCTAssertTrue(sheet.kind?.extensions.contains("xlsx") == true)
        XCTAssertTrue(sheet.kind?.extensions.contains("numbers") == true)
        XCTAssertTrue(sheet.kind?.extensions.contains("csv") == true)
        XCTAssertEqual(sheet.keywords, ["budget"])

        for word in ["presentation", "presentations", "slide", "slides"] {
            let parsed = try XCTUnwrap(parser.parse("\(word) q4"))
            XCTAssertTrue(parsed.kind?.extensions.contains("key") == true)
            XCTAssertTrue(parsed.kind?.extensions.contains("pptx") == true)
            XCTAssertEqual(parsed.keywords, ["q4"])
        }

        let video = try XCTUnwrap(parser.parse("video demo"))
        XCTAssertTrue(video.kind?.extensions.contains("mp4") == true)
        XCTAssertTrue(video.kind?.extensions.contains("mov") == true)
        XCTAssertFalse(video.kind?.extensions.contains("ts") == true)
        XCTAssertEqual(video.keywords, ["demo"])

        let audio = try XCTUnwrap(parser.parse("audio podcast"))
        XCTAssertTrue(audio.kind?.extensions.contains("mp3") == true)
        XCTAssertTrue(audio.kind?.extensions.contains("m4a") == true)
        XCTAssertTrue(audio.kind?.extensions.contains("wav") == true)
        XCTAssertEqual(audio.keywords, ["podcast"])

        let archive = try XCTUnwrap(parser.parse("archive backup"))
        XCTAssertTrue(archive.kind?.extensions.contains("zip") == true)
        XCTAssertTrue(archive.kind?.extensions.contains("gz") == true)
        XCTAssertTrue(archive.kind?.extensions.contains("dmg") == true)
        XCTAssertEqual(archive.keywords, ["backup"])

        for word in ["folder", "folders", "directory", "directories"] {
            let parsed = try XCTUnwrap(parser.parse("\(word) invoices"))
            XCTAssertEqual(parsed.kind, LauncherFileKindFilter(matchFolders: true))
            XCTAssertEqual(parsed.keywords, ["invoices"])
        }

        let combinedKinds = try XCTUnwrap(parser.parse("pdf folder report"))
        XCTAssertEqual(combinedKinds.kind, LauncherFileKindFilter(extensions: ["pdf"], matchFolders: true))
        XCTAssertEqual(combinedKinds.keywords, ["report"])
    }

    func testDatePhrasesUseInjectedClockAndCalendar() throws {
        // Fixed now: Wednesday 2026-12-16 14:30:00 UTC, Monday firstWeekday
        let mondayParser = makeParser(now: Self.fixedNow, firstWeekday: 2)

        XCTAssertEqual(
            try XCTUnwrap(mondayParser.parse("today")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 16), end: Self.date(2026, 12, 17))
        )
        XCTAssertEqual(
            try XCTUnwrap(mondayParser.parse("yesterday")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 15), end: Self.date(2026, 12, 16))
        )
        XCTAssertEqual(
            try XCTUnwrap(mondayParser.parse("this week")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 14), end: Self.date(2026, 12, 21))
        )
        XCTAssertEqual(
            try XCTUnwrap(mondayParser.parse("last week")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 7), end: Self.date(2026, 12, 14))
        )
        XCTAssertEqual(
            try XCTUnwrap(mondayParser.parse("this month")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 1), end: Self.date(2027, 1, 1))
        )
        XCTAssertEqual(
            try XCTUnwrap(mondayParser.parse("last month")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 11, 1), end: Self.date(2026, 12, 1))
        )

        // Sunday firstWeekday shifts week boundaries to Sunday
        let sundayParser = makeParser(now: Self.fixedNow, firstWeekday: 1)
        XCTAssertEqual(
            try XCTUnwrap(sundayParser.parse("this week")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 13), end: Self.date(2026, 12, 20))
        )
        XCTAssertEqual(
            try XCTUnwrap(sundayParser.parse("last week")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 6), end: Self.date(2026, 12, 13))
        )

        // Year boundary: Friday 2026-01-02 (Monday firstWeekday)
        let newYearParser = makeParser(now: Self.date(2026, 1, 2, 10, 0, 0), firstWeekday: 2)
        XCTAssertEqual(
            try XCTUnwrap(newYearParser.parse("this week")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2025, 12, 29), end: Self.date(2026, 1, 5))
        )
        XCTAssertEqual(
            try XCTUnwrap(newYearParser.parse("last week")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2025, 12, 22), end: Self.date(2025, 12, 29))
        )
        XCTAssertEqual(
            try XCTUnwrap(newYearParser.parse("last month")).modifiedRange,
            LauncherFileDateRange(start: Self.date(2025, 12, 1), end: Self.date(2026, 1, 1))
        )
    }

    func testCombinedKindDateKeywordsAndFillerStripping() throws {
        let parser = makeParser()

        let basic = try XCTUnwrap(parser.parse("pdf invoice last week"))
        XCTAssertEqual(basic.kind, LauncherFileKindFilter(extensions: ["pdf"]))
        XCTAssertEqual(
            basic.modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 7), end: Self.date(2026, 12, 14))
        )
        XCTAssertEqual(basic.keywords, ["invoice"])

        let withFillers = try XCTUnwrap(parser.parse("the PDF about Päätös from last week"))
        XCTAssertEqual(withFillers.kind, LauncherFileKindFilter(extensions: ["pdf"]))
        XCTAssertEqual(
            withFillers.modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 7), end: Self.date(2026, 12, 14))
        )
        XCTAssertEqual(withFillers.keywords, ["Päätös"])

        let dateOnlyWithFillers = try XCTUnwrap(parser.parse("files modified yesterday"))
        XCTAssertNil(dateOnlyWithFillers.kind)
        XCTAssertEqual(
            dateOnlyWithFillers.modifiedRange,
            LauncherFileDateRange(start: Self.date(2026, 12, 15), end: Self.date(2026, 12, 16))
        )
        XCTAssertEqual(dateOnlyWithFillers.keywords, [])
    }
}
