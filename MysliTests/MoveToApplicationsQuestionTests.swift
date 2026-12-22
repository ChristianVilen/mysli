import XCTest
@testable import Mysli

final class MoveToApplicationsQuestionTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

    private func asks(_ path: String, updaterIsOn: Bool = true, dontAskAgain: Bool = false) -> Bool {
        MoveToApplicationsQuestion(bundle: URL(fileURLWithPath: path, isDirectory: true), homeFolder: home,
                                   updaterIsOn: updaterIsOn, dontAskAgain: dontAskAgain).shouldAsk
    }

    func testAnAppInAnApplicationsFolderOrItsSubfolderIsNotAsked() {
        XCTAssertFalse(asks("/Applications/Mysli.app"))
        XCTAssertFalse(asks("/Users/someone/Applications/Mysli.app"))
        XCTAssertFalse(asks("/Applications/Utilities/Mysli.app"))
    }

    func testAnAppOutsideTheApplicationsFoldersIsAsked() {
        XCTAssertTrue(asks("/Users/someone/Downloads/Mysli.app"))
        XCTAssertTrue(asks("/Users/other/Applications/Mysli.app"), "the Applications folder of another user")
        XCTAssertTrue(asks("/Applications Old/Mysli.app"), "a folder name that only starts with Applications")
    }

    func testTheQuestionIsOffWithoutTheUpdaterOrAfterDontAskAgain() {
        XCTAssertFalse(asks("/Users/someone/Downloads/Mysli.app", updaterIsOn: false))
        XCTAssertFalse(asks("/Users/someone/Downloads/Mysli.app", dontAskAgain: true))
    }

    func testDontAskAgainDoesNotHideThatUpdatesCanFail() {
        func updatesCanFail(_ path: String, updaterIsOn: Bool = true) -> Bool {
            MoveToApplicationsQuestion(bundle: URL(fileURLWithPath: path, isDirectory: true), homeFolder: home,
                                       updaterIsOn: updaterIsOn, dontAskAgain: true).updatesCanFail
        }
        XCTAssertTrue(updatesCanFail("/Users/someone/Downloads/Mysli.app"))
        XCTAssertFalse(updatesCanFail("/Applications/Mysli.app"))
        XCTAssertFalse(updatesCanFail("/Users/someone/Downloads/Mysli.app", updaterIsOn: false))
    }
}
