import XCTest
@testable import Mysli

final class AccessibilityTrustTests: XCTestCase {
    private let macOS27_3 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
    private let macOS27_2 = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 9)
    private let constants = ["kAXTrustedCheckOptionTargetBundleIdentifier": "target",
                             "kAXTrustedCheckTargetAllApplications": "all"]

    func testOnlyTheAnswerForAllAppsCountsAsTheWholeMac() {
        XCTAssertEqual(read(trusted: false, trustedForAllApps: false), .off)
        XCTAssertEqual(read(trusted: true, trustedForAllApps: false), .someApps)
        XCTAssertEqual(read(trusted: true, trustedForAllApps: true), .wholeMac)
    }

    func testAsksAboutAllAppsWithoutAPrompt() {
        var asked: [NSDictionary] = []
        _ = read(trusted: true, trustedForAllApps: true, onAsk: { asked.append($0) })
        XCTAssertEqual(asked, [["target": "all"]])
    }

    func testThePlainAnswerMeansTheWholeMacWhenAConstantIsMissing() {
        for name in constants.keys {
            let known = constants.filter { $0.key != name }
            XCTAssertEqual(read(constants: known, trusted: true, trustedForAllApps: false), .wholeMac, name)
            XCTAssertEqual(read(constants: known, trusted: false, trustedForAllApps: false), .off, name)
        }
    }

    func testThePlainAnswerMeansTheWholeMacBeforeMacOS27_3() {
        XCTAssertEqual(read(on: macOS27_2, trusted: true, trustedForAllApps: false), .wholeMac)
        XCTAssertEqual(read(on: macOS27_2, trusted: false, trustedForAllApps: false), .off)
    }

    func testThePermissionHasTheNameOfItsListInSystemSettings() {
        XCTAssertEqual(MysliPermission.accessibility.title(on: macOS27_2), "Accessibility")
        XCTAssertEqual(MysliPermission.accessibility.title(on: macOS27_3), "System & App Protection Override")
        XCTAssertEqual(MysliPermission.accessibility.title(on: .init(majorVersion: 28, minorVersion: 0, patchVersion: 0)),
                       "System & App Protection Override")
    }

    private func read(on osVersion: OperatingSystemVersion? = nil, constants: [String: String]? = nil,
                      trusted: Bool, trustedForAllApps: Bool,
                      onAsk: @escaping (NSDictionary) -> Void = { _ in }) -> AccessibilityTrust {
        let constants = constants ?? self.constants
        return AccessibilityTrustReader(
            osVersion: osVersion ?? macOS27_3,
            constant: { constants[$0].map { $0 as CFString } },
            isTrusted: { trusted },
            isTrustedWithOptions: { onAsk($0); return trustedForAllApps }
        ).read()
    }
}
