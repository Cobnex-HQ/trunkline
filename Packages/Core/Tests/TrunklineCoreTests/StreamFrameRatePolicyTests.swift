import XCTest
@testable import TrunklineCore

final class StreamFrameRatePolicyTests: XCTestCase {
    func testResponsiveStreamKeepsIts60FPSRequestWhenThePreStreamDisplayReports30FPS() {
        XCTAssertEqual(StreamFrameRatePolicy.targetFramesPerSecond(for: .responsive, preStreamDisplayMaximum: 30), 60)
    }

    func testDataSaverKeepsIts30FPSRequest() {
        XCTAssertEqual(StreamFrameRatePolicy.targetFramesPerSecond(for: .dataSaver, preStreamDisplayMaximum: 120), 30)
    }

    func testHighRefreshRequiresOptInAndHeadroom() {
        func fps(_ hz: Int, _ constrained: Bool = false, _ recovering: Bool = false) -> Int {
            StreamFrameRatePolicy.targetFramesPerSecond(for: .balanced, preStreamDisplayMaximum: hz,
                highRefresh: true, constrained: constrained, recovering: recovering)
        }
        XCTAssertEqual(fps(120),120)
        XCTAssertEqual(fps(90),90)
        XCTAssertEqual(fps(60),60)
        XCTAssertEqual(fps(120,true),60)
        XCTAssertEqual(fps(120,false,true),30)
        XCTAssertEqual(StreamFrameRatePolicy.targetFramesPerSecond(for: .balanced, preStreamDisplayMaximum:120),60)
        XCTAssertEqual(StreamFrameRatePolicy.targetFramesPerSecond(for: .dataSaver, preStreamDisplayMaximum:120, highRefresh:true),30)
    }
}
