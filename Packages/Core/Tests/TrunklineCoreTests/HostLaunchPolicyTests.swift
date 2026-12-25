import XCTest
@testable import TrunklineCore

final class HostLaunchPolicyTests: XCTestCase {
    func testExplicitSharingOffSurvivesRelaunchWithSavedPasscode() {
        XCTAssertFalse(HostLaunchPolicy.shouldStartAccess(hasPasscode: true, sharingEnabled: false))
        XCTAssertTrue(HostLaunchPolicy.shouldStartAccess(hasPasscode: true, sharingEnabled: true))
    }

    func testSavedPasscodeStartsAccessWhenTheMacAppLaunches() {
        XCTAssertTrue(HostLaunchPolicy.shouldStartAccess(hasPasscode: true))
    }

    func testMissingPasscodeLeavesAccessOffWhenTheMacAppLaunches() {
        XCTAssertFalse(HostLaunchPolicy.shouldStartAccess(hasPasscode: false))
    }
}
