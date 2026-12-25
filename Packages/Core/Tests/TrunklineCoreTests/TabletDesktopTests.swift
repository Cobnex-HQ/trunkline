import XCTest
@testable import TrunklineCore

final class TabletDesktopTests: XCTestCase {
    func testUsesActualWindowScaleAndOrientation() throws {
        for (w,h) in [(1158,756), (756,1158), (1376,1032), (640,600)] {
            let size = try XCTUnwrap(TabletDesktop.fitting(points: CGSize(width: w, height: h), scale: 2))
            XCTAssertEqual(size, TabletDesktop(width: 2*w, height: 2*h))
            XCTAssertTrue(size.matches(.init(id: "73", name: "Tablet", width: 2*w, height: 2*h)))
            XCTAssertFalse(size.matches(.init(id: "73", name: "Tablet", width: w, height: h)))
            let action = MacControlAction.tabletDesktop(size)
            let decoded = try JSONDecoder().decode(MacControlAction.self, from: JSONEncoder().encode(action))
            XCTAssertEqual(action, decoded)
            try decoded.validate()
        }
    }

    func testRejectsInvalidRequestsBeforeAllocatingScreens() {
        for (w,h) in [(Int.max, Int.min), (-2,1024), (1513,2316), (3072,3072), (3000,1024), (0,0)] {
            XCTAssertThrowsError(try MacControlAction.tabletDesktop(.init(width: w, height: h)).validate())
        }
        XCTAssertNil(TabletDesktop.fitting(points: .zero, scale: 2))
        XCTAssertNil(TabletDesktop.fitting(points: CGSize(width: 900, height: 800), scale: .infinity))
    }

    func testNativeResolutionAndPortraitBandwidthLimit() {
        let portrait = DesktopDisplay(width: 1512, height: 2316)
        XCTAssertEqual(DesktopStreamGeometry.streamSize(for: portrait, profile: .localHigh, tablet: true),
                       .init(width: 1512, height: 2316))
        XCTAssertEqual(DesktopStreamGeometry.streamSize(for: portrait, profile: .responsive, tablet: true),
                       .init(width: 836, height: 1280))
        let mac = DesktopDisplay(width: 3024, height: 1964)
        XCTAssertEqual(DesktopStreamGeometry.streamSize(for: mac, profile: .localHigh, tablet: false),
                       DesktopStreamGeometry.size(maximumWidth: 1920, displayWidth: 3024, displayHeight: 1964))
    }

    func testLegacyHostDoesNotOfferVirtualDisplay() throws {
        let original = MacControlSnapshot(apps: [], windows: [], displays: [], volume: nil, muted: nil,
                                          accessibility: true, frontmostApp: "")
        let data = try JSONEncoder().encode(original)
        let legacy = try JSONDecoder().decode(MacControlSnapshot.self, from: data)
        XCTAssertNil(legacy.supportsTabletDesktop)
        XCTAssertNil(legacy.tabletDisplayID)
    }
}
