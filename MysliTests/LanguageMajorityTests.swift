import XCTest
@testable import Mysli

private func detection(_ language: String, _ probability: Float) -> LanguageDetection {
    LanguageDetection(topLanguage: language, logProbabilities: [language: log(probability)])
}

final class LanguageDetectionTests: XCTestCase {
    func testOnlyATopLanguageAtTheLimitIsConfidentAndItGivesItsBaseCode() {
        let limit = LanguageDetection.confidentProbability
        XCTAssertEqual(detection("pt-BR", limit).confidentLanguage, "pt")
        XCTAssertNil(detection("fi", limit - 0.01).confidentLanguage)
        XCTAssertNil(LanguageDetection(topLanguage: "ko", logProbabilities: [:]).confidentLanguage)
    }
}

final class LanguageMajorityTests: XCTestCase {
    private func majority(_ detections: [LanguageDetection?], minimumMeasured: Int = 1) -> String {
        var majority = LanguageMajority(minimumMeasured: minimumMeasured)
        for detection in detections { majority.add(detection) }
        return majority.language
    }

    func testWithNothingMeasuredTheLanguageIsEnglish() {
        XCTAssertEqual(majority([]), "en")
    }

    func testAnotherLanguageNeedsConfidentVotesInMoreThanHalfOfTheMeasuredWindows() {
        XCTAssertEqual(majority([detection("fi", 0.99), detection("en", 0.5)]), "en")
        XCTAssertEqual(majority([detection("fi", 0.99), detection("fi", 0.99), detection("en", 0.5)]), "fi")
    }

    func testUnsureAndMissingDetectionsCountAsMeasured() {
        XCTAssertEqual(majority([detection("sv", 0.99), detection("sv", 0.5), nil]), "en")
    }

    func testBelowTheMinimumMeasuredTheLanguageStaysEnglish() {
        let finnish = detection("fi", 0.99)
        XCTAssertEqual(majority([finnish, finnish], minimumMeasured: 3), "en")
        XCTAssertEqual(majority([finnish, finnish, finnish], minimumMeasured: 3), "fi")
    }

    func testTheLanguageGoesBackToEnglishWhenItsShareFallsToHalf() {
        var majority = LanguageMajority(minimumMeasured: 1)
        majority.add(detection("fi", 0.99))
        XCTAssertEqual(majority.language, "fi")
        majority.add(detection("en", 0.99))
        XCTAssertEqual(majority.language, "en")
    }
}

final class LanguageSampleWindowsTests: XCTestCase {
    func testAWindowHasSpeechOnlyWhenItsPeakReachesTheLimit() {
        let limit = LanguageSampleWindows.speechPeak
        XCTAssertTrue(LanguageSampleWindows.hasSpeech([0, -limit, 0]))
        XCTAssertFalse(LanguageSampleWindows.hasSpeech([0, limit * 0.9, -limit * 0.9]))
    }

    func testSpreadKeepsFewWindowsAndPicksEvenlyFromMany() {
        XCTAssertEqual(LanguageSampleWindows.spread([1, 2, 3], maximum: 4), [1, 2, 3])
        XCTAssertEqual(LanguageSampleWindows.spread(Array(0..<12), maximum: 4), [0, 3, 6, 9])
    }
}
