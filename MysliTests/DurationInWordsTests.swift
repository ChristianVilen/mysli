import XCTest
@testable import Mysli

final class DurationInWordsTests: XCTestCase {
    func testAWholeTimeHasOneUnitAndAFractionFollowsTheLocale() {
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(Duration.seconds(3).inWords(locale: us), "3 seconds")
        XCTAssertEqual(Duration.seconds(60).inWords(locale: us), "1 minute")
        XCTAssertEqual(Duration.seconds(300).inWords(locale: us), "5 minutes")
        XCTAssertEqual(Duration.seconds(90).inWords(locale: us), "1 minute, 30 seconds")
        XCTAssertEqual(Duration.seconds(7.5).inWords(locale: us), "7.5 seconds")
        XCTAssertEqual(Duration.seconds(7.5).inWords(locale: Locale(identifier: "en_FI")), "7,5 seconds")
    }
}
