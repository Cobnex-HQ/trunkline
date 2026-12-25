import XCTest
@testable import TrunklineCore
final class SessionAdmissionTests: XCTestCase {
    func testBusyMacDoesNotVerifyOrPenaliseSecondDevice() {
        var gate = SessionAdmission()
        let first = UUID(), second = UUID()
        XCTAssertEqual(gate.admit(first, verify: { true }), .accepted)
        var checks = 0
        for _ in 0..<8 {
            XCTAssertEqual(gate.admit(second, verify: { checks += 1; return false }), .busy)
        }
        XCTAssertEqual(checks, 0)
        gate.release(second)
        XCTAssertEqual(gate.owner, first)
        gate.release(first)
        XCTAssertEqual(gate.admit(second, verify: { true }), .accepted)
    }
    func testWrongPasscodeDoesNotReserveMac() {
        var gate = SessionAdmission()
        XCTAssertEqual(gate.admit(UUID(), verify: { false }), .invalidCredentials)
        XCTAssertNil(gate.owner)
        XCTAssertEqual(gate.admit(UUID(), verify: { true }), .accepted)
    }

    func testSameAuthenticatedSessionReplacesStaleConnection() {
        var gate = SessionAdmission()
        let first = UUID(), replacement = UUID(), session = UUID()
        let device = DeviceClaim(name: "iPad")
        XCTAssertEqual(gate.admit(first, device: device, session: session, verify: { true }), .accepted)
        XCTAssertEqual(gate.admit(replacement, device: device, session: session, verify: { false }), .invalidCredentials)
        XCTAssertEqual(gate.admit(replacement, device: device, session: session, verify: { true }, authorize: { false }), .notAuthorized)
        XCTAssertEqual(gate.owner, first)
        XCTAssertEqual(gate.admit(replacement, device: device, session: session, verify: { true }), .accepted)
        gate.release(first)
        XCTAssertEqual(gate.owner, replacement)
        gate.release(replacement)
        XCTAssertNil(gate.owner)
    }

    func testHandoffRejectsAnotherWindowOrUnverifiedDevice() {
        var gate = SessionAdmission()
        let first = UUID(), second = UUID(), session = UUID()
        let device = DeviceClaim(name: "iPad")
        XCTAssertEqual(gate.admit(first, device: device, session: session, verify: { true }), .accepted)
        let otherDevice = DeviceClaim(name: device.name)
        let wrongSecret = DeviceClaim(id: device.id, name: device.name)
        for (claim, sessionID) in [(otherDevice, session), (wrongSecret, session), (device, UUID())] {
            XCTAssertEqual(gate.admit(second, device: claim, session: sessionID, verify: { XCTFail("Busy connection verified a passcode"); return true }), .busy)
        }
        XCTAssertEqual(gate.admit(second, device: device, session: nil, verify: { true }), .busy)
        XCTAssertEqual(gate.owner, first)
    }
}
