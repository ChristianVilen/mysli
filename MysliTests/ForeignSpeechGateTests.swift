import XCTest
@testable import Mysli

final class ForeignSpeechGateTests: XCTestCase {
    private func detection(_ language: String, _ probability: Float) -> LanguageDetection {
        LanguageDetection(topLanguage: language, logProbabilities: [language: log(probability)])
    }

    func testTheMeetingLanguageIsNeverForeign() {
        XCTAssertNil(ForeignSpeechGate.foreignLanguage(in: detection("en", 0.99), meetingLanguage: "en-US"))
    }

    func testAnotherLanguageBelowTheLimitIsNotForeign() {
        let below = ForeignSpeechGate.minimumProbability - 0.01
        XCTAssertNil(ForeignSpeechGate.foreignLanguage(in: detection("fi", below), meetingLanguage: "en"))
    }

    func testAnotherLanguageAtTheLimitIsForeign() {
        let atLimit = detection("ko", ForeignSpeechGate.minimumProbability)
        XCTAssertEqual(ForeignSpeechGate.foreignLanguage(in: atLimit, meetingLanguage: "en"), "ko")
    }

    func testNoDetectionOrNoProbabilityIsNotForeign() {
        let withoutProbability = LanguageDetection(topLanguage: "ko", logProbabilities: [:])
        XCTAssertNil(ForeignSpeechGate.foreignLanguage(in: nil, meetingLanguage: "en"))
        XCTAssertNil(ForeignSpeechGate.foreignLanguage(in: withoutProbability, meetingLanguage: "en"))
    }
}
