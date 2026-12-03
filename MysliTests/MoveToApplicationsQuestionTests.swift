import XCTest
@testable import Mysli

final class MoveToApplicationsQuestionTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
    private let translocated = "/private/var/folders/x1/abc123/T/AppTranslocation/0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0/d/Mysli.app"

    private func asks(_ path: String, translocated: Bool = false, updaterIsOn: Bool = true,
                      dontAskAgain: Bool = false) -> Bool {
        MoveToApplicationsQuestion(bundle: URL(fileURLWithPath: path, isDirectory: true), isTranslocated: translocated,
                                   homeFolder: home, updaterIsOn: updaterIsOn, dontAskAgain: dontAskAgain).shouldAsk
    }

    func testAnAppInAnApplicationsFolderOrItsSubfolderIsNotAsked() {
        XCTAssertFalse(asks("/Applications/Mysli.app"))
        XCTAssertFalse(asks("/Users/someone/Applications/Mysli.app"))
        XCTAssertFalse(asks("/Applications/Utilities/Mysli.app"))
    }

    func testAnAppOutsideTheApplicationsFoldersIsAsked() {
        XCTAssertTrue(asks("/Users/someone/Downloads/Mysli.app"))
        XCTAssertTrue(asks("/Users/someone/Desktop/Mysli.app"))
        XCTAssertTrue(asks("/Volumes/Mysli/Mysli.app"), "the opened disk image")
        XCTAssertTrue(asks("/Users/other/Applications/Mysli.app"), "the Applications folder of another user")
    }

    func testAFolderNameThatOnlyStartsWithApplicationsIsOutside() {
        XCTAssertTrue(asks("/Applications Old/Mysli.app"))
        XCTAssertTrue(asks("/Users/someone/ApplicationsBackup/Mysli.app"))
    }

    func testATranslocatedAppIsAsked() {
        XCTAssertTrue(asks(translocated, translocated: true))
    }

    func testABuildWithTheUpdaterOffNeverAsks() {
        XCTAssertFalse(asks("/Users/someone/Downloads/Mysli.app", updaterIsOn: false))
        XCTAssertFalse(asks(translocated, translocated: true, updaterIsOn: false))
    }

    func testDontAskAgainStopsTheQuestion() {
        XCTAssertFalse(asks("/Users/someone/Downloads/Mysli.app", dontAskAgain: true))
        XCTAssertFalse(asks(translocated, translocated: true, dontAskAgain: true))
    }
}
