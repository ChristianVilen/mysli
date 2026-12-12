import XCTest
@testable import Mysli

final class ForeignSpeechGateTests: XCTestCase {
    private func detection(_ language: String, _ probability: Float) -> LanguageDetection {
        LanguageDetection(topLanguage: language, logProbabilities: [language: log(probability)])
    }

    func testTheMeetingLanguageIsNeverForeign() {
        XCTAssertNil(ForeignSpeechGate.foreignLanguage(in: detection("en", 0.99), meetingLanguage: "en-US"))
    }

    func testAConfidentOtherLanguageIsForeign() {
        XCTAssertEqual(ForeignSpeechGate.foreignLanguage(in: detection("ko", 0.99), meetingLanguage: "en"), "ko")
    }
}
